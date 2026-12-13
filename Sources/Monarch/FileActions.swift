import AppKit

// MARK: - File actions
//
// File operations reachable both from a row's context menu and from the
// keyboard shortcuts on the highlighted row (⌘C, ⌥⌘C, ⌘↩, ⌘I, ⌘⌫). One
// implementation each, so the menu and the keys can't drift apart.

@MainActor
enum FileActions {
    /// What a copy put on the pasteboard, for the footer's confirmation.
    enum CopyKind: Equatable {
        case files, paths, name
        case dimensions(String)
    }

    /// Called after a copy fills the pasteboard, with the URLs it was about
    /// and what was copied. The model shows the footer's "Copied"
    /// confirmation from it.
    static var onCopied: (@MainActor (_ urls: [URL], _ kind: CopyKind) -> Void)?

    static func copy(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls.map { $0 as NSURL })
        onCopied?(urls, .files)
    }

    /// Newline-separated, so a multi-selection pastes one path per line.
    static func copyPaths(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
        onCopied?(urls, .paths)
    }

    /// The item's real file name, as text.
    static func copyName(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.lastPathComponent, forType: .string)
        onCopied?([url], .name)
    }

    /// An image's pixel size as text, such as "1920 × 1080".
    static func copyDimensions(_ dimensions: String, of url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(dimensions, forType: .string)
        onCopied?([url], .dimensions(dimensions))
    }

    static func showInFinder(_ url: URL) {
        FrequentStore.shared.recordAccess(url)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Opens Finder's own Get Info window for the item. Folder sizes come
    /// from Finder, so Monarch never walks a directory tree itself.
    ///
    /// Uses Finder's "Show Info" Service, not an Apple Event. Services travel
    /// over the pasteboard and need no Automation permission. An Apple Event
    /// would prompt "Monarch wants to control Finder" — and with ad-hoc
    /// signing that grant is tied to a signature that changes on every
    /// build, so it would prompt again after each rebuild.
    ///
    /// Deliberately doesn't record a Frequent access: inspecting an item
    /// isn't using it.
    static func showInfo(_ url: URL) {
        // A private named pasteboard, reused rather than released: a Service
        // may read it after NSPerformService returns, and releasing it early
        // would hand Finder an empty request.
        let pb = NSPasteboard(name: NSPasteboard.Name("com.monarch.app.getinfo"))
        let filenames = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        pb.clearContents()
        pb.writeObjects([url as NSURL])
        pb.addTypes([filenames], owner: nil)
        pb.setPropertyList([url.path], forType: filenames)

        if !NSPerformService("Finder/Show Info", pb) {
            // The Service can be switched off in System Settings → Keyboard →
            // Keyboard Shortcuts → Services. Fall back to revealing the item
            // so the action still lands somewhere; ⌘I in Finder finishes it.
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// Moves `urls` to the Trash and reports a failure in an alert.
    /// `onMoved` runs once the move has landed, with the items that reached
    /// the Trash, also when some didn't — removing a root shortcut any
    /// earlier would drop it even when its target couldn't be trashed.
    static func moveToTrash(_ urls: [URL], onMoved: (@MainActor @Sendable (Set<URL>) -> Void)? = nil) {
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.recycle(urls) { moved, error in
            let movedURLs = Set(moved.keys)
            DispatchQueue.main.async {
                if !movedURLs.isEmpty { onMoved?(movedURLs) }
                if let error {
                    showError(title: "Couldn't Move to Trash", error: error)
                }
            }
        }
    }

    static func showError(title: String, error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }
}
