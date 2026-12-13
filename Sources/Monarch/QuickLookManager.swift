import Cocoa
import QuickLookUI

@MainActor
final class QuickLookManager: NSObject, @preconcurrency QLPreviewPanelDataSource {
    static let shared = QuickLookManager()
    private var previewURLs: [URL] = []

    /// Opening the panel can make macOS hand the front back to the app that
    /// had it before Monarch, silently: no `didResignActive` (seen
    /// 2026-12-13). Monarch takes it back at once, and StatusItemController
    /// keeps the popover through this long and closes it if Monarch still
    /// isn't in front afterwards: left open, it would take no keys and
    /// nothing would close it.
    static let settleTime: TimeInterval = 0.5
    private var openedAt: Date?
    var onOpen: (() -> Void)?

    /// Within `settleTime` of the panel coming up.
    var justOpened: Bool {
        guard let openedAt else { return false }
        return -openedAt.timeIntervalSinceNow < Self.settleTime
    }

    /// Folders included: the panel shows them as Finder does (icon, name,
    /// item count), so arrowing through a list never skips a row.
    func show(urls: [URL]) {
        previewURLs = urls
        guard !previewURLs.isEmpty,
              let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.currentPreviewItemIndex = 0
        if panel.isVisible {
            panel.reloadData()
        } else {
            panel.makeKeyAndOrderFront(nil)
            openedAt = Date()
            NSApp.activate(ignoringOtherApps: true)
            onOpen?()
        }
    }

    /// On screen. Asks without creating the panel.
    var isOpen: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    func isPanel(_ window: NSWindow?) -> Bool {
        window is QLPreviewPanel
    }

    /// The open panel follows Monarch's highlight while it shows one item.
    /// Several items (the context menu's "Quick Look N Items") stay put: the
    /// panel steps through those itself.
    var followsHighlight: Bool {
        isOpen && previewURLs.count == 1
    }

    /// The one item the panel shows while it follows the highlight.
    var previewedURL: URL? {
        followsHighlight ? previewURLs.first : nil
    }

    /// Show the highlighted row in the open panel.
    func follow(_ url: URL) {
        guard followsHighlight, previewURLs != [url] else { return }
        show(urls: [url])
    }

    /// Space, as in Finder: opens the panel on the row, or closes it when it
    /// already shows that row.
    func toggle(_ url: URL) {
        if isOpen, previewURLs == [url] {
            close()
        } else {
            show(urls: [url])
        }
    }

    func close() {
        guard isOpen else { return }
        QLPreviewPanel.shared().orderOut(nil)
    }

    enum KeyAction: Equatable {
        case moveUp, moveDown, close, passThrough
    }

    /// What a key typed while the panel has the keyboard does. ↑/↓ move
    /// Monarch's highlight (the panel follows); Space and Esc close only the
    /// panel, leaving the popover and its highlight. Everything else is the
    /// panel's own, so ←/→ never move between Monarch's levels behind it and
    /// a video can still seek with them.
    nonisolated static func keyAction(keyCode: UInt16,
                                      modifiers: NSEvent.ModifierFlags) -> KeyAction {
        guard modifiers.intersection([.command, .option, .control, .shift]).isEmpty else {
            return .passThrough
        }
        switch keyCode {
        case 126: return .moveUp
        case 125: return .moveDown
        case 49, 53: return .close        // Space, Esc
        default: return .passThrough
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURLs.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        previewURLs[index] as NSURL
    }
}
