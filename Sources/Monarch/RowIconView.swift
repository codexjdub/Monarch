import SwiftUI
import AppKit

// MARK: - Row icon
//
// Shows a QuickLook thumbnail when available (previewable files), otherwise
// falls back to the NSWorkspace icon loaded lazily on first render.
// Both loads are async so folder contents appear immediately without waiting
// for N icon or thumbnail fetches at load time.

struct RowIconView: View {
    let item: FileItem
    @State private var thumbnail: NSImage?
    @State private var workspaceIcon: NSImage?
    @State private var requestedURL: URL?

    var body: some View {
        Image(nsImage: displayImage)
            .resizable()
            .interpolation(.medium)
            .aspectRatio(contentMode: .fit)
            .onAppear(perform: loadThumbnail)
            .onChange(of: item.url) { _ in
                thumbnail = nil
                workspaceIcon = nil
                loadThumbnail()
            }
            .task(id: item.url) {
                // Deferred until after first render; runs on the main actor.
                workspaceIcon = WorkspaceIconCache.shared.icon(for: item)
            }
    }

    /// Best available image: QL thumbnail > workspace icon > generic placeholder.
    private var displayImage: NSImage {
        // The cache is consulted synchronously as well as from `.task`. Rows
        // are rebuilt whenever focus or path state moves (the identity churn
        // LevelListBody.rowView documents), which resets `workspaceIcon`; a
        // cache hit here draws the real icon in the rebuilt row's first frame
        // instead of a frame of placeholder.
        if let img = thumbnail ?? workspaceIcon ?? WorkspaceIconCache.shared.cached(for: item) {
            return img
        }
        // Generic placeholder while the workspace icon loads — avoids a blank
        // space on first render. Uses an SF symbol so no extra I/O is needed.
        return NSImage(systemSymbolName: item.isDirectory ? "folder" : "doc",
                       accessibilityDescription: nil) ?? NSImage()
    }

    private func loadThumbnail() {
        // Only request thumbnails for previewable files — everything else
        // would just produce the generic icon we're already showing.
        guard !item.isDirectory, item.previewKind != nil else { return }
        if let cached = ThumbnailCache.shared.cached(for: item) {
            thumbnail = cached
            return
        }
        let url = item.url
        requestedURL = url
        ThumbnailCache.shared.thumbnail(for: item) { img in
            // Row-reuse guard. Reading @State here goes through SwiftUI's
            // storage and reflects the *current* request — unlike `item`,
            // whose captured copy would make the comparison always true.
            if requestedURL == url { thumbnail = img }
        }
    }
}

// MARK: - Workspace icon cache

/// `NSWorkspace.icon(forFile:)` results by path and modification date.
///
/// The lookup runs on the main actor, and the row-identity churn recreates
/// rows on every hover move, so it re-ran for each rebuilt row — measured at
/// 5.17 ms per 200 rows even with NSWorkspace's own cache warm. The
/// modification date in the key lets a changed item (a folder given a custom
/// icon, say) fetch afresh; NSCache evicts under memory pressure on its own.
@MainActor
final class WorkspaceIconCache {
    static let shared = WorkspaceIconCache()

    private let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 500
        return cache
    }()

    private func key(for item: FileItem) -> NSString {
        "\(item.url.path)|\(item.contentModifiedAt?.timeIntervalSinceReferenceDate ?? 0)" as NSString
    }

    func cached(for item: FileItem) -> NSImage? {
        cache.object(forKey: key(for: item))
    }

    func icon(for item: FileItem) -> NSImage {
        let k = key(for: item)
        if let hit = cache.object(forKey: k) { return hit }
        let icon = NSWorkspace.shared.icon(forFile: item.url.path)
        cache.setObject(icon, forKey: k)
        return icon
    }
}
