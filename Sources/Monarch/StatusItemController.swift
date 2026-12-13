import AppKit
import SwiftUI


@MainActor
class StatusItemController: NSObject {
    private static let hoverOpenDelay: TimeInterval = 0.20
    private static let postOpenActivationDelayNanoseconds: UInt64 = 40_000_000
    private static let postOpenRefreshDelayNanoseconds: UInt64 = 260_000_000

    private let store: ShortcutStore
    private var statusItem: NSStatusItem
    private var popover = NSPopover()
    private var sizeAtResizeStart: NSSize = .zero
    private let model: CascadeModel
    private var hoverOpenTask: DispatchWorkItem?
    private var popoverPostOpenTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var dragBeginMonitor: Any?
    private var dragEndMonitor: Any?
    private var appearanceObserver: NSKeyValueObservation?
    private var resignActiveObserver: NSObjectProtocol?
    /// True from `popoverWillClose` to `popoverDidClose` — the close
    /// animation, during which `popover.isShown` still reads true.
    private var popoverClosing = false
    /// Set while Monarch closes the popover itself (icon, hotkey, opening a
    /// file, Add Shortcut, the switch-apps backstop), so the Quick Look
    /// guard in `popoverShouldClose` refuses only AppKit's own close.
    private var closingOnPurpose = false
    /// Set only by `quickLookOpened`'s fallback: see `popoverWillClose`.
    private var keepQuickLookOnClose = false
    /// Puts the Monarch icon back after the drop checkmark (`flashAddedCheckmark`).
    private var iconRestoreTask: Task<Void, Never>?

    init(store: ShortcutStore) {
        self.store = store
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // onDismiss closes the whole UI. Passed a placeholder first; will replace below.
        var dismissRef: () -> Void = {}
        self.model = CascadeModel(folderStore: store, onDismiss: { dismissRef() })
        super.init()
        dismissRef = { [weak self] in
            self?.model.closeAll()
            self?.closePopover()
        }

        // Wire "Remove from Monarch" directly — no NotificationCenter needed.
        model.onRemoveRoot = { [weak self] url in
            self?.store.remove(url)
        }
        model.onOpenPreferences = { [weak self] in
            self?.openPreferences()
        }

        setupButton()
        buildPopover()
        setupHotkey()

        // Live-apply appearance when changed in Preferences.
        appearanceObserver = UserDefaults.standard.observe(
            \.appearanceMode, options: [.new]
        ) { [weak self] _, _ in
            DispatchQueue.main.async { self?.applyAppearance() }
        }

        QuickLookManager.shared.onOpen = { [weak self] in self?.quickLookOpened() }

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.closePopoverAfterDeactivation() }
        }
    }

    /// Backstop for the transient popover. NSPopover normally asks to close
    /// as soon as Monarch loses focus, but after files are dropped on the
    /// menu bar icon while it's open, AppKit sometimes stops asking: on
    /// 2026-12-12 a log showed Monarch resigning active with no
    /// `popoverShouldClose` call in about half the tries, leaving the
    /// popover and its peeks stuck on screen until the icon was clicked.
    ///
    /// Runs one turn later so AppKit's own close, when it works, has already
    /// started — `popoverClosing` then skips this. `performClose` goes
    /// through `popoverShouldClose`, so the mid-drag guard applies; the
    /// pointer-over-a-peek guard doesn't, as it's for clicks
    /// (`allowsClose`).
    private func closePopoverAfterDeactivation() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover.isShown, !self.popoverClosing,
                  !NSApp.isActive else { return }
            self.closePopover()
        }
    }

    /// See `QuickLookManager.settleTime`: if Monarch didn't get the front
    /// back after opening the panel, close the popover, as Quick Look
    /// always used to.
    private func quickLookOpened() {
        DispatchQueue.main.asyncAfter(deadline: .now() + QuickLookManager.settleTime) { [weak self] in
            guard let self, self.popover.isShown, !self.popoverClosing,
                  !NSApp.isActive else { return }
            self.keepQuickLookOnClose = true
            defer { self.keepQuickLookOnClose = false }
            self.closePopover()
        }
    }

    /// Monarch's own closes. Still asks `popoverShouldClose`, so the drag
    /// guard applies; the peek and Quick Look guards, which are for AppKit's
    /// own close, don't (`allowsClose`).
    private func closePopover() {
        closingOnPurpose = true
        defer { closingOnPurpose = false }
        popover.performClose(nil)
    }

    private func setupHotkey() {
        HotkeyManager.shared.onTrigger = { [weak self] in
            self?.togglePopover()
        }
        HotkeyManager.shared.installFromDefaults()
    }

    deinit {
        // Class is @MainActor; deinit is nonisolated by default in Swift 6.
        // NSStatusItem is main-thread-only, so assume isolation to access it.
        MainActor.assumeIsolated {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
    }

    private var savedPopoverSize: NSSize {
        let w = UserDefaults.standard.double(forKey: UDKey.popoverWidth)
        let h = UserDefaults.standard.double(forKey: UDKey.popoverHeight)
        return NSSize(width: w > 100 ? w : 320, height: h > 100 ? h : 440)
    }

    private func setupButton() {
        guard let button = statusItem.button else { return }
        button.title = ""
        button.image = Self.makeStatusIcon()
        button.setAccessibilityLabel("Monarch")
        button.action = #selector(handleClick)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.target = self

        // Transparent drag-target overlay. Captures file drops; passes all
        // mouse events through to the button beneath so click/right-click
        // behaviour is unchanged.
        let overlay = DropOverlayView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: button.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: button.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: button.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: button.bottomAnchor),
        ])
        overlay.onDrop = { [weak self] urls in
            guard let self else { return }
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            var changed = false
            for url in urls {
                if self.store.add(url) { changed = true }
            }
            if changed { self.flashAddedCheckmark() }
        }
        overlay.onHighlight = { [weak self] on in
            self?.statusItem.button?.highlight(on)
        }
        overlay.onHoverChange = { [weak self] inside in
            self?.handleStatusItemHover(inside)
        }
    }

    /// After a drop on the icon adds or relinks a shortcut, the icon turns
    /// into a checkmark for a second. A drop that changed nothing shows none.
    private func flashAddedCheckmark() {
        guard let button = statusItem.button,
              let check = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Shortcut added")?
                .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold)) else { return }
        check.isTemplate = true
        button.image = check
        iconRestoreTask?.cancel()
        iconRestoreTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.statusItem.button?.image = Self.makeStatusIcon()
        }
    }

    /// Loads `Resources/StatusIcon.png` from the bundle as a template image.
    /// Marked template so macOS auto-inverts it for dark menu bars and
    /// applies hover/selection tinting.
    private static func makeStatusIcon() -> NSImage {
        let pt: CGFloat = 18
        let fallback = NSImage(size: NSSize(width: pt, height: pt))

        guard let url = Bundle.main.url(forResource: "StatusIcon",
                                        withExtension: "png"),
              let img = NSImage(contentsOf: url)
        else {
            return fallback
        }
        img.size = NSSize(width: pt, height: pt)
        img.isTemplate = true
        return img
    }

    private func buildPopover() {
        let contentView = CascadeRootView(
            model: model,
            onSettingsTapped: { [weak self] in self?.showSettingsMenu() },
            onResizeBegan: { [weak self] in self?.handleResizeBegan() },
            onResizeDrag:  { [weak self] delta in self?.handleResizeDrag(delta) },
            onResizeEnded: { [weak self] in self?.handleResizeEnded() }
        )
        let visualEffect = NSVisualEffectView()
        visualEffect.material = .sidebar
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active

        let hc = NSHostingController(rootView: contentView)
        hc.sizingOptions = []
        hc.view.translatesAutoresizingMaskIntoConstraints = false
        hc.view.wantsLayer = true
        hc.view.layer?.backgroundColor = NSColor.clear.cgColor
        visualEffect.addSubview(hc.view)
        NSLayoutConstraint.activate([
            hc.view.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            hc.view.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
            hc.view.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            hc.view.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor),
        ])
        let vc = NSViewController()
        vc.view = visualEffect
        popover.contentViewController = vc
        popover.contentSize = savedPopoverSize
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
    }

    @objc private func handleClick() {
        cancelHoverOpen()
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            showQuitMenu()
        } else {
            togglePopover()
        }
    }

    func openPopover() {
        guard let button = statusItem.button else { return }
        cancelHoverOpen()
        // A panel left up by the Quick Look fallback (`quickLookOpened`)
        // would come back on top with the keyboard, taking ⌘C and the row
        // keys from the popover.
        QuickLookManager.shared.close()
        applyAppearance()
        popover.contentSize = savedPopoverSize
        popoverClosing = false
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        schedulePopoverPostOpenWork()
    }

    private func schedulePopoverPostOpenWork() {
        popoverPostOpenTask?.cancel()
        popoverPostOpenTask = Task { @MainActor [weak self] in
            defer { self?.popoverPostOpenTask = nil }
            try? await Task.sleep(nanoseconds: Self.postOpenActivationDelayNanoseconds)
            guard !Task.isCancelled,
                  let self,
                  self.popover.isShown else { return }
            self.popover.contentViewController?.view.window?.makeKey()
            NSApp.activate(ignoringOtherApps: true)
            self.installKeyMonitor()
            self.installDragMonitor()
            try? await Task.sleep(nanoseconds: Self.postOpenRefreshDelayNanoseconds)
            guard !Task.isCancelled, self.popover.isShown else { return }
            self.model.reloadAll()
        }
    }

    private func handleStatusItemHover(_ inside: Bool) {
        guard UserDefaults.standard.bool(forKey: UDKey.openPopoverOnHover) else {
            cancelHoverOpen()
            return
        }
        if inside {
            scheduleHoverOpen()
        } else {
            cancelHoverOpen()
        }
    }

    private func scheduleHoverOpen() {
        guard !popover.isShown, !model.externalDragActive else { return }
        cancelHoverOpen()
        let task = DispatchWorkItem { [weak self] in
            guard let self,
                  UserDefaults.standard.bool(forKey: UDKey.openPopoverOnHover),
                  !self.popover.isShown,
                  !self.model.externalDragActive else { return }
            self.openPopover()
        }
        hoverOpenTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverOpenDelay, execute: task)
    }

    private func cancelHoverOpen() {
        hoverOpenTask?.cancel()
        hoverOpenTask = nil
    }

    private func applyAppearance() {
        let mode = AppearanceMode(
            rawValue: UserDefaults.standard.string(forKey: UDKey.appearanceMode) ?? ""
        ) ?? .system
        popover.appearance = mode.nsAppearance
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }

            // A modal alert (rename, display name, new folder, missing
            // shortcut) owns the keyboard; local monitors still fire during
            // runModal, and intercepting here would swallow typing into the
            // alert's text field whenever a search filter is active.
            if NSApp.modalWindow != nil { return event }

            // ⌘,: open Preferences.
            if event.keyCode == 43,
               event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command {
                self.openPreferences()
                return nil
            }

            // While Quick Look is open, Esc closes it alone and ↑/↓ move the
            // highlight it follows. Typed into the panel, Space closes it too
            // and every other key is the panel's: ←/→ used to move between
            // levels hidden behind it, and Esc closed the popover and left
            // the panel up.
            let quickLook = QuickLookManager.shared
            let inPanel = quickLook.isPanel(event.window)
            if quickLook.isOpen, inPanel || event.window === self.popoverWindow {
                switch QuickLookManager.keyAction(keyCode: event.keyCode,
                                                  modifiers: event.modifierFlags) {
                case .close where inPanel || event.keyCode == 53:
                    quickLook.close()
                    return nil
                case .moveUp where inPanel && quickLook.followsHighlight:
                    return self.stepFromQuickLook(.moveUp) ? nil : event
                case .moveDown where inPanel && quickLook.followsHighlight:
                    return self.stepFromQuickLook(.moveDown) ? nil : event
                default:
                    if inPanel { return event }
                }
            }

            let textFieldActive = self.isPopoverTextFieldActive
            if let intent = self.keyIntent(for: event, popoverTextFieldActive: textFieldActive) {
                return self.handleKeyIntent(intent) ? nil : event
            }
            if self.shouldSuppressStalePopoverTextInput(event, popoverTextFieldActive: textFieldActive) {
                return nil
            }
            return event
        }
    }

    private var popoverWindow: NSWindow? {
        popover.contentViewController?.view.window
    }

    private var isPopoverTextFieldActive: Bool {
        popoverWindow?.firstResponder is NSTextView
    }

    private func keyIntent(for event: NSEvent,
                           popoverTextFieldActive: Bool) -> CascadeModel.KeyIntent? {
        // ⌘F: show/focus search bar, even when the search field is active.
        if event.keyCode == 3,
           event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command {
            return .showSearch
        }

        if let intent = rowShortcutIntent(for: event, popoverTextFieldActive: popoverTextFieldActive) {
            return intent
        }

        // Let system/app shortcuts that use these modifiers pass through.
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
            return nil
        }

        let activeLevel = model.focus.level
        let activeSearchVisible = model.searchVisible[activeLevel] == true

        switch event.keyCode {
        case 126: return .moveUp
        case 125: return .moveDown
        case 124: return .moveRight
        case 123:
            // In the level-0 search field, left arrow should still edit the query
            // unless a preview is open; then it should close that preview first.
            if popoverTextFieldActive,
               activeLevel == 0,
               activeSearchVisible,
               !model.hasPreviewChild(ofLevel: activeLevel) {
                return nil
            }
            return .moveLeft
        case 36, 76:
            return .openFocused
        case 53:
            return .escape
        case 49:
            if activeSearchVisible {
                if popoverTextFieldActive, activeLevel == 0 { return nil }
                return .insertSearchText(" ")
            }
            return .quickLookFocused
        case 51:
            guard activeSearchVisible else { return nil }
            if popoverTextFieldActive, activeLevel == 0 { return nil }
            return .deleteSearchBackward
        default:
            guard let text = printableText(from: event) else { return nil }
            if activeSearchVisible {
                if popoverTextFieldActive, activeLevel == 0 { return nil }
                return .insertSearchText(text)
            }
            // No filter open: typing starts one (the model opens it). Only
            // for keystrokes aimed at the popover — this monitor sees every
            // key event in the app, and typing into Preferences or the Quick
            // Look panel must stay there.
            guard event.window === popoverWindow else { return nil }
            return .insertSearchText(text)
        }
    }

    /// Finder's keys on the highlighted row: ⌘C copy, ⌥⌘C copy path,
    /// ⌘↩ show in Finder, ⌘I Get Info, ⌘⌫ move to Trash. The row's context
    /// menu lists the same keys, so these must keep working wherever it does.
    private func rowShortcutIntent(for event: NSEvent,
                                   popoverTextFieldActive: Bool) -> CascadeModel.KeyIntent? {
        // Keystrokes aimed at the popover only. This monitor sees every key
        // event in the app, and ⌘C or ⌘⌫ typed into a Preferences field
        // must edit that field, not copy or trash the highlighted row.
        guard event.window === popoverWindow else { return nil }
        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        let level = model.focus.level
        // ⌘C and ⌘⌫ are text-editing keys too. While the header's filter
        // field is being edited they belong to it: copy the selected text,
        // delete to the start of the line. ⌘C only with the highlight at the
        // top level (in a peek it copies the highlighted row, which does no
        // harm); ⌘⌫ wherever the highlight is (`commandDeleteIntent`).
        let editingRootFilter = popoverTextFieldActive && level == 0

        switch event.keyCode {
        case 8 where modifiers == .command:                     // C
            return editingRootFilter ? nil : .copyFocused
        case 8 where modifiers == [.command, .option]:
            return editingRootFilter ? nil : .copyFocusedPaths
        case 36 where modifiers == .command, 76 where modifiers == .command:   // Return, Enter
            return .revealFocused
        case 34 where modifiers == .command:                    // I
            return .getInfoFocused
        case 51 where modifiers == .command:                    // Delete
            return StatusItemController.commandDeleteIntent(
                headerFieldActive: popoverTextFieldActive, level: level,
                levelFilterOpen: model.searchVisible[level] == true)
        default:
            return nil
        }
    }

    /// ⌘⌫. A filter being typed takes it, as "delete it all", never the
    /// Trash: someone clearing a filter out of habit must not lose the
    /// highlighted file. `nil` hands it to the header field, which deletes
    /// its text. A peek's filter is typed through the key monitor, not a
    /// field, so it gets `.clearSearchText`, and it comes first: it's where
    /// typing goes. The header field keeps the caret after → moves the
    /// highlight into a peek; it gets ⌘⌫ there too, though plain keys go to
    /// the peek (`shouldSuppressStalePopoverTextInput`): its filter is the
    /// one on screen with a caret. That case used to trash the peek's row.
    nonisolated static func commandDeleteIntent(headerFieldActive: Bool, level: Int,
                                                levelFilterOpen: Bool) -> CascadeModel.KeyIntent? {
        if headerFieldActive, level == 0 { return nil }
        if levelFilterOpen { return .clearSearchText }
        if headerFieldActive { return nil }
        return .trashFocused
    }

    private func handleKeyIntent(_ intent: CascadeModel.KeyIntent) -> Bool {
        switch model.handleKeyIntent(intent) {
        case .handled:
            // Quick Look follows the highlight however a key moved it. Not
            // onto a missing shortcut, which Space won't preview either.
            if QuickLookManager.shared.followsHighlight,
               let item = model.focusedVisibleItem(), item.exists {
                QuickLookManager.shared.follow(item.url)
            }
            return true
        case .quickLook(let url):
            QuickLookManager.shared.toggle(url)
            return true
        case .unhandled:
            return false
        }
    }

    /// ↑/↓ typed in the Quick Look panel step from the file it shows. On its
    /// way to the panel the pointer moves the highlight without switching
    /// the panel (only a resting pointer does), so the highlight alone can
    /// be rows away from it.
    private func stepFromQuickLook(_ intent: CascadeModel.KeyIntent) -> Bool {
        if let url = QuickLookManager.shared.previewedURL {
            model.focusQuickLookItem(url)
        }
        return handleKeyIntent(intent)
    }

    private func printableText(from event: NSEvent) -> String? {
        // AppKit reports function keys — F1–F19, Home, End, Page Up/Down,
        // forward delete — as characters in U+F700–U+F8FF. They aren't text:
        // without this, Page Down would start a filter for a private-use glyph.
        guard let chars = event.characters, !chars.isEmpty,
              chars.unicodeScalars.allSatisfy({
                  $0.value >= 32 && $0.value != 127 && !(0xF700...0xF8FF).contains($0.value)
              })
        else { return nil }
        return chars
    }

    private func shouldSuppressStalePopoverTextInput(_ event: NSEvent,
                                                     popoverTextFieldActive: Bool) -> Bool {
        guard popoverTextFieldActive,
              model.focus.level > 0,
              model.searchVisible[0] == true,
              model.searchVisible[model.focus.level] != true,
              event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        else { return false }
        return event.keyCode == 51 || printableText(from: event) != nil
    }

    private func removeKeyMonitor() {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    }

    private func installDragMonitor() {
        guard dragBeginMonitor == nil else { return }
        // Global monitors fire for events in OTHER apps — exactly what we need
        // to detect a Finder drag. leftMouseDragged marks the drag active;
        // leftMouseUp clears it once the drag ends (drop or cancel).
        //
        // leftMouseDragged arrives at mouse-move frequency for the whole
        // duration of any system-wide drag, and leftMouseUp for every click in
        // any app. Both writes are idempotent, so act only on a real state
        // transition — otherwise a single drag does hundreds of redundant
        // writes of a value the flag already holds.
        //
        // Write directly, never through DispatchQueue.main.async. These
        // handlers are already main-actor isolated — that is the only reason
        // the synchronous read of `model.externalDragActive` below compiles —
        // so a queued write would split the check and the act across two
        // run-loop turns. A dragged/up pair delivered before the queue drained
        // would then read stale state and skip a transition, leaving the flag
        // stuck: a stuck `true` swallows the next click-outside dismissal and
        // stops peeks auto-closing, a stuck `false` lets the popover close
        // mid-drag and tear down these very monitors.
        dragBeginMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
            guard let self, !self.model.externalDragActive else { return }
            self.model.externalDragActive = true
        }
        dragEndMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            guard let self, self.model.externalDragActive else { return }
            self.model.externalDragActive = false
        }
    }

    private func removeDragMonitor() {
        if let m = dragBeginMonitor { NSEvent.removeMonitor(m); dragBeginMonitor = nil }
        if let m = dragEndMonitor   { NSEvent.removeMonitor(m); dragEndMonitor = nil }
        model.externalDragActive = false
    }

    private func handleResizeBegan() {
        sizeAtResizeStart = popover.contentSize
        popover.animates = false
    }

    private func handleResizeDrag(_ delta: CGSize) {
        let newW = max(240, sizeAtResizeStart.width  + delta.width)
        let newH = max(200, sizeAtResizeStart.height + delta.height)
        popover.contentSize = NSSize(width: newW, height: newH)
    }

    private func handleResizeEnded() {
        popover.animates = true
        let sz = popover.contentSize
        guard sz.width > 100, sz.height > 100 else { return }
        UserDefaults.standard.set(Double(sz.width),  forKey: UDKey.popoverWidth)
        UserDefaults.standard.set(Double(sz.height), forKey: UDKey.popoverHeight)
    }

    func togglePopover() {
        if popover.isShown {
            closePopover()
        } else {
            openPopover()
        }
    }

    private func showQuitMenu() {
        guard let event = NSApp.currentEvent,
              let button = statusItem.button else { return }
        let menu = NSMenu()
        // Which build is running — otherwise only visible via Finder's Get
        // Info on the bundle. No action, so the menu shows it greyed out.
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        menu.addItem(withTitle: "Monarch \(version) (\(build))", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Monarch", action: #selector(quitApp), keyEquivalent: "q")
            .target = self
        NSMenu.popUpContextMenu(menu, with: event, for: button)
    }

    private func showSettingsMenu() {
        guard let event = NSApp.currentEvent,
              let button = statusItem.button else { return }

        let menu = NSMenu()
        menu.addItem(withTitle: "Add…", action: #selector(addShortcutAction), keyEquivalent: "")
            .target = self

        if let shortcut = model.focusedRootShortcut {
            menu.addItem(
                withTitle: "Remove \"\(shortcut.displayName)\"",
                action: #selector(removeCurrentShortcut),
                keyEquivalent: ""
            ).target = self
        }

        menu.addItem(.separator())

        let hiddenItem = NSMenuItem(title: "Show Hidden Files (.DS_Store stays hidden)", action: #selector(toggleHiddenFiles), keyEquivalent: "")
        hiddenItem.target = self
        hiddenItem.state = UserDefaults.standard.bool(forKey: UDKey.showHiddenFiles) ? .on : .off
        menu.addItem(hiddenItem)

        let sortByItem = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: "")
        let sortMenu = NSMenu(title: "Sort By")
        let currentSort = UserDefaults.standard.string(forKey: UDKey.sortOrder) ?? FileSortOrder.name.rawValue
        for order in FileSortOrder.allCases {
            let item = NSMenuItem(title: order.label, action: #selector(setSortOrder(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = order.rawValue
            item.state = currentSort == order.rawValue ? .on : .off
            sortMenu.addItem(item)
        }
        sortMenu.addItem(.separator())
        // Direction as two named, checkmarked choices — the same shape as a
        // peek's sort menu. A "Reverse Order" checkbox read as checked by
        // default for date sorts, whose normal direction is newest first.
        let order = FileSortOrder(rawValue: currentSort) ?? .name
        let descending = UserDefaults.standard.object(forKey: UDKey.sortDescending) as? Bool
            ?? order.defaultDescending
        for direction in [order.defaultDescending, !order.defaultDescending] {
            let item = NSMenuItem(title: order.directionLabel(descending: direction),
                                  action: #selector(setSortDirection(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = direction
            item.state = descending == direction ? .on : .off
            sortMenu.addItem(item)
        }
        sortByItem.submenu = sortMenu
        menu.addItem(sortByItem)

        menu.addItem(.separator())
        menu.addItem(withTitle: "Preferences…", action: #selector(openPreferences), keyEquivalent: ",")
            .target = self
        menu.addItem(withTitle: "Quit Monarch", action: #selector(quitApp), keyEquivalent: "q")
            .target = self

        NSMenu.popUpContextMenu(menu, with: event, for: button)
    }

    @objc private func openPreferences() {
        PreferencesWindowController.shared.show(store: store)
    }

    @objc private func addShortcutAction() {
        closePopover()
        let panel = NSOpenPanel()
        panel.title = "Add to Monarch"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            for url in panel.urls {
                self?.store.add(url)
            }
        }
    }

    @objc private func removeCurrentShortcut() {
        if let shortcut = model.focusedRootShortcut {
            store.remove(shortcut.url)
        }
    }

    @objc private func toggleHiddenFiles() {
        let current = UserDefaults.standard.bool(forKey: UDKey.showHiddenFiles)
        UserDefaults.standard.set(!current, forKey: UDKey.showHiddenFiles)
        model.reloadAll()
    }

    @objc private func setSortOrder(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        let oldRaw = UserDefaults.standard.string(forKey: UDKey.sortOrder) ?? FileSortOrder.name.rawValue
        if raw != oldRaw {
            // Reset direction to the new mode's default when switching fields.
            UserDefaults.standard.removeObject(forKey: UDKey.sortDescending)
        }
        UserDefaults.standard.set(raw, forKey: UDKey.sortOrder)
        model.reloadAll()
    }

    @objc private func setSortDirection(_ sender: NSMenuItem) {
        guard let descending = sender.representedObject as? Bool else { return }
        UserDefaults.standard.set(descending, forKey: UDKey.sortDescending)
        model.reloadAll()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

extension StatusItemController: NSPopoverDelegate {
    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        let mouse = NSEvent.mouseLocation
        let quickLook = QuickLookManager.shared
        return StatusItemController.allowsClose(
            dragActive: model.externalDragActive,
            onPurpose: closingOnPurpose,
            pointerInPeek: NSApp.windows.contains {
                $0 is PeekNSWindow && $0.isVisible && $0.frame.contains(mouse)
            },
            quickLookUp: quickLook.isOpen || quickLook.isPanel(NSApp.keyWindow),
            appActive: NSApp.isActive,
            quickLookJustOpened: quickLook.justOpened)
    }

    /// Whether the popover may close. `onPurpose` is Monarch's own close
    /// (`closePopover`: the icon, Open, the `didResignActive` backstop, the
    /// Quick Look fallback); otherwise it's AppKit's transient close.
    nonisolated static func allowsClose(dragActive: Bool, onPurpose: Bool, pointerInPeek: Bool,
                                        quickLookUp: Bool, appActive: Bool,
                                        quickLookJustOpened: Bool) -> Bool {
        // Never while a cross-app drag is in flight.
        if dragActive { return false }
        // A click inside a peek, which the transient popover counts as
        // outside. Only AppKit's close: none of Monarch's is a click there,
        // and refusing them left the popover over another app whenever the
        // pointer rested on a peek (⌘Tab; the Quick Look fallback after
        // Space on a peek row). Open closes the peeks before the popover.
        if pointerInPeek, !onPurpose { return false }
        // Quick Look follows the highlight, so the popover stays while its
        // panel is up and Monarch is in front. Opening the panel gives it
        // the keyboard, which AppKit counts as leaving the popover, and a
        // click in the panel is using it. Opening it can also hand the front
        // to another app for a moment (`QuickLookManager.settleTime`), which
        // counts as in front. Switching to another app still closes the
        // popover, through the `didResignActive` backstop.
        if !onPurpose, quickLookUp, appActive || quickLookJustOpened { return false }
        return true
    }

    func popoverWillClose(_ notification: Notification) {
        popoverClosing = true
        // Quick Look closes with the popover. Left up, it sank behind the
        // next app and came back on top with the keyboard the next time
        // Monarch opened, taking ⌘C and the other row keys. Not when
        // Monarch couldn't keep the front after opening it: closing both
        // would make Quick Look vanish just after Space. `openPopover`
        // closes that one.
        if !keepQuickLookOnClose {
            QuickLookManager.shared.close()
        }
        cancelHoverOpen()
        popoverPostOpenTask?.cancel()
        popoverPostOpenTask = nil
        removeKeyMonitor()
        removeDragMonitor()
        model.closeAll()
        // Each open starts unfiltered. Now that any keystroke starts a
        // filter, a leftover one would greet the next open with a partial
        // list and no hint why.
        model.hideSearch(forLevel: 0)
        guard let window = popover.contentViewController?.view.window,
              let sz = window.contentView?.frame.size,
              sz.width > 100, sz.height > 100 else { return }
        UserDefaults.standard.set(Double(sz.width),  forKey: UDKey.popoverWidth)
        UserDefaults.standard.set(Double(sz.height), forKey: UDKey.popoverHeight)
    }

    func popoverDidClose(_ notification: Notification) {
        popoverClosing = false
    }
}

// MARK: - Drag-to-add overlay

/// Invisible view that sits over the status bar button and accepts file drops.
/// Overrides hitTest → nil so all mouse events fall through to the button.
private class DropOverlayView: NSView {
    var onDrop: (([URL]) -> Void)?
    var onHighlight: ((Bool) -> Void)?
    var onHoverChange: ((Bool) -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    // Transparent to clicks — lets the NSStatusBarButton handle them.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        trackingAreaRef = trackingArea
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChange?(false)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) else { return [] }
        onHoverChange?(false)
        onHighlight?(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onHighlight?(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        onHighlight?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }
}
