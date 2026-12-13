import AppKit
import SwiftUI
import Combine

// MARK: - Cascade Model
//
// The single source of truth for the whole cascade UI.
//
// A cascade is a horizontal chain of lists:
//   level 0 = the main popover, showing configured folder roots
//   level 1 = first peek window beside level 0
//   level 2 = next peek window in the chain
//   ...
//
// Exactly one `(level, index)` pair is "focused" across the whole cascade.
// Hover and keyboard are just two input methods that write into `focus`.
// Every visual is a pure function of (levels, focus, pathIndices).
//
// Nested data types (Focus, Content, Section, Level, FolderContents) and
// the static loadFolder(_:) helper live in CascadeLevel.swift.

@MainActor
final class CascadeModel: ObservableObject {
    // Published state — views render from this.
    @Published private(set) var levels: [Level] = []
    @Published var focus: Focus = Focus(level: 0, index: Focus.noFocus)
    /// Incremented only by keyboard navigation. `scrollView` observes this to
    /// scroll the focused row into view — mouse hover updates `focus` too but
    /// must never trigger an auto-scroll.
    @Published private(set) var keyboardFocusVersion: Int = 0
    /// Where the pointer was when the keyboard last acted, while it hasn't
    /// moved since. Hovers that arrive with the pointer still here are
    /// ignored: an arrow key changes focus, which recreates the rows it left
    /// and landed on (the identity churn), and a recreated row under a
    /// resting pointer fires a synthetic hover (`syncHoverIfInside`) that
    /// would otherwise take the highlight straight back — every arrow key
    /// looked dead whenever the mouse rested on the list (present since
    /// ed6dd6b, 1.4; found 2026-12-12). Real movement clears it, so `nil`
    /// also means the pointer moved the highlight last (`focusQuickLookItem`).
    private var pointerParkedAt: NSPoint?
    /// `pathIndices[L]` is the row at level L that currently has a child peek open
    /// at level L+1. Used for "on-path" highlighting and for restoring focus when
    /// backing out.
    @Published private(set) var pathIndices: [Int: Int] = [:]
    /// Row screen frames, for peek placement. Not published: no view reads
    /// them. See `RowFrameTable`.
    private var rowFrames = RowFrameTable()

    // Search state
    @Published var filterText: [Int: String] = [:]
    @Published var searchVisible: [Int: Bool] = [:]
    /// Set to 0 to ask the popover header's filter field to take keyboard
    /// focus; the field clears it. Only ever 0 — see `showSearch`.
    @Published var focusSearchLevel: Int? = nil
    @Published private(set) var filterHighlightIndex: [Int: Int] = [:]
    @Published private(set) var clearSelectionVersion: Int = 0
    /// A brief confirmation shown in one list's footer ("Copied report.pdf").
    @Published private(set) var footerNotice: FooterNotice?
    static let footerNoticeDuration: UInt64 = 1_500_000_000 // ns
    private var selectedURLsByLevel: [Int: Set<URL>] = [:]

    // Collaborators
    private let shortcutStore: ShortcutStore
    private let frequentStore = FrequentStore.shared
    private var storeSub: AnyCancellable?
    private var frequentSectionObserver: NSKeyValueObservation?
    private var frequentDisplayLimitObserver: NSKeyValueObservation?
    private var volumeMountObserver: NSObjectProtocol?
    private var volumeUnmountObserver: NSObjectProtocol?
    let onDismiss: () -> Void

    /// Called when "Remove from Monarch" is triggered on a root row.
    /// Wired by StatusItemController to call store.remove(_:).
    var onRemoveRoot: ((URL) -> Void)?

    /// Called when a root-row context menu asks to edit the shortcuts list.
    /// Wired by StatusItemController to open Preferences.
    var onOpenPreferences: (() -> Void)?

    // Peek window manager (levels 1+). Level 0 is the NSPopover, not owned here.
    private let peekManager = PeekWindowManager()

    // FSEvents watchers, one per open peek level (levels 1+).
    //
    // Level 0 deliberately has no watcher. `folderDidChange` only reloads
    // levels 1+, so a level-0 watcher could never refresh the shortcut list;
    // while the popover is closed (`levels.count == 1`) every callback woke
    // the main queue to iterate an empty range, and while a shortcut was
    // drilled into, `openFolderPeek` had already installed its own watcher on
    // that same folder, so the level-0 stream only produced duplicate reloads.
    // Nested shortcuts made it worse — FSEvents watches recursively, so one
    // write under ~/Documents/Code/Monarch fired three overlapping streams.
    // Measured at 6% CPU during a build with the popover shut. Don't add it
    // back without first making level 0 actually respond to the callback.
    private var watchers: [Int: [FolderWatcher]] = [:]

    /// Monotonic token per level. Incremented whenever we kick off an async
    /// load; the async completion only applies if its token still matches.
    /// Prevents stale results from a fast-then-slow hover sequence (A then B)
    /// stomping the current level.
    private var loadTokens: [Int: Int] = [:]

    private func beginLoad(atLevel level: Int) -> Int {
        let token = (loadTokens[level] ?? 0) + 1
        loadTokens[level] = token
        return token
    }

    private func isTokenValid(_ token: Int, atLevel level: Int) -> Bool {
        loadTokens[level] == token
    }

    /// Main-actor entry point for folder loads. Gathers UserDefaults/PinStore
    /// inputs on main, then runs the actual filesystem work in a detached task.
    private func loadFolderAsync(_ folder: URL) async -> FolderContents {
        let pinnedURLs = PinStore.shared.pinned(in: folder)
        let sortOrder  = UserDefaults.standard.sortOrder(for: folder)
        let descending = UserDefaults.standard.sortDescending(for: folder)
        let showHidden = UserDefaults.standard.bool(forKey: UDKey.showHiddenFiles)
        return await Task.detached(priority: .userInitiated) {
            CascadeModel.loadFolder(folder,
                                    pinnedURLs: pinnedURLs,
                                    sortOrder: sortOrder,
                                    showHidden: showHidden,
                                    descending: descending)
        }.value
    }

    /// Change sort order for the folder shown at `level` and reload.
    func setSort(order: FileSortOrder, descending: Bool, forLevel level: Int) {
        guard levels.indices.contains(level),
              let folder = levels[level].source else { return }
        UserDefaults.standard.setSortOrder(order, descending: descending, for: folder)
        Task { await reloadLevelPreservingFocus(level) }
    }

    /// Current sort state for the folder at `level`.
    func sortState(forLevel level: Int) -> (order: FileSortOrder, descending: Bool) {
        guard levels.indices.contains(level), let folder = levels[level].source else {
            return (.name, false)
        }
        return (UserDefaults.standard.sortOrder(for: folder),
                UserDefaults.standard.sortDescending(for: folder))
    }

    // Timing
    static let mouseOpenDelay:    TimeInterval = 0.12
    static let mouseReplaceDelay: TimeInterval = 0.06
    static let mouseCloseDelay:   TimeInterval = 0.45

    private struct PendingHoverTarget: Equatable {
        let level: Int
        let index: Int
        let url: URL
    }

    private var pendingOpen:  DispatchWorkItem?
    private var pendingClose: DispatchWorkItem?
    private var pendingHoverTarget: PendingHoverTarget?
    private var pendingQuickLookFollow: DispatchWorkItem?

    /// An open Quick Look panel follows the pointer only once it rests on a
    /// row as long as a peek waits to open, so rows crossed on the way to the
    /// panel don't switch it. Keys switch it at once (StatusItemController).
    /// Only rows the pointer lands on count: the highlight moves Monarch makes
    /// itself must not switch it, and leaving the window cancels the switch
    /// to the row crossed last (`mouseLeftWindow`). A missing shortcut keeps
    /// the panel where it was, as Space shows nothing for one.
    private func scheduleQuickLookFollow(level: Int, index: Int, url: URL) {
        pendingQuickLookFollow?.cancel()
        pendingQuickLookFollow = nil
        guard QuickLookManager.shared.followsHighlight else { return }
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingQuickLookFollow = nil
            guard self.focus.level == level, self.focus.index == index,
                  self.levels.indices.contains(level),
                  self.levels[level].items.indices.contains(index),
                  self.levels[level].items[index].url == url,
                  self.levels[level].items[index].exists else { return }
            QuickLookManager.shared.follow(url)
        }
        pendingQuickLookFollow = task
        DispatchQueue.main.asyncAfter(deadline: .now() + CascadeModel.mouseOpenDelay, execute: task)
    }

    private func cancelPendingOpen() {
        pendingOpen?.cancel()
        pendingOpen = nil
        pendingHoverTarget = nil
    }

    /// `true` while a cross-app drag is in flight. Suppresses tracking-area
    /// exits so peek windows stay open until the drag lands or is cancelled.
    var externalDragActive = false

    // MARK: - Search

    enum KeyIntent: Equatable {
        case moveUp
        case moveDown
        case moveLeft
        case moveRight
        case openFocused
        case quickLookFocused
        case escape
        case showSearch
        case insertSearchText(String)
        case deleteSearchBackward
        /// ⌘⌫ while a peek's filter is open: delete it all, as ⌘⌫ does in
        /// any text field. Never Trash — see StatusItemController.
        case clearSearchText
        // Finder's keys on the highlighted row; each matches a context-menu item.
        case copyFocused        // ⌘C
        case copyFocusedPaths   // ⌥⌘C
        case revealFocused      // ⌘↩
        case getInfoFocused     // ⌘I
        case trashFocused       // ⌘⌫
    }

    enum KeyIntentResult {
        case handled
        case unhandled
        case quickLook(URL)
    }

    func showSearch(forLevel level: Int) {
        searchVisible[level] = true
        // Only level 0 has a real text field to focus (the popover header's).
        // Peeks can never become key; their filter is typed through the key
        // monitor, so there is nothing to focus.
        if level == 0 { focusSearchLevel = 0 }
    }

    /// Typing with no filter open starts one, already holding what was typed —
    /// the Spotlight and Finder convention, instead of requiring ⌘F first.
    private func beginSearch(withText text: String, forLevel level: Int) {
        if level == 0 { searchCaretToEnd = true }
        showSearch(forLevel: level)
        setFilter(text, forLevel: level)
    }

    /// Set by `beginSearch` so the header field puts the caret after the text
    /// it was opened with instead of selecting it (see `RootSearchField`).
    /// Read once, by the field, through `takeSearchCaretToEnd()`.
    private var searchCaretToEnd = false

    func takeSearchCaretToEnd() -> Bool {
        defer { searchCaretToEnd = false }
        return searchCaretToEnd
    }

    func hideSearch(forLevel level: Int) {
        searchVisible.removeValue(forKey: level)
        filterText.removeValue(forKey: level)
        filterHighlightIndex.removeValue(forKey: level)
        invalidateVisibleCache(forLevel: level)
        if focusSearchLevel == level { focusSearchLevel = nil }
        if level == 0 { searchCaretToEnd = false }
    }

    func setFilter(_ text: String, forLevel level: Int, deferFocus: Bool = false) {
        if text.isEmpty {
            filterText.removeValue(forKey: level)
            filterHighlightIndex.removeValue(forKey: level)
        } else {
            filterText[level] = text
        }
        invalidateVisibleCache(forLevel: level)
        if !text.isEmpty {
            updateFilterHighlight(forLevel: level)
        }
        if deferFocus {
            DispatchQueue.main.async { [weak self] in
                self?.focusFirstVisibleResult(forLevel: level)
            }
            return
        }
        focusFirstVisibleResult(forLevel: level)
    }

    /// Cached `visibleIndices` results, keyed by level. SwiftUI body
    /// re-evaluations call this repeatedly per render — without caching,
    /// each call rebuilds the filtered array (O(N) per call), and
    /// `isIndexVisible` then linear-scanned the array (another O(N)),
    /// becoming O(N²) per row in worst case. Cache is invalidated by
    /// `invalidateVisibleCache(forLevel:)` whenever items or filter change.
    private var visibleCache: [Int: [Int]] = [:]
    /// Set version of `visibleCache` for O(1) `isIndexVisible` lookups.
    private var visibleCacheSet: [Int: Set<Int>] = [:]

    func visibleIndices(forLevel level: Int) -> [Int] {
        if let cached = visibleCache[level] { return cached }
        guard levels.indices.contains(level) else { return [] }
        let items = levels[level].items
        let filter = filterText[level]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let result: [Int]
        if filter.isEmpty {
            result = Array(items.indices)
        } else {
            result = items.indices.filter { itemMatchesFilter(items[$0], filter: filter) }
        }
        visibleCache[level] = result
        visibleCacheSet[level] = Set(result)
        return result
    }

    func isIndexVisible(_ index: Int, forLevel level: Int) -> Bool {
        // Build cache lazily if it hasn't been populated yet.
        if visibleCacheSet[level] == nil { _ = visibleIndices(forLevel: level) }
        return visibleCacheSet[level]?.contains(index) ?? false
    }

    private func itemMatchesFilter(_ item: FileItem, filter: String) -> Bool {
        item.displayName.localizedCaseInsensitiveContains(filter)
            || item.name.localizedCaseInsensitiveContains(filter)
    }

    /// Drop cached visible-indices results for one level (or all if nil).
    /// Call after any change that affects what should be visible: filter
    /// text, level item contents, or level structure.
    private func invalidateVisibleCache(forLevel level: Int? = nil) {
        if let level {
            visibleCache.removeValue(forKey: level)
            visibleCacheSet.removeValue(forKey: level)
        } else {
            visibleCache.removeAll()
            visibleCacheSet.removeAll()
        }
    }

    private func updateFilterHighlight(forLevel level: Int) {
        guard filterText[level]?.isEmpty == false else {
            filterHighlightIndex.removeValue(forKey: level)
            return
        }
        filterHighlightIndex[level] = visibleIndices(forLevel: level).first ?? Focus.noFocus
    }

    private func focusFirstVisibleResult(forLevel level: Int) {
        guard filterText[level]?.isEmpty == false else { return }
        guard levels.indices.contains(level) else { return }
        // Through moveKeyboardFocus, not setKeyboardFocus: typing a filter
        // moves the highlight off the row that owns an open peek exactly like
        // an arrow key does, and must close it for the same reason. Because
        // ownership is compared by URL, a filter that leaves the previewed row
        // still first keeps its preview open.
        moveKeyboardFocus(to: visibleIndices(forLevel: level).first ?? Focus.noFocus,
                          atLevel: level)
    }

    @discardableResult
    func handleKeyIntent(_ intent: KeyIntent) -> KeyIntentResult {
        // Every key, not just the arrows: ← and Esc move focus through
        // closeDeeperThan, not setKeyboardFocus.
        pointerParkedAt = NSEvent.mouseLocation
        switch intent {
        case .moveUp:
            keyUp()
            return .handled
        case .moveDown:
            keyDown()
            return .handled
        case .moveLeft:
            keyLeft()
            return .handled
        case .moveRight:
            keyRight()
            return .handled
        case .openFocused:
            keyReturn()
            return .handled
        case .quickLookFocused:
            // Folders too: Quick Look shows them as Finder does.
            guard let item = focusedVisibleItem(), item.exists else { return .handled }
            return .quickLook(item.url)
        case .escape:
            if hasSelection {
                clearSelections()
                return .handled
            }
            let level = focus.level
            if searchVisible[level] == true {
                hideSearch(forLevel: level)
            } else {
                keyEscape()
            }
            return .handled
        case .showSearch:
            showSearch(forLevel: focus.level)
            return .handled
        case .insertSearchText(let text):
            guard searchVisible[focus.level] == true else {
                // Whitespace alone never starts a filter. Space is Quick Look
                // when no search is open, and a filter of " " matches nothing
                // useful.
                guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return .unhandled }
                beginSearch(withText: text, forLevel: focus.level)
                return .handled
            }
            setFilter((filterText[focus.level] ?? "") + text, forLevel: focus.level)
            return .handled
        case .deleteSearchBackward:
            guard searchVisible[focus.level] == true else { return .unhandled }
            setFilter(String((filterText[focus.level] ?? "").dropLast()), forLevel: focus.level)
            return .handled
        case .clearSearchText:
            guard searchVisible[focus.level] == true else { return .unhandled }
            setFilter("", forLevel: focus.level)
            return .handled
        case .copyFocused:
            // A missing shortcut has no file to put on the pasteboard; its
            // path (⌥⌘C) is still meaningful, so that one isn't gated.
            guard let targets = keyboardActionTargets(), targets.item.exists else { return .handled }
            FileActions.copy(targets.urls)
            return .handled
        case .copyFocusedPaths:
            guard let targets = keyboardActionTargets() else { return .handled }
            FileActions.copyPaths(targets.urls)
            return .handled
        case .revealFocused:
            guard let item = focusedVisibleItem(), item.exists else { return .handled }
            FileActions.showInFinder(item.url)
            return .handled
        case .getInfoFocused:
            guard let item = focusedVisibleItem(), item.exists else { return .handled }
            FileActions.showInfo(item.url)
            return .handled
        case .trashFocused:
            guard let targets = keyboardActionTargets(), targets.item.exists else { return .handled }
            moveToTrash(targets.urls, fromLevel: focus.level)
            return .handled
        }
    }

    private func keyboardActionTargets() -> (item: FileItem, urls: [URL])? {
        guard let item = focusedVisibleItem() else { return nil }
        let urls = Self.actionTargets(highlighted: item.url,
                                      selected: selectedURLsByLevel[focus.level] ?? [],
                                      visible: visibleURLs(forLevel: focus.level))
        return (item, urls)
    }

    /// What a keyboard shortcut on the highlighted row acts on. Same rule as
    /// the context menu: the multi-selection when the highlighted row is part
    /// of it, otherwise just that row. A selection elsewhere in the list is
    /// left alone — ⌘⌫ must never trash rows the highlight isn't on — and so
    /// are selected rows a filter hides (the view also drops those from the
    /// selection): ⌘⌫ used to trash them too.
    nonisolated static func actionTargets(highlighted: URL, selected: Set<URL>,
                                          visible: Set<URL>) -> [URL] {
        let shown = selected.intersection(visible)
        guard shown.count > 1, shown.contains(highlighted) else { return [highlighted] }
        return shown.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    func visibleURLs(forLevel level: Int) -> Set<URL> {
        guard levels.indices.contains(level) else { return [] }
        let items = levels[level].items
        return Set(visibleIndices(forLevel: level).map { items[$0].url })
    }

    /// Moves items to the Trash, from ⌘⌫ and the row menu. Trashing a
    /// top-level shortcut's target also removes the shortcut once the move
    /// lands: every one in a multi-selection, where only a single item used
    /// to (the rest stayed as broken rows, and after a relaunch a bookmark
    /// could follow its item into the Trash).
    func moveToTrash(_ urls: [URL], fromLevel level: Int) {
        let roots = level == 0 && levels.indices.contains(0)
            ? Self.rootShortcutURLs(among: urls, in: levels[0].items)
            : []
        FileActions.moveToTrash(urls) { [weak self] moved in
            for url in roots where moved.contains(url) { self?.onRemoveRoot?(url) }
        }
    }

    nonisolated static func rootShortcutURLs(among urls: [URL], in items: [FileItem]) -> [URL] {
        let wanted = Set(urls)
        return items.filter { $0.role == .rootShortcut && wanted.contains($0.url) }.map(\.url)
    }

    func focusedVisibleItem() -> FileItem? {
        let f = focus
        guard levels.indices.contains(f.level),
              levels[f.level].items.indices.contains(f.index),
              isIndexVisible(f.index, forLevel: f.level) else { return nil }
        return levels[f.level].items[f.index]
    }

    /// Puts the highlight on the file Quick Look shows, so the panel's ↑/↓
    /// step from it (StatusItemController `stepFromQuickLook`). Only when the
    /// pointer moved the highlight last: after a key moved it onto a row the
    /// panel didn't follow (a missing shortcut), the next ↓ must go on from
    /// there, not back to the previewed file and onto that row again.
    func focusQuickLookItem(_ url: URL) {
        guard pointerParkedAt == nil else { return }
        let rows = levels.indices.map { level in
            visibleIndices(forLevel: level).map { (index: $0, url: levels[level].items[$0].url) }
        }
        guard let target = Self.quickLookAnchor(for: url, focusLevel: focus.level, visibleRows: rows),
              target != focus else { return }
        setKeyboardFocus(target)
    }

    /// Where the previewed file is: in the highlighted level when it's
    /// there, otherwise the deepest level showing it (a Frequent row at
    /// level 0 can be the same file as a row in an open peek). `nil` once no
    /// level shows it.
    nonisolated static func quickLookAnchor(for url: URL, focusLevel: Int,
                                            visibleRows: [[(index: Int, url: URL)]]) -> Focus? {
        for level in [focusLevel] + visibleRows.indices.reversed() where visibleRows.indices.contains(level) {
            if let row = visibleRows[level].first(where: { $0.url == url }) {
                return Focus(level: level, index: row.index)
            }
        }
        return nil
    }

    func setSelectedURLs(_ urls: Set<URL>, forLevel level: Int) {
        if urls.isEmpty {
            selectedURLsByLevel.removeValue(forKey: level)
        } else {
            selectedURLsByLevel[level] = urls
        }
    }

    private var hasSelection: Bool {
        selectedURLsByLevel.values.contains { !$0.isEmpty }
    }

    private func clearSelections() {
        guard hasSelection else { return }
        selectedURLsByLevel.removeAll()
        clearSelectionVersion &+= 1
    }

    // MARK: - Init

    init(folderStore: ShortcutStore, onDismiss: @escaping () -> Void) {
        self.shortcutStore = folderStore
        self.onDismiss = onDismiss
        rebuildLevel0()
        storeSub = shortcutStore.$shortcuts
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildLevel0() }
        frequentStore.onChanged = { [weak self] in
            self?.rebuildLevel0()
        }
        FileActions.onCopied = { [weak self] urls, kind in
            self?.noteCopied(urls, kind: kind)
        }
        frequentSectionObserver = UserDefaults.standard.observe(
            \.showFrequentSection, options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor in self?.rebuildLevel0() }
        }
        frequentDisplayLimitObserver = UserDefaults.standard.observe(
            \.frequentDisplayLimit, options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor in self?.rebuildLevel0() }
        }
        PinStore.shared.onPinsChanged = { [weak self] folder in
            Task { @MainActor in self?.pinsChanged(folder: folder) }
        }

        // Refresh open levels when a volume is mounted or unmounted so
        // shortcuts and peeks pointing to external drives recover (or fail
        // gracefully) without needing the user to reopen Monarch.
        let nc = NSWorkspace.shared.notificationCenter
        // Observer tokens are stored mainly to suppress unused-result warnings;
        // CascadeModel lives for the lifetime of the app, and the closures use
        // [weak self], so observer removal isn't required for correctness.
        volumeMountObserver = nc.addObserver(forName: NSWorkspace.didMountNotification,
                                             object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reloadAll() }
        }
        volumeUnmountObserver = nc.addObserver(forName: NSWorkspace.didUnmountNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reloadAll() }
        }
    }

    private func pinsChanged(folder: URL) {
        for i in 1..<levels.count {
            guard case .folder = levels[i].content, levels[i].source == folder else { continue }
            Task { [weak self] in await self?.reloadLevelPreservingFocus(i) }
        }
    }

    private func makeRootItem(_ shortcut: RootShortcut) -> FileItem {
        FileItem(
            url: shortcut.url,
            role: .rootShortcut,
            displayNameOverride: shortcut.alias,
            subtitleOverride: shortcut.hasAlias
                ? NSString(string: shortcut.url.path).abbreviatingWithTildeInPath
                : nil
        )
    }

    private func makeFrequentItem(_ url: URL) -> FileItem {
        FileItem(
            url: url,
            role: .frequent,
            subtitleOverride: FrequentStore.subtitle(for: url)
        )
    }

    private func rebuildLevel0() {
        let focusedURL: URL? = {
            if focus.level == 0, levels.indices.contains(0), levels[0].items.indices.contains(focus.index) {
                return levels[0].items[focus.index].url
            }
            return nil
        }()
        let pathURL: URL? = {
            if levels.indices.contains(0),
               let idx = pathIndices[0],
               levels[0].items.indices.contains(idx) {
                return levels[0].items[idx].url
            }
            return nil
        }()

        let rootItems = shortcutStore.shortcuts.map(makeRootItem)
        let rootURLs = shortcutStore.shortcuts.map(\.url)
        let rootPaths = Set(rootURLs.map(\.path))
        let frequentItems: [FileItem]
        if UserDefaults.standard.showFrequentSection {
            frequentItems = frequentStore
                .topItems(within: rootURLs, excluding: rootPaths, limit: UserDefaults.standard.frequentDisplayLimit)
                .map(makeFrequentItem)
        } else {
            frequentItems = []
        }

        var items: [FileItem]
        let sections: [Section]
        if frequentItems.isEmpty {
            items = rootItems
            sections = []
        } else {
            items = frequentItems + rootItems
            var builtSections: [Section] = [
                Section(title: "Frequent", range: 0..<frequentItems.count)
            ]
            if !rootItems.isEmpty {
                builtSections.append(Section(title: "Shortcuts", range: frequentItems.count..<items.count))
            }
            sections = builtSections
        }
        applyLevel0SniffCache(to: &items)

        if levels.isEmpty {
            levels = [Level(source: nil, content: .folder(items: items, sections: sections))]
        } else {
            levels[0].setContents(items, sections)
        }
        invalidateVisibleCache(forLevel: 0)

        if let focusedURL, let newIdx = items.firstIndex(where: { $0.url == focusedURL }) {
            focus = Focus(level: 0, index: newIdx)
        } else if focus.level == 0 {
            focus = Focus(level: 0, index: min(focus.index, max(items.count - 1, Focus.noFocus)))
        }

        if let pathURL {
            if let newIdx = items.firstIndex(where: { $0.url == pathURL }) {
                pathIndices[0] = newIdx
            } else {
                pathIndices[0] = nil
                closeDeeperThan(0)
            }
        }
        updateFilterHighlight(forLevel: 0)
        resolveLevel0PreviewKinds()
    }

    // MARK: - Level-0 content sniff (preview routing layer 3)
    //
    // `loadFolder` sniffs a peek's unclassified files off-main as part of the
    // load. Level 0 is built on the main actor, where reading file bytes could
    // block on a hung mount, so its sniff runs in the background instead and
    // upgrades the rows when it lands. Without it, a shortcut or Frequent file
    // with an unknown extension never previewed at level 0, though the same
    // file previewed fine one level down.

    /// Results by URL, valid while the file's modification date is unchanged.
    /// Level 0 is rebuilt on every popover open; this lets a rebuild mark
    /// known text files previewable straight away instead of re-reading them.
    private var level0SniffCache: [URL: (modified: Date?, isText: Bool)] = [:]

    private func applyLevel0SniffCache(to items: inout [FileItem]) {
        let candidates = Set(items.filter(\.needsContentSniff).map(\.url))
        level0SniffCache = level0SniffCache.filter { candidates.contains($0.key) }
        for i in items.indices where items[i].needsContentSniff {
            if let hit = level0SniffCache[items[i].url],
               hit.modified == items[i].contentModifiedAt, hit.isText {
                items[i].previewKind = .text
            }
        }
    }

    private func resolveLevel0PreviewKinds() {
        guard levels.indices.contains(0) else { return }
        let pending: [(url: URL, modified: Date?)] = levels[0].items
            .filter { item in
                guard item.needsContentSniff else { return false }
                guard let hit = level0SniffCache[item.url] else { return true }
                return hit.modified != item.contentModifiedAt
            }
            .prefix(FileItem.contentSniffBudget)
            .map { ($0.url, $0.contentModifiedAt) }
        guard !pending.isEmpty else { return }
        Task { [weak self] in
            // `needsContentSniff` already excludes network volumes and iCloud
            // files whose bytes aren't local, so these reads neither stall
            // nor download.
            let results = await Task.detached(priority: .utility) {
                pending.map { (url: $0.url, modified: $0.modified, isText: FileItem.looksLikeText(at: $0.url)) }
            }.value
            guard let self, self.levels.indices.contains(0) else { return }
            for r in results {
                self.level0SniffCache[r.url] = (r.modified, r.isText)
            }
            let textURLs = Set(results.filter(\.isText).map(\.url))
            if !textURLs.isEmpty { self.levels[0].upgradeToTextPreview(textURLs) }
        }
    }

    private func installWatcher(forLevel level: Int, url: URL) {
        watchers[level] = [
            FolderWatcher(url: url) { [weak self] in
                self?.folderDidChange(url: url)
            }
        ]
    }

    private func removeWatchers(forLevel level: Int) {
        watchers[level] = nil
    }

    /// FSEvents fired for `url`. Reload any .folder levels whose source
    /// matches, preserving focus and path by URL (not index).
    private func folderDidChange(url: URL) {
        // Snapshot matching indices BEFORE the loop. reloadLevelPreservingFocus
        // can call closeDeeperThan → closePeeks → levels.removeLast(), which
        // shrinks the array and would cause an index-out-of-bounds crash if we
        // iterated live. Bounds-check again before each reload for safety.
        let matchingIndices = (1..<levels.count).filter { i in
            guard case .folder = levels[i].content else { return false }
            return levels[i].source == url
        }
        for i in matchingIndices {
            guard levels.indices.contains(i) else { continue }
            Task { [weak self] in await self?.reloadLevelPreservingFocus(i) }
        }
    }

    private func reloadLevelPreservingFocus(_ level: Int) async {
        guard levels.indices.contains(level),
              case .folder = levels[level].content,
              let src = levels[level].source else { return }

        // Snapshot URLs we want to keep focused / on-path.
        let focusedURL: URL? = {
            if focus.level == level, levels[level].items.indices.contains(focus.index) {
                return levels[level].items[focus.index].url
            }
            return nil
        }()
        let pathURL: URL? = {
            if let idx = pathIndices[level], levels[level].items.indices.contains(idx) {
                return levels[level].items[idx].url
            }
            return nil
        }()

        // Reload (async). Keep the old contents visible until the new ones arrive.
        let token = beginLoad(atLevel: level)
        let result = await loadFolderAsync(src)
        // Abandon if the level was closed, replaced, or superseded by a newer load.
        guard isTokenValid(token, atLevel: level),
              levels.indices.contains(level),
              case .folder = levels[level].content,
              levels[level].source == src else { return }
        let newItems = result.items
        levels[level].setContents(result.items,
                                  result.sections,
                                  totalSize: result.totalSize,
                                  sourceModifiedAt: result.sourceModifiedAt,
                                  readFailure: result.readFailure,
                                  unmountedVolumeName: result.unmountedVolumeName)
        invalidateVisibleCache(forLevel: level)
        updateFilterHighlight(forLevel: level)

        // Restore focus.
        if let focusedURL, let newIdx = newItems.firstIndex(where: { $0.url == focusedURL }) {
            focus = Focus(level: level, index: newIdx)
        } else if focus.level == level {
            focus = Focus(level: level, index: min(focus.index, max(newItems.count - 1, Focus.noFocus)))
        }

        // Restore path index — if the on-path child URL is gone, close its peek.
        if let pathURL {
            if let newIdx = newItems.firstIndex(where: { $0.url == pathURL }) {
                pathIndices[level] = newIdx
            } else {
                pathIndices[level] = nil
                closeDeeperThan(level)
            }
        }
    }

    func reloadAll() {
        rebuildLevel0()
        // Kick off async reloads for every open peek level. Each one is
        // token-guarded, so concurrent applies can't collide.
        for i in 1..<levels.count {
            guard case .folder = levels[i].content else { continue }
            Task { [weak self] in await self?.reloadLevelPreservingFocus(i) }
        }
    }

    // MARK: - Footer notices

    /// Confirms a copy in the footer of the list that shows the copied items:
    /// the deepest level holding the first one.
    private func noteCopied(_ urls: [URL], kind: FileActions.CopyKind) {
        guard let first = urls.first,
              let level = levels.indices.reversed().first(where: { l in
                  levels[l].items.contains { $0.url == first }
              }) else { return }
        let name = levels[level].items.first { $0.url == first }?.displayName ?? first.lastPathComponent
        let notice = FooterNotice(level: level,
                                  text: FooterNotice.copiedText(firstName: name, count: urls.count, kind: kind))
        footerNotice = notice
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: CascadeModel.footerNoticeDuration)
            if self?.footerNotice == notice { self?.footerNotice = nil }
        }
    }

    // MARK: - Row frame reporting (from RowFrameReporter)

    func setRowFrame(level: Int, index: Int, frame: NSRect) {
        guard levels.indices.contains(level), case .folder = levels[level].content else { return }
        rowFrames.set(frame, row: index, in: levels[level].contentID,
                      liveIDs: Set(levels.map(\.contentID)))
    }

    // MARK: - Mouse inputs (from WindowMouseTracker)

    /// Mouse moved onto a row.
    func mouseHover(level: Int, index: Int) {
        guard levels.indices.contains(level),
              levels[level].items.indices.contains(index) else { return }

        // The keyboard has focus until the pointer actually moves.
        if let parked = pointerParkedAt {
            if NSEvent.mouseLocation == parked { return }
            pointerParkedAt = nil
        }

        pendingClose?.cancel(); pendingClose = nil
        let item = levels[level].items[index]
        let target = PendingHoverTarget(level: level, index: index, url: item.url)

        if pendingOpen != nil,
           pendingHoverTarget == target,
           focus.level == level,
           focus.index == index {
            return
        }

        focus = Focus(level: level, index: index)
        cancelPendingOpen()
        scheduleQuickLookFollow(level: level, index: index, url: item.url)

        // Broken root shortcut → no peek, just trim any deeper stale window.
        if level == 0, item.role == .rootShortcut, !item.exists {
            closeDeeperThan(level)
            return
        }

        // Folder row → schedule folder peek.
        if item.isDirectory {
            // Same folder already peeked? Just refresh path linkage.
            if levels.count > level + 1,
               case .folder = levels[level + 1].content,
               levels[level + 1].source == item.url {
                pathIndices[level] = index
                return
            }
            let delay: TimeInterval = (levels.count > level + 1)
                ? CascadeModel.mouseReplaceDelay
                : CascadeModel.mouseOpenDelay
            let url = item.url
            let task = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingOpen = nil
                self.pendingHoverTarget = nil
                self.openFolderPeek(atLevel: level + 1, folder: url, parentIndex: index)
            }
            pendingHoverTarget = target
            pendingOpen = task
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
            return
        }

        // Previewable file → schedule preview peek.
        if let kind = item.previewKind {
            // Same preview already open? No-op.
            if levels.count > level + 1,
               case .preview(let existingKind, let existingURL) = levels[level + 1].content,
               existingKind == kind, existingURL == item.url {
                pathIndices[level] = index
                return
            }
            let delay: TimeInterval = (levels.count > level + 1)
                ? CascadeModel.mouseReplaceDelay
                : CascadeModel.mouseOpenDelay
            let url = item.url
            let task = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingOpen = nil
                self.pendingHoverTarget = nil
                self.openPreviewPeek(atLevel: level + 1, url: url, kind: kind, parentIndex: index)
            }
            pendingHoverTarget = target
            pendingOpen = task
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
            return
        }

        // Non-previewable file: trim any child peek.
        closeDeeperThan(level)
    }

    /// Cursor entered a window (any level). Cancels a scheduled close.
    func mouseEnteredWindow(level: Int) {
        pendingClose?.cancel(); pendingClose = nil
    }

    /// Cursor left the window at `level` entirely (exited its bounds).
    /// Behavior: focus snaps to the parent's on-path row; a close of this level
    /// (and deeper) is scheduled. Re-entering parent within the grace period
    /// cancels the close.
    func mouseLeftWindow(level: Int) {
        guard !externalDragActive else { return }
        cancelPendingOpen()
        // With Quick Look open, the pointer leaving is usually on its way to
        // the panel. Leave the highlight and the peeks where they are: the
        // peek holding the previewed file used to close under it, and the
        // panel's ↑/↓ then stepped through the parent level. Only the row
        // crossed last mustn't take the panel.
        if QuickLookManager.shared.isOpen {
            pendingQuickLookFollow?.cancel()
            pendingQuickLookFollow = nil
            return
        }
        if level > 0, let parentIdx = pathIndices[level - 1] {
            focus = Focus(level: level - 1, index: parentIdx)
        } else if level == 0 {
            focus = Focus(level: 0, index: Focus.noFocus)
        }
        // Close this level (and deeper) if it's a peek level. Level 0 is the
        // popover itself and must never be removed by close logic.
        scheduleClose(deeperThan: max(level - 1, 0))
    }

    // MARK: - Keyboard inputs

    /// Set focus and mark it as keyboard-driven so the scroll view reacts.
    private func setKeyboardFocus(_ f: Focus) {
        focus = f
        keyboardFocusVersion &+= 1
        // Also reached by typing in the level-0 filter field, which edits
        // text directly instead of sending key intents.
        pointerParkedAt = NSEvent.mouseLocation
    }

    /// Does the peek at `level + 1` belong to the row at `index`?
    ///
    /// Compared **by URL, never by index**. Rows move without changing what
    /// they are — a sort change, an FSEvents reload, toggling Show Hidden —
    /// and an index comparison then closes a peek that is still correct, or
    /// keeps one that is stale. `mouseHover` has always compared this way;
    /// this is the shared predicate so the two can't drift apart again.
    private func childPeek(atLevel level: Int, belongsToRowAt index: Int) -> Bool {
        guard levels.indices.contains(level + 1),
              levels.indices.contains(level),
              levels[level].items.indices.contains(index) else { return false }
        let rowURL = levels[level].items[index].url
        switch levels[level + 1].content {
        case .folder:
            return levels[level + 1].source == rowURL
        case .preview(_, let previewURL):
            return previewURL == rowURL
        }
    }

    /// Move keyboard focus within a level, dropping a child peek the row being
    /// left behind had opened.
    ///
    /// A peek belongs to the row that opened it, so once focus moves off that
    /// row the peek is showing something the highlight no longer points at.
    /// Mouse hover has always handled this; the arrow keys only cancelled
    /// *pending* opens and never closed one already on screen, so a preview
    /// opened with `→` stayed up while focus wandered away from it.
    ///
    /// Every keyboard-driven focus move goes through here — arrows *and* the
    /// search field, which reaches it via `focusFirstVisibleResult`. Routing
    /// only the arrows left typing in search as a second door to the same bug.
    ///
    /// Not used by `keyboardDrillIn`: that moves focus *into* a peek it just
    /// opened, which must not be torn down.
    private func moveKeyboardFocus(to index: Int, atLevel level: Int) {
        // The `levels.count` test short-circuits the common case — arrowing a
        // list with nothing open — before any teardown work is considered.
        if levels.count > level + 1,
           !childPeek(atLevel: level, belongsToRowAt: index) {
            closeDeeperThan(level)
        }
        setKeyboardFocus(Focus(level: level, index: index))
    }

    func keyUp() {
        let l = focus.level
        guard levels.indices.contains(l) else { return }
        let visible = visibleIndices(forLevel: l)
        cancelPendingOpen()
        pendingClose?.cancel(); pendingClose = nil
        guard !visible.isEmpty else {
            moveKeyboardFocus(to: Focus.noFocus, atLevel: l)
            return
        }
        // No visible focus yet -> up jumps to the last visible item.
        let next: Int
        if let position = visible.firstIndex(of: focus.index) {
            next = visible[max(0, position - 1)]
        } else {
            next = visible.last ?? Focus.noFocus
        }
        moveKeyboardFocus(to: next, atLevel: l)
    }

    func keyDown() {
        let l = focus.level
        guard levels.indices.contains(l) else { return }
        let visible = visibleIndices(forLevel: l)
        cancelPendingOpen()
        pendingClose?.cancel(); pendingClose = nil
        guard !visible.isEmpty else {
            moveKeyboardFocus(to: Focus.noFocus, atLevel: l)
            return
        }
        // No visible focus yet -> down jumps to the first visible item.
        let next: Int
        if let position = visible.firstIndex(of: focus.index) {
            next = visible[min(visible.count - 1, position + 1)]
        } else {
            next = visible.first ?? Focus.noFocus
        }
        moveKeyboardFocus(to: next, atLevel: l)
    }

    func keyRight() { keyboardDrillIn() }
    func keyLeft()  { keyboardDrillOut() }

    func hasPreviewChild(ofLevel level: Int) -> Bool {
        levels.indices.contains(level + 1) && levels[level + 1].isPreview
    }

    func keyReturn() {
        let l = focus.level
        guard levels.indices.contains(l),
              levels[l].items.indices.contains(focus.index),
              isIndexVisible(focus.index, forLevel: l) else { return }
        let item = levels[l].items[focus.index]
        if l == 0, item.role == .rootShortcut, !item.exists {
            handleMissingShortcut(url: item.url)
            return
        }
        if item.isDirectory {
            keyboardDrillIn()
        } else {
            frequentStore.recordAccess(item.url)
            NSWorkspace.shared.open(item.url)
            onDismiss()
        }
    }

    func keyEscape() {
        if levels.count > 1 {
            let newLevel = levels.count - 2
            closeDeeperThan(newLevel)
        } else {
            onDismiss()
        }
    }

    private func keyboardDrillIn() {
        let l = focus.level
        guard levels.indices.contains(l),
              levels[l].items.indices.contains(focus.index),
              isIndexVisible(focus.index, forLevel: l) else { return }
        let item = levels[l].items[focus.index]
        cancelPendingOpen()
        if item.isDirectory {
            openFolderPeek(atLevel: l + 1, folder: item.url, parentIndex: focus.index)
            // Keyboard → on folder jumps focus into the new peek (spec B).
            setKeyboardFocus(Focus(level: l + 1, index: 0))
        } else if let kind = item.previewKind {
            openPreviewPeek(atLevel: l + 1, url: item.url, kind: kind, parentIndex: focus.index)
            // Preview has no rows; focus stays on the parent row.
        }
    }

    private func keyboardDrillOut() {
        cancelPendingOpen()
        let l = focus.level
        // If a preview is open one level deeper, ← closes just the preview
        // and leaves focus on the current folder listing. If the deeper level
        // is a folder peek (or nothing), ← collapses back to the parent.
        if hasPreviewChild(ofLevel: l) {
            closeDeeperThan(l)
            return
        }
        if l == 0 { onDismiss(); return }
        closeDeeperThan(l - 1)
    }

    // MARK: - Spring-loaded folders (drag hover opens peek)

    /// Called when a drag hovers a folder row long enough. Opens the peek
    /// immediately (no open delay — the spring-load delay already fired).
    func springLoadFolder(level: Int, index: Int) {
        guard levels.indices.contains(level),
              levels[level].items.indices.contains(index) else { return }
        let item = levels[level].items[index]
        guard item.isDirectory else { return }
        cancelPendingOpen()
        openFolderPeek(atLevel: level + 1, folder: item.url, parentIndex: index)
        pathIndices[level] = index
    }

    // MARK: - Click (from row onTap)

    func clickRow(level: Int, index: Int) {
        guard levels.indices.contains(level),
              levels[level].items.indices.contains(index) else { return }
        let item = levels[level].items[index]
        // Broken root shortcut — offer Remove / Locate instead of silently
        // failing (NSWorkspace.open on a nonexistent URL does nothing visible).
        if level == 0, item.role == .rootShortcut, !item.exists {
            handleMissingShortcut(url: item.url)
            return
        }
        // Everything opens in the default app on click — folders open in
        // Finder, files in their associated app. Hover handles peeks.
        frequentStore.recordAccess(item.url)
        NSWorkspace.shared.open(item.url)
        onDismiss()
    }

    /// Called from the preview window header "Open" button. Records access
    /// (for Frequent ranking) and opens the file in its default app.
    func openPreviewedFile(url: URL) {
        frequentStore.recordAccess(url)
        NSWorkspace.shared.open(url)
        onDismiss()
    }

    /// Present a "shortcut is missing" alert with Remove / Locate… / Cancel.
    /// Locate… opens NSOpenPanel; the chosen URL replaces the old one in the
    /// store (position preserved).
    private func handleMissingShortcut(url: URL) {
        let alert = NSAlert()
        alert.messageText = "\"\(url.lastPathComponent)\" can't be found"
        alert.informativeText = "The item has been moved or deleted. You can remove it from Monarch or locate it in its new place."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Locate…")
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.message = "Locate \"\(url.lastPathComponent)\""
            panel.prompt = "Choose"
            if panel.runModal() == .OK, let newURL = panel.url {
                shortcutStore.replace(oldURL: url, newURL: newURL)
            }
        case .alertSecondButtonReturn:
            onRemoveRoot?(url)
        default:
            break
        }
    }

    // MARK: - Peek open / close

    private func openFolderPeek(atLevel level: Int, folder: URL, parentIndex: Int, allowAnchorRetry: Bool = true) {
        guard let anchor = parentAnchor(forLevel: level, parentIndex: parentIndex) else {
            if allowAnchorRetry {
                DispatchQueue.main.async { [weak self] in
                    self?.openFolderPeek(atLevel: level,
                                         folder: folder,
                                         parentIndex: parentIndex,
                                         allowAnchorRetry: false)
                }
            } else {
                closeDeeperThan(level - 1)
            }
            return
        }
        closePeeks(atLevelsGreaterThan: level)
        // Install a placeholder level with empty contents; present the peek
        // immediately so hover feels instant. If this level already exists,
        // PeekWindowManager reuses that window and animates it into place.
        let placeholder = Level(source: folder, content: .folder(items: [], sections: []), isLoading: true)
        guard installLevel(placeholder, atLevel: level, parentIndex: parentIndex) else { return }
        installWatcher(forLevel: level, url: folder)
        let content = AnyView(LevelListView(level: level, model: self))
        presentPeek(atLevel: level,
                    anchor: anchor,
                    size: peekManager.defaultSize,
                    widthPolicy: .flexible(minWidth: peekManager.minimumFolderWidth),
                    content: content)

        let token = beginLoad(atLevel: level)
        Task { [weak self] in
            guard let self else { return }
            let result = await self.loadFolderAsync(folder)
            // Only apply if this level still exists, still points at `folder`,
            // and no newer load has superseded this one.
            guard self.isTokenValid(token, atLevel: level),
                  self.levels.indices.contains(level),
                  case .folder = self.levels[level].content,
                  self.levels[level].source == folder else { return }
            self.levels[level].setContents(result.items, result.sections,
                                           totalSize: result.totalSize,
                                           sourceModifiedAt: result.sourceModifiedAt,
                                           readFailure: result.readFailure,
                                           unmountedVolumeName: result.unmountedVolumeName)
            self.invalidateVisibleCache(forLevel: level)
        }
    }

    private func openPreviewPeek(atLevel level: Int, url: URL, kind: PreviewKind, parentIndex: Int, allowAnchorRetry: Bool = true) {
        guard let anchor = parentAnchor(forLevel: level, parentIndex: parentIndex) else {
            if allowAnchorRetry {
                DispatchQueue.main.async { [weak self] in
                    self?.openPreviewPeek(atLevel: level,
                                          url: url,
                                          kind: kind,
                                          parentIndex: parentIndex,
                                          allowAnchorRetry: false)
                }
            } else {
                closeDeeperThan(level - 1)
            }
            return
        }
        closePeeks(atLevelsGreaterThan: level)
        removeWatchers(forLevel: level)
        let state = Level(source: url, content: .preview(kind: kind, url: url))
        guard installLevel(state, atLevel: level, parentIndex: parentIndex) else { return }
        let content = AnyView(PreviewLevelView(level: level, url: url, kind: kind, model: self))
        presentPeek(atLevel: level,
                    anchor: anchor,
                    size: PeekWindowManager.previewSize(for: url, kind: kind),
                    content: content)
    }

    /// Inserts or replaces `state` at `level`, trims any deeper levels, and
    /// records the parent path index. Returns false if the level index is out
    /// of range (caller should bail out).
    @discardableResult
    private func installLevel(_ state: Level, atLevel level: Int, parentIndex: Int) -> Bool {
        if levels.count == level {
            levels.append(state)
        } else if levels.count > level {
            levels[level] = state
            if levels.count > level + 1 {
                levels.removeLast(levels.count - level - 1)
            }
            // Old levels beyond `level` had their own visible-index caches.
            invalidateVisibleCache()
        } else {
            return false
        }
        pathIndices[level - 1] = parentIndex
        return true
    }

    private func presentPeek(atLevel level: Int,
                             anchor: NSRect,
                             size: NSSize,
                             widthPolicy: PeekWindowManager.WidthPolicy = .fixed,
                             content: AnyView) {
        peekManager.present(atLevel: level,
                            anchor: anchor,
                            size: size,
                            widthPolicy: widthPolicy,
                            content: content)
    }

    private func parentAnchor(forLevel level: Int, parentIndex: Int) -> NSRect? {
        guard levels.indices.contains(level - 1),
              let anchor = rowFrames.frame(row: parentIndex, in: levels[level - 1].contentID),
              !anchor.isEmpty else { return nil }
        return anchor
    }

    private func scheduleClose(deeperThan level: Int) {
        pendingClose?.cancel()
        let task = DispatchWorkItem { [weak self] in
            self?.closeDeeperThan(level)
        }
        pendingClose = task
        DispatchQueue.main.asyncAfter(deadline: .now() + CascadeModel.mouseCloseDelay, execute: task)
    }

    func closeDeeperThan(_ level: Int) {
        // Level 0 is the popover; we can only close peek levels (>= 1).
        let clamped = max(level, 0)
        closePeeks(atLevelsGreaterThan: clamped)
        if focus.level > clamped {
            let idx = pathIndices[clamped] ?? Focus.noFocus
            focus = Focus(level: clamped, index: idx)
        }
    }

    private func closePeeks(atLevelsGreaterThan level: Int) {
        // Defensive clamp: never touch level 0.
        let minLevel = max(level, 0)
        for l in peekManager.levels(greaterThan: minLevel).sorted(by: >) {
            peekManager.close(level: l)
            removeWatchers(forLevel: l)
        }
        // Trim model levels beyond minLevel (keep levels[0...minLevel]).
        if levels.count > minLevel + 1 {
            levels.removeLast(levels.count - minLevel - 1)
            invalidateVisibleCache()
        }
        // Keep pathIndices[minLevel] — it records which row at the surviving
        // level opened the now-closed peek, needed for focus restoration.
        for k in pathIndices.keys where k > minLevel {
            pathIndices[k] = nil
        }
        // Clear search state for closed levels.
        for k in filterText.keys where k > minLevel { filterText.removeValue(forKey: k) }
        for k in searchVisible.keys where k > minLevel { searchVisible.removeValue(forKey: k) }
    }

    /// Click on a breadcrumb segment: collapse the cascade to that level
    /// and focus the parent's on-path row (so the user sees where they are).
    func jumpToBreadcrumb(level: Int) {
        closeDeeperThan(level)
        if let idx = pathIndices[level] {
            focus = Focus(level: level, index: idx)
        } else {
            focus = Focus(level: level, index: 0)
        }
    }

    func closeAll() {
        cancelPendingOpen()
        pendingClose?.cancel(); pendingClose = nil
        pointerParkedAt = nil
        closePeeks(atLevelsGreaterThan: 0)
        focus = Focus(level: 0, index: -1)
    }

    // Convenience: the focused level-0 shortcut, if any.
    var focusedRootShortcut: RootShortcut? {
        guard focus.level == 0,
              levels.indices.contains(0),
              levels[0].items.indices.contains(focus.index) else { return nil }
        return shortcutStore.shortcut(for: levels[0].items[focus.index].url)
    }

    func moveRoot(from: Int, to: Int) {
        shortcutStore.move(from: from, to: to)
    }

    func addToRoot(_ url: URL) {
        shortcutStore.add(url)
    }

    func setRootDisplayName(_ displayName: String?, for url: URL) {
        shortcutStore.setAlias(displayName, for: url)
    }

    func replaceRootShortcut(oldURL: URL, newURL: URL) {
        shortcutStore.replace(oldURL: oldURL, newURL: newURL)
    }

    func isInRoot(_ url: URL) -> Bool {
        shortcutStore.shortcuts.contains { $0.url == url }
    }

    /// True while the startup bookmark resolution hasn't landed yet. Level 0
    /// must show a neutral loading state instead of onboarding — the user may
    /// have saved shortcuts that simply haven't resolved.
    var isInitialShortcutLoadPending: Bool { !shortcutStore.initialLoadApplied }
}
