import AppKit

// MARK: - Sort order (shared)

enum FileSortOrder: String, CaseIterable {
    case name         = "name"
    case dateModified = "modified"
    case dateCreated  = "created"
    case fileType     = "type"

    var label: String {
        switch self {
        case .name:         return "Name"
        case .dateModified: return "Date Modified"
        case .dateCreated:  return "Date Created"
        case .fileType:     return "File Type"
        }
    }

    /// Direction a newly chosen order starts in: newest first for dates,
    /// A to Z for everything else.
    var defaultDescending: Bool {
        self == .dateModified || self == .dateCreated
    }

    /// Menu labels for the two directions, in the order's own terms —
    /// "Newest First" says what a date sort does; "Descending" makes you work
    /// it out.
    func directionLabel(descending: Bool) -> String {
        switch self {
        case .name, .fileType:
            return descending ? "Z to A" : "A to Z"
        case .dateModified, .dateCreated:
            return descending ? "Newest First" : "Oldest First"
        }
    }
}

// MARK: - CascadeModel nested data types
//
// The value types the model operates on: Focus, Content, Section, Level,
// and FolderContents. Declared here as nested extensions so CascadeModel
// itself stays focused on behavior.

extension CascadeModel {

    struct Focus: Equatable {
        var level: Int
        var index: Int
        /// Sentinel value meaning "no row is focused in this window".
        static let noFocus = -1
    }

    /// A level renders one of two things: a folder's contents (list of rows),
    /// or a file preview (image / PDF / markdown / text).
    enum Content {
        case folder(items: [FileItem], sections: [Section])
        case preview(kind: PreviewKind, url: URL)
    }

    /// Screen frames of folder rows, which peek placement reads to line a peek
    /// up with the row that opened it. Kept outside the published `levels` on
    /// purpose: visible rows report on every scroll step, and storing that in
    /// `levels` made SwiftUI re-check every view for each report while no
    /// view reads the frames. Measured 2026-12-12 while scrolling and
    /// hovering peeks: reports were 81% of all change notices (busiest
    /// seconds about 165 reports against 30 real changes).
    ///
    /// Frames are filed under the level's `contentID`, which changes whenever
    /// the level's contents are replaced. A frame saved for old contents can't
    /// be found under the new ID, so no write site has to remember to clear
    /// anything; a missing frame sends peek placement down its retry path.
    struct RowFrameTable {
        private var frames: [UUID: [Int: NSRect]] = [:]

        func frame(row index: Int, in contentID: UUID) -> NSRect? {
            frames[contentID]?[index]
        }

        /// Records a row's frame. The first frame filed under a new content ID
        /// also drops the frames of contents no longer in `liveIDs`, so the
        /// table never holds more than the levels on screen.
        mutating func set(_ frame: NSRect, row index: Int, in contentID: UUID,
                          liveIDs: @autoclosure () -> Set<UUID>) {
            if frames[contentID] == nil {
                let live = liveIDs()
                frames = frames.filter { live.contains($0.key) }
            }
            frames[contentID, default: [:]][index] = frame
        }

        /// Number of contents with saved frames (for tests).
        var contentCount: Int { frames.count }
    }

    /// A brief confirmation a list's footer shows in place of its counts,
    /// such as "Copied report.pdf". `id` keeps each notice distinct, so an
    /// older notice's timer can't clear a newer one.
    struct FooterNotice: Equatable {
        let level: Int
        let text: String
        let id = UUID()

        static func copiedText(firstName: String, count: Int, kind: FileActions.CopyKind) -> String {
            switch kind {
            case .files: return count == 1 ? "Copied \(firstName)" : "Copied \(count) items"
            case .paths: return count == 1 ? "Copied path" : "Copied \(count) paths"
            case .name: return "Copied name"
            case .dimensions(let size): return "Copied \(size)"
            }
        }
    }

    /// A named section in a folder level. Indices refer to the flat `items` array.
    struct Section: Hashable {
        let title: String
        let range: Range<Int>
    }

    struct Level {
        /// Source URL for this level:
        ///   - nil for level 0 (the root list of configured folders)
        ///   - folder URL for .folder content
        ///   - file URL for .preview content
        let source: URL?
        var content: Content
        /// Sum of direct-child file sizes (bytes). 0 for level 0 and preview levels.
        var totalSize: Int64
        /// Modification date of the folder represented by this level.
        var sourceModifiedAt: Date?
        /// Why the folder could not be read, or nil when it was.
        var readFailure: ReadFailure?
        /// Name of the volume hosting this level when that volume is no longer
        /// mounted (e.g. external drive ejected). Used to show a friendlier
        /// empty-state message than the generic "Can't read folder".
        var unmountedVolumeName: String?
        /// True while an async load is in flight and no contents have arrived yet.
        /// Used by views to distinguish a genuinely empty folder from "still loading".
        var isLoading: Bool
        /// Changes whenever the contents are replaced (a new level or
        /// `setContents`). Row frames are filed under it (`RowFrameTable`).
        private(set) var contentID = UUID()

        init(source: URL?,
             content: Content,
             totalSize: Int64 = 0,
             sourceModifiedAt: Date? = nil,
             readFailure: ReadFailure? = nil,
             unmountedVolumeName: String? = nil,
             isLoading: Bool = false) {
            self.source = source
            self.content = content
            self.totalSize = totalSize
            self.sourceModifiedAt = sourceModifiedAt
            self.readFailure = readFailure
            self.unmountedVolumeName = unmountedVolumeName
            self.isLoading = isLoading
        }

        // Convenience accessors (return empty for preview levels).
        var items: [FileItem] {
            if case .folder(let items, _) = content { return items }
            return []
        }
        var sections: [Section] {
            if case .folder(_, let secs) = content { return secs }
            return []
        }
        /// For .folder levels, swap in new items + sections. Takes a new
        /// `contentID`: row frames are index-based and belong to the old
        /// contents, so the frames filed under the old ID stop counting.
        /// Clears `isLoading` — by the time contents arrive, loading is done.
        mutating func setContents(_ newItems: [FileItem],
                                  _ newSections: [Section],
                                  totalSize: Int64? = nil,
                                  sourceModifiedAt: Date?? = nil,
                                  readFailure: ReadFailure? = nil,
                                  unmountedVolumeName: String? = nil) {
            if case .folder = content {
                content = .folder(items: newItems, sections: newSections)
            }
            contentID = UUID()
            if let totalSize { self.totalSize = totalSize }
            if let sourceModifiedAtUpdate = sourceModifiedAt {
                self.sourceModifiedAt = sourceModifiedAtUpdate
            }
            self.readFailure = readFailure
            self.unmountedVolumeName = unmountedVolumeName
            self.isLoading = false
        }
        /// Upgrades the items at `urls` to text previews in place — how the
        /// level-0 content sniff lands. Unlike `setContents` this keeps the
        /// `contentID`, and so the row frames: the rows are still the same
        /// rows, and nothing would re-report the frames of a row whose
        /// identity didn't change.
        mutating func upgradeToTextPreview(_ urls: Set<URL>) {
            guard case .folder(var items, let secs) = content else { return }
            var changed = false
            for i in items.indices
            where items[i].previewKind == nil && items[i].needsContentSniff && urls.contains(items[i].url) {
                items[i].previewKind = .text
                changed = true
            }
            if changed { content = .folder(items: items, sections: secs) }
        }
        var isPreview: Bool {
            if case .preview = content { return true }
            return false
        }
    }

    struct FolderContents {
        let items: [FileItem]
        let sections: [Section]
        let totalSize: Int64
        let sourceModifiedAt: Date?
        var readFailure: ReadFailure? = nil
        var unmountedVolumeName: String? = nil
    }

    /// Why a folder couldn't be listed. The first two are told apart because
    /// they have different remedies, and a bare "Can't read folder" offered
    /// neither.
    enum ReadFailure: Equatable {
        /// EPERM: macOS privacy protection (TCC) is withholding the folder —
        /// `~/Library/Mail`, or Desktop/Documents/Downloads after the user
        /// declined Monarch's access prompt. Fixed in System Settings.
        case blockedByPrivacy
        /// EACCES: ordinary file permissions. Fixed with Get Info, not by
        /// anything in System Settings.
        case noPermission
        case other

        /// `contentsOfDirectory` wraps the POSIX error as the underlying error
        /// of a Cocoa one (257 "no permission" for both EPERM and EACCES), so
        /// the cause has to be read from the underlying error.
        init(_ error: Error) {
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            switch (underlying?.domain, underlying?.code) {
            case (NSPOSIXErrorDomain, Int(EPERM)):  self = .blockedByPrivacy
            case (NSPOSIXErrorDomain, Int(EACCES)): self = .noPermission
            default:                                self = .other
            }
        }
    }

    // MARK: - Folder loading

    /// Pure function — no UserDefaults/PinStore access. Safe to call off the
    /// main thread. The caller gathers inputs on main and passes them in.
    nonisolated static func loadFolder(_ folder: URL,
                           pinnedURLs: [URL],
                           sortOrder: FileSortOrder,
                           showHidden: Bool,
                           descending: Bool) -> FolderContents {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey,
                                      .contentModificationDateKey, .creationDateKey]
        let sourceModifiedAt = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let contents: [URL]
        do {
            contents = try fm.contentsOfDirectory(at: folder,
                                                  includingPropertiesForKeys: keys,
                                                  options: [])
        } catch {
            return FolderContents(items: [], sections: [], totalSize: 0,
                                  sourceModifiedAt: sourceModifiedAt,
                                  readFailure: ReadFailure(error),
                                  unmountedVolumeName: folder.unmountedVolumeName)
        }
        let displayableContents = contents.filter { $0.lastPathComponent != ".DS_Store" }

        // Pre-fetch all file attributes in one pass so that sort comparators
        // and the totalSize reduce can do plain dictionary lookups instead of
        // calling resourceValues() O(N log N) times.
        struct Attrs {
            var modDate: Date
            var createDate: Date
            var fileSize: Int
        }
        var attrs = [URL: Attrs](minimumCapacity: displayableContents.count)
        for url in displayableContents {
            let r = try? url.resourceValues(forKeys: [.contentModificationDateKey,
                                                      .creationDateKey, .fileSizeKey])
            attrs[url] = Attrs(
                modDate:    r?.contentModificationDate ?? .distantPast,
                createDate: r?.creationDate            ?? .distantPast,
                fileSize:   r?.fileSize                ?? 0
            )
        }

        let visibleItems = displayableContents
            .map { FileItem(url: $0) }
            .filter { showHidden || !$0.isHidden }

        // Footer total reflects what the user actually sees: when hidden files
        // are filtered out, their bytes are excluded too.
        let totalSize: Int64 = visibleItems.reduce(0) { $0 + Int64(attrs[$1.url]?.fileSize ?? 0) }

        // Three-way comparator. Returning the raw `ComparisonResult` (and a
        // name tie-break for ties on the primary key) keeps the sort closure
        // a strict weak ordering — Bool inversion of an `ascending` flag was
        // unsafe because equal keys mapped to `true` in both directions.
        var allSorted = visibleItems.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let primary: ComparisonResult
            switch sortOrder {
            case .name:
                primary = a.name.localizedCaseInsensitiveCompare(b.name)
            case .dateModified:
                let da = attrs[a.url]?.modDate ?? .distantPast
                let db = attrs[b.url]?.modDate ?? .distantPast
                primary = da < db ? .orderedAscending : (da > db ? .orderedDescending : .orderedSame)
            case .dateCreated:
                let da = attrs[a.url]?.createDate ?? .distantPast
                let db = attrs[b.url]?.createDate ?? .distantPast
                primary = da < db ? .orderedAscending : (da > db ? .orderedDescending : .orderedSame)
            case .fileType:
                primary = a.url.pathExtension.localizedCaseInsensitiveCompare(b.url.pathExtension)
            }
            // Tie-break by name so equal primary keys (same extension, same
            // mtime, etc.) fall into a stable, human-readable order. The
            // tie-break direction follows the chosen direction so descending
            // sorts feel consistent.
            let cmp: ComparisonResult
            if primary == .orderedSame {
                cmp = a.name.localizedCaseInsensitiveCompare(b.name)
            } else {
                cmp = primary
            }
            return descending ? cmp == .orderedDescending : cmp == .orderedAscending
        }

        // Preview routing layer 3. The extension allowlists and the system
        // type database classify almost everything; for the leftovers, read a
        // bounded prefix and decide from the bytes. This is what lets files
        // with arbitrary suffixes (`config.before-systray-after-scratchpad`)
        // or no extension at all open a text peek. Safe here: loadFolder
        // already runs off-main, and the pass is internally capped.
        //
        // Runs *after* the sort, deliberately. The budget caps how many files
        // get read, so in a folder with more candidates than budget it also
        // decides which ones become previewable. Sorted order is what the user
        // sees and is stable across reloads; `contentsOfDirectory` order is
        // neither, so sniffing first made previewability wobble between
        // reloads for no visible reason.
        //
        // This does NOT make the set independent of the user's settings: the
        // hidden-file filter runs before the sort, so toggling Show Hidden
        // still changes membership and therefore which items fall inside the
        // budget, and so does changing the sort order. Only the unexplainable
        // reload-to-reload variation is gone. The real fix is to stop choosing
        // at load time at all — resolve a row's kind on demand when hover or
        // focus reaches it. See TODO.md.
        //
        // Everything below derives from `allSorted`, so the upgrades flow into
        // the sections and the returned items.
        FileItem.resolveUnclassifiedText(in: &allSorted)

        // Build sections: Pinned, Recent, All.
        let pinnedSet = Set(pinnedURLs.map(\.path))
        let itemByURL = Dictionary(uniqueKeysWithValues: allSorted.map { ($0.url, $0) })
        let pinnedItems = pinnedURLs.compactMap { itemByURL[$0] }

        // Recent: top 5 non-pinned files by modification date (skip dirs).
        let recentCount = 5
        let recentCandidates = allSorted
            .filter { !$0.isDirectory && !pinnedSet.contains($0.url.path) }
            .sorted { a, b in
                (attrs[a.url]?.modDate ?? .distantPast) > (attrs[b.url]?.modDate ?? .distantPast)
            }
        let recentItems: [FileItem]
        // Show Recent only when the folder has enough items to make it useful.
        if allSorted.count >= 10, recentCandidates.count >= 3 {
            recentItems = Array(recentCandidates.prefix(recentCount))
        } else {
            recentItems = []
        }
        let recentSet = Set(recentItems.map(\.url.path))

        // All — minus pinned and recent (they already appear above).
        let remainingItems = allSorted.filter {
            !pinnedSet.contains($0.url.path) && !recentSet.contains($0.url.path)
        }

        // No sections needed if there are no pins and no recent.
        if pinnedItems.isEmpty && recentItems.isEmpty {
            return FolderContents(items: allSorted, sections: [], totalSize: totalSize, sourceModifiedAt: sourceModifiedAt)
        }

        // Compose flat item list and build section descriptors.
        var items: [FileItem] = []
        var sections: [Section] = []

        if !pinnedItems.isEmpty {
            let start = items.count
            items.append(contentsOf: pinnedItems)
            sections.append(Section(title: "Pinned", range: start..<items.count))
        }
        if !recentItems.isEmpty {
            let start = items.count
            items.append(contentsOf: recentItems)
            sections.append(Section(title: "Recent", range: start..<items.count))
        }
        let start = items.count
        items.append(contentsOf: remainingItems)
        sections.append(Section(title: "All", range: start..<items.count))

        return FolderContents(items: items, sections: sections, totalSize: totalSize, sourceModifiedAt: sourceModifiedAt)
    }
}
