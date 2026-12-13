import SwiftUI
import AppKit

// MARK: - Level List View
//
// Renders one peek's contents: a breadcrumb header + a scrollable list of
// rows. Peeks only — level 0 is CascadeRootView, which composes its own
// header around LevelListBody.

struct LevelListView: View {
    let level: Int
    @ObservedObject var model: CascadeModel

    private var state: CascadeModel.Level? {
        model.levels.indices.contains(level) ? model.levels[level] : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            listBody
        }
        .background(Color.clear)
        .background(WindowMouseTracker(level: level, model: model))
    }

    private var header: some View {
        HStack(spacing: 0) {
            BreadcrumbView(model: model, currentLevel: level)
            SortMenuButton(level: level, model: model)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder private var listBody: some View {
        if let state {
            if state.items.isEmpty {
                FolderEmptyStateView(state: state)
            } else {
                // Reuse LevelListBody's section-aware rendering for peek lists.
                LevelListBody(level: level, model: model)
            }
        }
    }
}

// MARK: - Folder empty state
//
// Why a peek has no rows. The one place these messages live.

private struct FolderEmptyStateView: View {
    let state: CascadeModel.Level

    var body: some View {
        VStack(spacing: 8) {
            Spacer()
            Text(message)
                .foregroundStyle(.secondary)
                .font(.system(size: 13))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            if let pane = privacyPane {
                // Opening System Settings deactivates Monarch, and the
                // transient popover closes the cascade on its own.
                Button("Open Privacy Settings") { NSWorkspace.shared.open(pane) }
                    .controlSize(.small)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var message: String {
        if let volumeName = state.unmountedVolumeName {
            return "\"\(volumeName)\" is not mounted"
        }
        switch state.readFailure {
        case .blockedByPrivacy: return "macOS is blocking Monarch from this folder"
        case .noPermission:     return "You don't have permission to see inside this folder"
        case .other:            return "Can't read folder"
        case nil:               break
        }
        if state.isLoading { return "Loading…" }
        return "Empty folder"
    }

    /// Where to grant access, for a folder macOS privacy protection withholds.
    /// Desktop, Documents, Downloads, iCloud Drive and other volumes are
    /// granted folder by folder under Files and Folders; everything else it
    /// guards (Mail, Safari, Messages…) needs Full Disk Access. Pointing at
    /// the narrower grant when it suffices avoids asking for access to
    /// everything.
    private var privacyPane: URL? {
        guard state.unmountedVolumeName == nil,
              state.readFailure == .blockedByPrivacy,
              let folder = state.source?.standardizedFileURL.path else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let perFolderRoots = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents"]
            .map { "\(home)/\($0)" } + ["/Volumes"]
        let perFolder = perFolderRoots.contains { folder == $0 || folder.hasPrefix($0 + "/") }
        let anchor = perFolder ? "Privacy_FilesAndFolders" : "Privacy_AllFiles"
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }
}

// MARK: - Hover cursor

/// Shows `cursor` while the pointer is over the view.
///
/// Pops on disappear as well as on exit. A view can leave the hierarchy under
/// a still pointer — a peek closing beneath its breadcrumb — without SwiftUI
/// sending a final `onHover(false)`, and a push without its pop leaves that
/// cursor stuck until something else resets it.
private struct HoverCursor: ViewModifier {
    let cursor: NSCursor
    @State private var pushed = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                if inside, !pushed {
                    cursor.push(); pushed = true
                } else if !inside, pushed {
                    NSCursor.pop(); pushed = false
                }
            }
            .onDisappear {
                if pushed { NSCursor.pop(); pushed = false }
            }
    }
}

private extension View {
    func hoverCursor(_ cursor: NSCursor) -> some View {
        modifier(HoverCursor(cursor: cursor))
    }
}


// MARK: - Breadcrumb
//
// Renders "Root › Sub › Sub › Current" across the top of a peek window.
// Non-current segments are clickable; clicking one collapses the cascade
// back to that level. Overflow scrolls horizontally.

struct BreadcrumbView: View {
    @ObservedObject var model: CascadeModel
    let currentLevel: Int

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(segments, id: \.level) { seg in
                    if seg.level != segments.first?.level {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    segmentLabel(seg)
                }
            }
            .padding(.trailing, 4)
        }
    }

    private struct Segment: Hashable {
        let level: Int
        let name: String
    }

    private var segments: [Segment] {
        // Levels 1...currentLevel. Each segment shows that level's source
        // folder name. Skips level 0 (the configured-roots list).
        var out: [Segment] = []
        for l in 1...currentLevel {
            guard model.levels.indices.contains(l),
                  let src = model.levels[l].source else { continue }
            out.append(Segment(level: l, name: src.lastPathComponent))
        }
        return out
    }

    @ViewBuilder
    private func segmentLabel(_ seg: Segment) -> some View {
        if seg.level == currentLevel {
            HStack(spacing: 4) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 11))
                Text(seg.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
        } else {
            Button {
                model.jumpToBreadcrumb(level: seg.level)
            } label: {
                Text(seg.name)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .hoverCursor(.pointingHand)
        }
    }
}

// MARK: - Cascade Root View
//
// Hosted inside the main NSPopover. Wraps LevelListView(level: 0) with
// an app-level header (settings button) and the resize grip.

struct CascadeRootView: View {
    @ObservedObject var model: CascadeModel
    let onSettingsTapped: () -> Void
    let onResizeBegan: () -> Void
    let onResizeDrag: (CGSize) -> Void
    let onResizeEnded: () -> Void

    /// Loaded once — body re-evaluates on every model publish (each hover
    /// moves focus), and re-reading the PNG from disk per render was
    /// measurable I/O on the hottest input path.
    private static let headerIcon: NSImage? = Bundle.main
        .url(forResource: "AppIconArtwork", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar: the filter field sits where the app's name used to.
            // The name told you which app you'd just clicked; the field is
            // what that row is for now, and it's where typing goes.
            HStack(spacing: 8) {
                if let img = Self.headerIcon {
                    Image(nsImage: img)
                        .resizable()
                        .frame(width: 20, height: 20)
                }
                RootSearchField(model: model)
                Button(action: onSettingsTapped) {
                    Image(systemName: "ellipsis.circle").font(.system(size: 15))
                }
                .buttonStyle(.plain)
                .help("Add shortcuts, preferences and more")
                .accessibilityLabel("More")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            // The level 0 list — resize grip is embedded in the footer row.
            LevelListBody(
                level: 0,
                model: model,
                onResizeBegan: onResizeBegan,
                onResizeDrag: onResizeDrag,
                onResizeEnded: onResizeEnded
            )
        }
    }
}

// MARK: - Root search field
//
// Level 0's filter, in the popover header. Until a search starts it is a
// "Type to filter" hint: typing anywhere in the popover starts one (see
// StatusItemController.keyIntent), and so does clicking the hint. Peeks keep
// their own filter row in LevelListBody — they can never become key, so
// their filter is typed through the key monitor instead of a text field.

private struct RootSearchField: View {
    @ObservedObject var model: CascadeModel
    @FocusState private var focused: Bool

    private var searching: Bool { model.searchVisible[0] == true }

    var body: some View {
        Group {
            if searching {
                HStack(spacing: 6) {
                    magnifier
                    TextField("Type to filter", text: Binding(
                        get: { model.filterText[0] ?? "" },
                        set: { model.setFilter($0, forLevel: 0, deferFocus: true) }
                    ))
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($focused)
                    Button { model.hideSearch(forLevel: 0) } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                            .font(.system(size: 13))
                    }
                    .buttonStyle(.plain)
                    .help("Clear filter")
                    .accessibilityLabel("Clear filter")
                }
            } else {
                // A button, not a tap gesture on the row: a gesture on an
                // ancestor of the text field can steal the clicks that place
                // its caret.
                Button { model.showSearch(forLevel: 0) } label: {
                    HStack(spacing: 6) {
                        magnifier
                        Text("Type to filter")
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: model.focusSearchLevel) { val in
            guard val == 0 else { return }
            model.focusSearchLevel = nil
            let caretToEnd = model.takeSearchCaretToEnd()
            DispatchQueue.main.async {
                focused = true
                if caretToEnd { Self.placeCaretAtEnd() }
            }
        }
    }

    private var magnifier: some View {
        Image(systemName: "magnifyingglass")
            .font(.system(size: 12))
            .foregroundStyle(.tertiary)
    }

    /// AppKit selects a text field's whole contents when it becomes first
    /// responder. That's right for ⌘F — retype to replace the last query —
    /// and wrong for type-to-filter, where the next keystroke would replace
    /// the character that opened the search. Retries for a few run-loop
    /// turns because the field editor only exists once SwiftUI has applied
    /// the focus change.
    private static func placeCaretAtEnd(attempt: Int = 0) {
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        } else if attempt < 5 {
            DispatchQueue.main.async { placeCaretAtEnd(attempt: attempt + 1) }
        }
    }
}

// MARK: - Sort menu button

private struct SortMenuButton: View {
    let level: Int
    @ObservedObject var model: CascadeModel

    var body: some View {
        let (currentOrder, descending) = model.sortState(forLevel: level)
        Menu {
            // Inline pickers render as native checkmarked menu items: the
            // macOS way to mark the current choice. Order and direction are
            // separate groups, the same shape as the ··· menu's Sort By.
            Picker("Sort By", selection: Binding(
                get: { currentOrder },
                set: { order in
                    guard order != currentOrder else { return }
                    model.setSort(order: order, descending: order.defaultDescending, forLevel: level)
                }
            )) {
                ForEach(FileSortOrder.allCases, id: \.self) { order in
                    Text(order.label).tag(order)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            Divider()

            Picker("Direction", selection: Binding(
                get: { descending },
                set: { model.setSort(order: currentOrder, descending: $0, forLevel: level) }
            )) {
                ForEach([currentOrder.defaultDescending, !currentOrder.defaultDescending],
                        id: \.self) { direction in
                    Text(currentOrder.directionLabel(descending: direction)).tag(direction)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
                .padding(.leading, 6)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Sort")
        .accessibilityLabel("Sort")
    }
}

// MARK: - Onboarding empty state (level 0, no folders configured yet)

private struct OnboardingEmptyView: View {
    @State private var pulse = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            // Pulsing arrow nudges toward the ··· button in the top-right corner.
            Image(systemName: "arrow.up")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .offset(x: 0, y: pulse ? -3 : 0)
                .animation(
                    .easeInOut(duration: 0.65).repeatForever(autoreverses: true),
                    value: pulse
                )
                .padding(.top, 6)
                .padding(.trailing, 14)

            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 30))
                    .foregroundStyle(.tertiary)
                Text("Nothing here yet")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("Click ··· to add a folder or file")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
        .onAppear  { pulse = true  }
        .onDisappear { pulse = false }
    }
}

// MARK: - Level List Body
//
// The list portion of a level (no header). Used by CascadeRootView (which
// composes its own header with the settings button).

struct LevelListBody: View {
    let level: Int
    @ObservedObject var model: CascadeModel
    @StateObject private var selectionState = SelectionState()

    // Resize callbacks — only provided for level 0 from CascadeRootView.
    var onResizeBegan: (() -> Void)?
    var onResizeDrag: ((CGSize) -> Void)?
    var onResizeEnded: (() -> Void)?

    @AppStorage(UDKey.rowDensity) private var densityRaw: String = RowDensity.medium.rawValue
    private var density: RowDensity { RowDensity(rawValue: densityRaw) ?? .medium }

    private var state: CascadeModel.Level? {
        model.levels.indices.contains(level) ? model.levels[level] : nil
    }

    private var activeFilter: String { model.filterText[level] ?? "" }
    private var isFiltering: Bool { !activeFilter.isEmpty }

    /// Original item indices to display. The model owns this so visible rows
    /// and keyboard navigation use identical filtering rules.
    private var displayIndices: [Int] {
        model.visibleIndices(forLevel: level)
    }

    private var activeDisplayIndex: Int? {
        guard model.focus.level == level else { return nil }
        if displayIndices.contains(model.focus.index) {
            return model.focus.index
        }
        if isFiltering,
           let highlighted = model.filterHighlightIndex[level],
           displayIndices.contains(highlighted) {
            return highlighted
        }
        return isFiltering ? displayIndices.first : nil
    }

    private var showFooter: Bool {
        UserDefaults.standard.object(forKey: UDKey.showFooterBar) as? Bool ?? true
    }
    private var selectionCount: Int { selectionState.selectedURLs.count }

    // Whether the footer (and embedded grip) will be shown.
    private func willShowFooter(state: CascadeModel.Level) -> Bool {
        selectionCount > 0 || (showFooter && !state.items.isEmpty)
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                // Level 0's filter lives in the popover header (RootSearchField).
                if level != 0, model.searchVisible[level] == true {
                    searchBarView
                    Divider()
                }
                if let state {
                    if displayIndices.isEmpty {
                        emptyView
                    } else {
                        scrollView(state: state)
                    }
                    if willShowFooter(state: state) {
                        footerView(state: state)
                    }
                }
            }

            // Fallback grip: shown only when the footer is hidden (empty list or
            // footer pref off) so the popover can still be resized.
            if let state = state, !willShowFooter(state: state),
               let onBegan = onResizeBegan, let onDrag = onResizeDrag, let onEnded = onResizeEnded {
                ResizeGripSwiftUI(onBegan: onBegan, onChanged: onDrag, onEnded: onEnded)
                    .padding(.trailing, 6)
                    .padding(.bottom, 6)
            }
        }
        .background(Color.clear)
        .background(WindowMouseTracker(level: level, model: model))
        .onReceive(selectionState.$selectedURLs) { urls in
            model.setSelectedURLs(urls, forLevel: level)
        }
        .onChange(of: model.clearSelectionVersion) { _ in
            selectionState.clear()
        }
        .onChange(of: model.filterText[level]) { _ in
            // A filter drops the rows it hides from the selection, so the
            // footer's count, the context menu and ⌘C / ⌘⌫ all act on rows
            // you can see. ⌘⌫ used to trash hidden selected rows too.
            let kept = selectionState.selectedURLs.intersection(model.visibleURLs(forLevel: level))
            if kept != selectionState.selectedURLs { selectionState.selectedURLs = kept }
        }
        .onDisappear {
            model.setSelectedURLs([], forLevel: level)
        }
    }

    // MARK: - Search bar (peeks)

    @ViewBuilder private var searchBarView: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)

            // Peek windows can never become key, so a real text field can't
            // receive focus. Instead the key monitor intercepts printable
            // keystrokes and writes them to model.filterText directly.
            // This view is a read-only display of the accumulated input.
            Group {
                if activeFilter.isEmpty {
                    Text("Type to filter").foregroundStyle(.tertiary)
                } else {
                    Text(activeFilter).foregroundStyle(.primary)
                }
            }
            .font(.system(size: 13))
            .frame(maxWidth: .infinity, alignment: .leading)

            if isFiltering {
                Button { model.hideSearch(forLevel: level) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                        .font(.system(size: 13))
                }
                .buttonStyle(.plain)
                .help("Clear filter")
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: - Empty state

    @ViewBuilder private var emptyView: some View {
        if isFiltering {
            VStack {
                Spacer()
                Text("No results for \"\(activeFilter)\"")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 13))
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if level == 0 {
            if model.isInitialShortcutLoadPending {
                // Saved shortcuts may exist but haven't resolved yet — don't
                // show onboarding, it would invite re-adding what's saved.
                VStack(spacing: 8) {
                    Spacer()
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading shortcuts…")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 13))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                OnboardingEmptyView()
            }
        } else if let state {
            // Peeks normally never get here — LevelListView shows the empty
            // state itself before this view exists — but if one does, it says
            // the same thing.
            FolderEmptyStateView(state: state)
        }
    }

    // MARK: - Footer bar

    @ViewBuilder private func footerView(state: CascadeModel.Level) -> some View {
        if selectionCount > 0 {
            selectionFooterView
        } else {
            defaultFooterView(state: state)
        }
    }

    @ViewBuilder private var selectionFooterView: some View {
        Divider()
        HStack(spacing: 8) {
            if let notice = levelNotice {
                footerNoticeView(notice)
            } else {
                Text("\(selectionCount) selected")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Clear Selection") {
                selectionState.clear()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            if let onBegan = onResizeBegan, let onDrag = onResizeDrag, let onEnded = onResizeEnded {
                ResizeGripSwiftUI(onBegan: onBegan, onChanged: onDrag, onEnded: onEnded)
                    .padding(.trailing, 8)
            }
        }
        .padding(.leading, 12)
        .padding(.vertical, 4)
        .background(Color.clear)
    }

    @ViewBuilder private func defaultFooterView(state: CascadeModel.Level) -> some View {
        let totalCount = state.items.count
        let shownCount = displayIndices.count
        let label: String = {
            let countText: String
            if isFiltering {
                countText = "\(shownCount) of \(totalCount) \(totalCount == 1 ? "item" : "items")"
            } else {
                countText = "\(totalCount) \(totalCount == 1 ? "item" : "items")"
            }
            // Level 0 shows root folders only — skip size (not a real folder listing).
            if level == 0 { return countText }
            var parts = [countText]
            if state.totalSize > 0 {
                parts.append(formatSize(state.totalSize))
            }
            if let modified = state.sourceModifiedAt {
                parts.append("Modified \(DayFormatter.string(for: modified, midSentence: true))")
            }
            return parts.joined(separator: " · ")
        }()

        Divider()
        HStack(spacing: 0) {
            Spacer()
            if let notice = levelNotice {
                footerNoticeView(notice)
            } else {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if let onBegan = onResizeBegan, let onDrag = onResizeDrag, let onEnded = onResizeEnded {
                ResizeGripSwiftUI(onBegan: onBegan, onChanged: onDrag, onEnded: onEnded)
                    .padding(.trailing, 8)
            }
        }
        .padding(.vertical, 4)
        .background(Color.clear)
    }

    /// This list's footer notice, if the current one belongs to it.
    private var levelNotice: CascadeModel.FooterNotice? {
        guard let notice = model.footerNotice, notice.level == level else { return nil }
        return notice
    }

    /// A brief confirmation ("Copied report.pdf") in place of the footer's text.
    private func footerNoticeView(_ notice: CascadeModel.FooterNotice) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark")
                .font(.system(size: 9, weight: .semibold))
            Text(notice.text)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return f
    }()

    private func formatSize(_ bytes: Int64) -> String {
        Self.byteFormatter.string(fromByteCount: bytes)
    }

    // MARK: - Scroll list

    @ViewBuilder private func scrollView(state: CascadeModel.Level) -> some View {
        ScrollViewReader { sp in
            ScrollView {
                // Level 0 is a plain VStack on purpose. Every reload gives each
                // row a new identity (the churn rowView documents), and a
                // LazyVStack holds on to the rows it replaces — about 16–18
                // reloads' worth, and reopening the popover doesn't release
                // them. Level 0's list lives as long as the app and reloads on
                // every popover open and every volume mount or unmount, so it
                // sat at 144 row views (~22 MB of live heap) behind a 9-row
                // menu. A VStack keeps at most the previous set. Peeks stay
                // lazy because a folder can hold thousands of items; the cost
                // there is extra rows while a peek on a changing folder stays
                // open.
                if level == 0 {
                    VStack(spacing: 0) { listContent(state: state) }
                } else {
                    LazyVStack(spacing: 0) { listContent(state: state) }
                }
            }
            .onChange(of: model.keyboardFocusVersion) { _ in
                let f = model.focus
                guard f.level == level,
                      state.items.indices.contains(f.index),
                      model.isIndexVisible(f.index, forLevel: level) else { return }
                withAnimation(.none) {
                    sp.scrollTo(state.items[f.index].id, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder private func listContent(state: CascadeModel.Level) -> some View {
        if isFiltering {
            // Flat filtered list, preserving original indices so
            // model calls (click, focus, spring-load) remain correct.
            ForEach(displayIndices, id: \.self) { idx in
                rowView(state: state, item: state.items[idx], idx: idx)
            }
        } else if state.sections.isEmpty {
            rowsView(state: state, range: state.items.indices)
        } else {
            ForEach(state.sections, id: \.self) { sec in
                sectionHeader(sec.title)
                rowsView(state: state, range: sec.range)
            }
        }
    }

    // MARK: - Row helpers

    @ViewBuilder
    private func sectionHeader(_ title: String) -> some View {
        if title == "Frequent" {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("Frequent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)
        } else if title == "Shortcuts" {
            VStack(spacing: 0) {
                Divider()
                    .padding(.leading, 12)
                    .padding(.trailing, 12)

                HStack {
                    Text("Your Shortcuts")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 2)
            }
            .padding(.top, 10)
        } else {
            HStack {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .textCase(.uppercase)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 2)
        }
    }

    @ViewBuilder
    private func rowView(state: CascadeModel.Level, item: FileItem, idx: Int) -> some View {
        let isActive = activeDisplayIndex == idx
        let isPath = model.pathIndices[level] == idx && level + 1 < model.levels.count
        DraggableFileRow(
            item: item,
            onTap: { model.clickRow(level: level, index: idx) },
            selectionState: selectionState,
            isFocused: isActive,
            isOnPath: isPath,
            matchText: model.filterText[level] ?? "",
            onHover: { model.mouseHover(level: level, index: idx) },
            parentFolder: state.source,
            onSpringLoad: item.isDirectory
                ? { model.springLoadFolder(level: level, index: idx) }
                : nil,
            removeFromRootHandler: level == 0 && item.role == .rootShortcut
                ? { model.onRemoveRoot?(item.url) }
                : nil,
            trashHandler: { urls in model.moveToTrash(urls, fromLevel: level) },
            replaceRootHandler: level == 0 && item.role == .rootShortcut
                ? { oldURL, newURL in model.replaceRootShortcut(oldURL: oldURL, newURL: newURL) }
                : nil,
            updateRootDisplayNameHandler: level == 0 && item.role == .rootShortcut
                ? { url, displayName in model.setRootDisplayName(displayName, for: url) }
                : nil,
            editShortcutsHandler: level == 0 && item.role == .rootShortcut
                ? { model.onOpenPreferences?() }
                : nil,
            addToRootHandler: item.role != .rootShortcut && !model.isInRoot(item.url)
                ? { model.addToRoot($0) }
                : nil,
            hideFromFrequentHandler: item.role == .frequent
                ? { FrequentStore.shared.hide(item.url) }
                : nil
        )
        // NOTE: this identity churn (focus/path state in .id, UUID item ids)
        // is currently load-bearing: RowFrameReporter only re-reports row
        // frames when views are recreated or re-laid-out, and peek anchors
        // come from those frames. Removing the churn broke hover peeks —
        // don't retry without making frame reporting identity-independent.
        .id("\(item.id.uuidString)-\(isActive ? "active" : "idle")-\(isPath ? "path" : "offpath")")
        .frame(height: density.rowHeight)
        .id(item.id)
        .background(RowFrameReporter(level: level, index: idx, model: model))
    }

    @ViewBuilder
    private func rowsView(state: CascadeModel.Level, range: Range<Int>) -> some View {
        ForEach(range, id: \.self) { idx in
            rowView(state: state, item: state.items[idx], idx: idx)
        }
    }
}

// MARK: - Resize grip

/// The grip's dots in SwiftUI; its cursor and drag in `ResizeGripNSView`.
struct ResizeGripSwiftUI: View {
    let onBegan: () -> Void
    let onChanged: (CGSize) -> Void
    let onEnded: () -> Void

    var body: some View {
        ZStack {
            Color.clear.contentShape(Rectangle())
            Path { p in
                let r: CGFloat = 1.4
                let step: CGFloat = 4.5
                let pts: [CGPoint] = [
                    CGPoint(x: step * 3, y: step * 1),
                    CGPoint(x: step * 3, y: step * 2),
                    CGPoint(x: step * 3, y: step * 3),
                    CGPoint(x: step * 2, y: step * 2),
                    CGPoint(x: step * 2, y: step * 3),
                    CGPoint(x: step * 1, y: step * 3),
                ]
                for pt in pts {
                    p.addEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r*2, height: r*2))
                }
            }
            .fill(Color.secondary.opacity(0.7))
        }
        .frame(width: 18, height: 18)
        // The AppKit view is the accessible element: with it on top, a
        // SwiftUI label no longer reached the accessibility tree.
        .accessibilityHidden(true)
        .overlay(ResizeGripTracking(onBegan: onBegan, onChanged: onChanged, onEnded: onEnded))
    }
}

private struct ResizeGripTracking: NSViewRepresentable {
    let onBegan: () -> Void
    let onChanged: (CGSize) -> Void
    let onEnded: () -> Void

    func makeNSView(context: Context) -> ResizeGripNSView {
        let view = ResizeGripNSView()
        view.toolTip = "Drag to resize"
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.handle)
        view.setAccessibilityLabel("Resize")
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ResizeGripNSView, context: Context) {
        view.onBegan = onBegan
        view.onChanged = onChanged
        view.onEnded = onEnded
    }
}

/// The grip's cursor and drag. AppKit shows the cursor that the view under
/// the pointer gives, and asks again only when the pointer crosses a
/// tracking area. Away from the grip, SwiftUI's footer takes no clicks, so
/// the view under the pointer is the window's NSVisualEffectView, which
/// gives the arrow. With nothing of its own for AppKit to cross, the grip
/// kept that arrow: a cursor pushed on hover lost to it in 4 of 6 tries
/// right after the popover opened, and SwiftUI's `pointerStyle` never
/// showed after sliding along the footer onto the grip (2026-12-13). This
/// view has its own tracking area and takes the clicks, so AppKit asks it.
final class ResizeGripNSView: NSView {
    var onBegan: () -> Void = {}
    var onChanged: (CGSize) -> Void = { _ in }
    var onEnded: () -> Void = {}

    private var area: NSTrackingArea?
    /// Where the mouse went down, while dragging: x in the window, y on the
    /// screen (see `mouseDragged`).
    private var dragStart: NSPoint?

    /// The system's diagonal frame-resize cursor, new in macOS 15. Earlier
    /// systems have no public equivalent, so they keep the arrow rather than
    /// borrow a cursor that means something else — this used to be the
    /// crosshair, which reads as "aim", not "resize".
    private static var resizeCursor: NSCursor? {
        if #available(macOS 15.0, *) {
            return NSCursor.frameResize(position: .bottomRight, directions: .all)
        }
        return nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        self.area = area
    }

    override func cursorUpdate(with event: NSEvent) {
        if let cursor = Self.resizeCursor { cursor.set() } else { super.cursorUpdate(with: event) }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        dragStart = NSPoint(x: event.locationInWindow.x, y: NSEvent.mouseLocation.y)
        Self.resizeCursor?.set()
        onBegan()
    }

    /// Sets the cursor again on every step: the pointer can outrun the
    /// 18-point grip mid-drag, and the cursor shouldn't flick back to the
    /// arrow when it does.
    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        Self.resizeCursor?.set()
        // Across, in the window, as SwiftUI's drag measured it: the popover
        // grows both ways around its icon, so its left edge moves away as it
        // widens, and the width grows twice as fast as the pointer moves.
        // That keeps the grip under the pointer. Down, on the screen: the
        // top stays put. Screen y grows upward; the callers' grows downward.
        onChanged(CGSize(width: event.locationInWindow.x - start.x,
                         height: start.y - NSEvent.mouseLocation.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard dragStart != nil else { return }
        dragStart = nil
        onEnded()
        // Let go away from the grip: nothing asks AppKit again until the
        // pointer crosses a tracking area, so put the arrow back now.
        if !bounds.contains(convert(event.locationInWindow, from: nil)) { NSCursor.arrow.set() }
    }
}
