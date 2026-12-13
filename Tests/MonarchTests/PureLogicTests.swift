import AppKit
import XCTest
@testable import Monarch

/// Pure helpers: alias normalization, syntax inference, preview-kind mapping.
final class PureLogicTests: XCTestCase {

    // MARK: - RootShortcut.normalizedAlias

    func testAliasNormalization() {
        let url = URL(fileURLWithPath: "/Users/x/Documents")
        XCTAssertNil(RootShortcut.normalizedAlias(nil, for: url))
        XCTAssertNil(RootShortcut.normalizedAlias("   ", for: url))
        XCTAssertNil(RootShortcut.normalizedAlias("Documents", for: url),
                     "alias equal to the real name is redundant and dropped")
        XCTAssertEqual(RootShortcut.normalizedAlias("  Docs  ", for: url), "Docs")
    }

    // MARK: - SyntaxKind.infer

    func testSyntaxInference() {
        func kind(_ name: String) -> SyntaxKind {
            SyntaxKind.infer(url: URL(fileURLWithPath: "/tmp/\(name)"))
        }
        XCTAssertEqual(kind("main.swift"), .swift)
        XCTAssertEqual(kind("readme.md"), .markdown)
        XCTAssertEqual(kind("config.yaml"), .yaml)
        XCTAssertEqual(kind("Makefile"), .shell)
        XCTAssertEqual(kind(".env.local"), .yaml)
        XCTAssertEqual(kind("index.tsx"), .cLike)
        XCTAssertEqual(kind("notes.unknownext"), .plain)
    }

    // MARK: - FileItem.previewKind (real temp files: init stats the URL)

    func testPreviewKindMapping() throws {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("PureLogicTests-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        func item(_ name: String) throws -> FileItem {
            let url = dir.appendingPathComponent(name)
            try Data().write(to: url)
            return FileItem(url: url)
        }

        XCTAssertEqual(try item("photo.png").previewKind, .image)
        XCTAssertEqual(try item("notes.txt").previewKind, .text)
        XCTAssertEqual(try item("code.swift").previewKind, .text)
        XCTAssertEqual(try item("doc.pdf").previewKind, .pdf)
        XCTAssertEqual(try item("guide.md").previewKind, .markdown)
        XCTAssertEqual(try item("bundle.zip").previewKind, .archive)
        XCTAssertEqual(try item("letter.docx").previewKind, .quicklook)
        XCTAssertEqual(try item(".gitignore").previewKind, .text,
                       "known dotfile names preview as text")
        // Unresolved at init — layer 3 decides these, in loadFolder.
        let mystery = try item("mystery")
        XCTAssertNil(mystery.previewKind, "no extension: init leaves it unresolved")
        XCTAssertTrue(mystery.needsContentSniff, "extensionless files are sniff candidates")

        let folder = FileItem(url: dir)
        XCTAssertNil(folder.previewKind, "directories never get a file preview")
        XCTAssertTrue(folder.isDirectory)
        XCTAssertTrue(folder.exists)

        let missing = FileItem(url: dir.appendingPathComponent("nope.txt"))
        XCTAssertFalse(missing.exists, "missing paths drive the greyed-row treatment")
        XCTAssertFalse(missing.needsContentSniff, "never sniff a path that isn't there")
    }

    // MARK: - Preview routing layers 2 and 3

    /// Temp directory helper shared by the sniffing tests.
    private func makeDir(_ label: String) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("PureLogicTests-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Every plain text file must end up previewable, whichever layer gets it.
    ///
    /// Deliberately does NOT assert which layer resolves a given extension.
    /// Layer 2's coverage depends on installed software — `.tex` resolves as
    /// `org.tug.tex` on a machine with TeX and `.hs` as a Haskell script where
    /// GHC is present, but both fall through to layer 3 on a clean CI runner.
    /// That variation is the design working, not a defect, so assert the
    /// contract that actually holds everywhere: nothing plain text is dropped.
    func testPlainTextAlwaysReachesTextPreview() throws {
        let dir = try makeDir("layers")
        defer { try? FileManager.default.removeItem(at: dir) }

        let names = ["patch.diff", "rules.mk", "paper.tex", "main.hs", "run.command",
                     "window.qml", "config.before-systray-after-scratchpad", "COPYING"]
        for name in names {
            try "plain text content\n".data(using: .utf8)!
                .write(to: dir.appendingPathComponent(name))
        }
        var items = names.map { FileItem(url: dir.appendingPathComponent($0)) }

        // Before the sniff pass every one is either already routed or queued
        // for layer 3 — never silently unpreviewable.
        for item in items {
            XCTAssertTrue(item.previewKind == .text || item.needsContentSniff,
                          "\(item.name) must be resolved or queued, not dropped")
        }

        FileItem.resolveUnclassifiedText(in: &items)
        for item in items {
            XCTAssertEqual(item.previewKind, .text,
                           "\(item.name) is plain text and must preview as text")
        }
    }

    /// Layer 3 gate: only genuinely unclassified files become candidates.
    /// (`photo.png` below also covers "a type we already route never costs a
    /// read" — it resolves at layer 1, so the layer-2 skip is not what's under
    /// test there; asserting that directly would need a system-known non-text
    /// extension outside every allowlist, which is machine-dependent.)
    func testContentSniffCandidates() throws {
        let dir = try makeDir("candidates")
        defer { try? FileManager.default.removeItem(at: dir) }

        func item(_ name: String) throws -> FileItem {
            let url = dir.appendingPathComponent(name)
            try "content".data(using: .utf8)!.write(to: url)
            return FileItem(url: url)
        }

        // Suffixes nothing can plausibly register, plus an extensionless file
        // (empty extension always means "ask the bytes"). Real-world examples
        // like .qml aren't used here: they'd start failing the day someone
        // installs an app that claims the type — the same machine-dependence
        // that broke the first version of these tests in CI.
        for name in ["notes.zzqqx", "config.before-systray-after-scratchpad", "COPYING"] {
            XCTAssertTrue(try item(name).needsContentSniff, "\(name) must be sniffed")
        }
        // Already routed by the allowlists — nothing left to decide.
        for name in ["notes.txt", "photo.png", "letter.docx"] {
            XCTAssertFalse(try item(name).needsContentSniff, "\(name) is already routed")
        }
    }

    func testLooksLikeText() throws {
        let dir = try makeDir("sniff")
        defer { try? FileManager.default.removeItem(at: dir) }

        func write(_ name: String, _ data: Data) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }

        XCTAssertTrue(FileItem.looksLikeText(
            at: try write("utf8", "import QtQuick\nRectangle { }\n".data(using: .utf8)!)))

        XCTAssertFalse(FileItem.looksLikeText(
            at: try write("binary", Data([0x7F, 0x45, 0x4C, 0x46, 0x00, 0x01, 0x02]))),
            "a NUL byte means binary")

        XCTAssertFalse(FileItem.looksLikeText(at: try write("empty", Data())),
                       "nothing to preview in an empty file")

        XCTAssertFalse(FileItem.looksLikeText(at: dir.appendingPathComponent("absent")))
        XCTAssertFalse(FileItem.looksLikeText(at: dir), "a directory is not text")

        // The read cap can land mid-character. Both of these are valid UTF-8
        // files whose multi-byte character straddles the 4096-byte boundary;
        // without trimming the incomplete tail they'd be misread as binary.
        for pad in [FileItem.sniffByteCount - 1, FileItem.sniffByteCount - 2] {
            var data = Data(repeating: UInt8(ascii: "a"), count: pad)
            data.append("€ trailing text".data(using: .utf8)!)   // € is 3 bytes
            XCTAssertTrue(FileItem.looksLikeText(at: try write("straddle-\(pad)", data)),
                          "character split across the read cap must still read as text")
        }

        // A read shorter than the cap can split a character too — network
        // filesystems return short reads. Trimming must not be conditional on
        // having read exactly `sniffByteCount`.
        var shortSplit = Data(repeating: UInt8(ascii: "a"), count: 100)
        shortSplit.append(Data([0xE2, 0x82]))   // first two bytes of €
        XCTAssertTrue(FileItem.looksLikeText(at: try write("shortsplit", shortSplit)),
                      "a split character below the cap must still read as text")

        // ...but only bytes that could BE a split character may be dropped.
        // 0xFF starts no UTF-8 sequence, so it must survive to fail the decode.
        var stray = Data(repeating: UInt8(ascii: "a"), count: FileItem.sniffByteCount - 1)
        stray.append(0xFF)
        stray.append(0x41)
        XCTAssertFalse(FileItem.looksLikeText(at: try write("stray", stray)),
                       "a stray invalid byte must not be trimmed away")
    }

    /// The trim must remove a cut-off character and nothing else.
    func testDroppingTruncatedTrailingCharacter() {
        let cap = FileItem.sniffByteCount

        var complete = Data(repeating: UInt8(ascii: "a"), count: cap - 3)
        complete.append("€".data(using: .utf8)!)        // ends exactly at the cap
        XCTAssertEqual(FileItem.droppingTruncatedTrailingCharacter(complete).count, cap,
                       "a complete character at the boundary must be kept")

        var split = Data(repeating: UInt8(ascii: "a"), count: cap - 2)
        split.append("€".data(using: .utf8)!)           // last byte falls past the cap
        XCTAssertEqual(
            FileItem.droppingTruncatedTrailingCharacter(split.prefix(cap)).count, cap - 2,
            "a split character must be dropped whole")

        let invalid = Data([0x61, 0x62, 0xFF])
        XCTAssertEqual(FileItem.droppingTruncatedTrailingCharacter(invalid), invalid,
                       "a byte that starts no sequence is left for the decoder")

        let ascii = Data([0x61, 0x62, 0x63])
        XCTAssertEqual(FileItem.droppingTruncatedTrailingCharacter(ascii), ascii)

        let onlyLead = Data([0xE2])
        XCTAssertEqual(FileItem.droppingTruncatedTrailingCharacter(onlyLead), onlyLead,
                       "trimming must never consume everything that was read")
    }

    /// The sniff pass is capped so a directory of thousands of unknown-type
    /// files can't inflate folder load time.
    func testContentSniffRespectsBudget() throws {
        let dir = try makeDir("budget")
        defer { try? FileManager.default.removeItem(at: dir) }

        for i in 0..<50 {
            try "text".data(using: .utf8)!
                .write(to: dir.appendingPathComponent("f\(i).unknownext"))
        }
        var items = try FileManager.default
            .contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .map { FileItem(url: $0) }
        XCTAssertEqual(items.filter(\.needsContentSniff).count, 50)

        FileItem.resolveUnclassifiedText(in: &items, budget: 10)
        XCTAssertEqual(items.filter { $0.previewKind == .text }.count, 10,
                       "only `budget` files are read; the rest stay unresolved")
    }

    /// End-to-end: loadFolder must upgrade unclassified text files to `.text`
    /// and leave binaries alone. This is the behaviour that makes .qml and
    /// arbitrary suffixes previewable at all.
    func testLoadFolderResolvesUnknownTextViaSniff() throws {
        let dir = try makeDir("loadfolder")
        defer { try? FileManager.default.removeItem(at: dir) }

        try "import QtQuick\nRectangle { }\n".data(using: .utf8)!
            .write(to: dir.appendingPathComponent("window.qml"))
        try "port = 8080\n".data(using: .utf8)!
            .write(to: dir.appendingPathComponent("config.before-systray-after-scratchpad"))
        try Data([0x00, 0x01, 0x02, 0x03])
            .write(to: dir.appendingPathComponent("blob.bin"))
        try "plain\n".data(using: .utf8)!
            .write(to: dir.appendingPathComponent("readme.txt"))

        let contents = CascadeModel.loadFolder(dir, pinnedURLs: [], sortOrder: .name,
                                               showHidden: false, descending: false)
        func kind(_ name: String) -> PreviewKind?? {
            contents.items.first { $0.name == name }?.previewKind
        }

        XCTAssertEqual(kind("window.qml"), .text, "unknown extension, text content")
        XCTAssertEqual(kind("config.before-systray-after-scratchpad"), .text,
                       "arbitrary suffix no allowlist could ever cover")
        XCTAssertEqual(kind("readme.txt"), .text, "allowlist path still works")
        XCTAssertEqual(kind("blob.bin"), PreviewKind?.none,
                       "binary content stays unpreviewable")
    }

    // MARK: - Folder read failures

    /// The empty state names the cause, so loadFolder must tell file
    /// permissions apart from everything else. The privacy case (EPERM) can't
    /// be produced here — it needs a TCC-protected folder, and what CI's
    /// runner may read isn't ours to know — so it is covered by the shared
    /// POSIX mapping this exercises.
    func testLoadFolderClassifiesReadFailures() throws {
        let dir = try makeDir("readfailure")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
        func load(_ url: URL) -> CascadeModel.FolderContents {
            CascadeModel.loadFolder(url, pinnedURLs: [], sortOrder: .name,
                                    showHidden: false, descending: false)
        }

        XCTAssertEqual(load(dir).readFailure, .noPermission, "chmod 000 is EACCES")
        // Outside `dir`: a path *inside* the locked folder fails with EACCES
        // too, since the lookup can't get through it.
        let missing = dir.deletingLastPathComponent()
            .appendingPathComponent("PureLogicTests-absent-\(UUID().uuidString)")
        XCTAssertEqual(load(missing).readFailure, .other,
                       "a missing path is neither permission case")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        XCTAssertNil(load(dir).readFailure, "a readable folder reports no failure")
    }

    // MARK: - QuickLookManager.keyAction

    /// Keys typed while the Quick Look panel has the keyboard. ←/→ once moved
    /// between levels hidden behind the panel, and Esc closed the popover
    /// while leaving the panel up.
    func testQuickLookKeyAction() {
        func action(_ code: UInt16, _ mods: NSEvent.ModifierFlags = []) -> QuickLookManager.KeyAction {
            QuickLookManager.keyAction(keyCode: code, modifiers: mods)
        }
        // Arrow events carry .numericPad and .function; those don't count.
        let arrow: NSEvent.ModifierFlags = [.numericPad, .function]
        XCTAssertEqual(action(126, arrow), .moveUp)
        XCTAssertEqual(action(125, arrow), .moveDown)
        XCTAssertEqual(action(49), .close, "Space closes the panel")
        XCTAssertEqual(action(53), .close, "Esc closes the panel, not the popover")
        XCTAssertEqual(action(123, arrow), .passThrough, "← stays with the panel")
        XCTAssertEqual(action(124, arrow), .passThrough, "→ stays with the panel")
        XCTAssertEqual(action(125, arrow.union(.command)), .passThrough, "⌘↓ is the panel's")
        XCTAssertEqual(action(125, arrow.union(.shift)), .passThrough)
        XCTAssertEqual(action(0), .passThrough, "a letter is the panel's")
    }

    /// The Quick Look panel's ↑/↓ step from the file it shows. On its way to
    /// the panel the pointer left the highlight on other rows, and the peek
    /// holding the file closed, so ↓ previewed the next top-level shortcut.
    func testQuickLookAnchor() {
        let file = URL(fileURLWithPath: "/tmp/Alpha/report.txt")
        let other = URL(fileURLWithPath: "/tmp/Alpha/old-file.txt")
        let alpha = URL(fileURLWithPath: "/tmp/Alpha")
        // Level 0 shows the file as a Frequent row too; level 1 is its peek.
        let rows: [[(index: Int, url: URL)]] = [
            [(0, alpha), (3, file)],
            [(0, other), (2, file)],
        ]
        func anchor(_ focusLevel: Int, _ rows: [[(index: Int, url: URL)]]) -> CascadeModel.Focus? {
            CascadeModel.quickLookAnchor(for: file, focusLevel: focusLevel, visibleRows: rows)
        }
        XCTAssertEqual(anchor(1, rows), CascadeModel.Focus(level: 1, index: 2),
                       "the highlighted level wins, by item index, not visible position")
        XCTAssertEqual(anchor(0, rows), CascadeModel.Focus(level: 0, index: 3),
                       "Space on the Frequent row steps through level 0")
        XCTAssertEqual(anchor(2, rows), CascadeModel.Focus(level: 1, index: 2),
                       "a focus past the open levels falls back to the deepest one with the file")
        XCTAssertEqual(anchor(1, [rows[0], [(0, other)]]), CascadeModel.Focus(level: 0, index: 3),
                       "filtered out of the peek: found at level 0")
        XCTAssertNil(anchor(0, [[(0, alpha)], [(0, other)]]), "gone everywhere: the highlight stays")
    }

    /// When the popover may close. The pointer-over-a-peek guard once
    /// refused Monarch's own closes too, leaving the popover over another
    /// app after ⌘Tab with the pointer resting on a peek.
    func testPopoverCloseRule() {
        func allows(drag: Bool = false, purpose: Bool = false, peek: Bool = false,
                    quickLook: Bool = false, active: Bool = true, justOpened: Bool = false) -> Bool {
            StatusItemController.allowsClose(dragActive: drag, onPurpose: purpose, pointerInPeek: peek,
                                             quickLookUp: quickLook, appActive: active,
                                             quickLookJustOpened: justOpened)
        }
        XCTAssertTrue(allows(), "a click outside")
        XCTAssertFalse(allows(peek: true), "a click inside a peek")
        XCTAssertTrue(allows(purpose: true, peek: true, active: false),
                      "the backstop after ⌘Tab, pointer resting on a peek")
        XCTAssertTrue(allows(purpose: true, peek: true, quickLook: true, active: false),
                      "the Quick Look fallback after Space on a peek row")
        XCTAssertFalse(allows(drag: true), "never mid-drag")
        XCTAssertFalse(allows(drag: true, purpose: true, active: false), "not even Monarch's own close")
        XCTAssertFalse(allows(quickLook: true), "the panel taking the keyboard")
        XCTAssertFalse(allows(quickLook: true, active: false, justOpened: true),
                       "the front handed away just after the panel opened")
        XCTAssertTrue(allows(quickLook: true, active: false), "another app, after the settle time")
        XCTAssertTrue(allows(purpose: true, quickLook: true), "Monarch's own close with the panel up")
    }

    /// ⌘⌫ with a filter being typed clears it and never trashes. With the
    /// caret still in the header field after → into a peek, it trashed the
    /// peek's highlighted row.
    func testCommandDeleteIntent() {
        func intent(field: Bool, level: Int, filter: Bool) -> CascadeModel.KeyIntent? {
            StatusItemController.commandDeleteIntent(headerFieldActive: field, level: level,
                                                     levelFilterOpen: filter)
        }
        XCTAssertNil(intent(field: true, level: 0, filter: true), "the header field deletes its text")
        XCTAssertNil(intent(field: true, level: 1, filter: false),
                     "caret in the header, highlight in a peek: still the field's")
        XCTAssertEqual(intent(field: true, level: 1, filter: true), .clearSearchText,
                       "the peek's own filter, where typing goes, comes first")
        XCTAssertEqual(intent(field: false, level: 1, filter: true), .clearSearchText)
        XCTAssertEqual(intent(field: false, level: 1, filter: false), .trashFocused)
        XCTAssertEqual(intent(field: false, level: 0, filter: false), .trashFocused)
    }

    /// Keyboard actions act on the selection only where the highlight is in
    /// it, and only on rows on screen: ⌘⌫ trashed selected rows a filter hid.
    func testActionTargets() {
        let a = URL(fileURLWithPath: "/tmp/f/a.txt")
        let b = URL(fileURLWithPath: "/tmp/f/b.txt")
        let c = URL(fileURLWithPath: "/tmp/f/c.txt")
        func targets(_ highlighted: URL, _ selected: Set<URL>, _ visible: Set<URL>) -> [URL] {
            CascadeModel.actionTargets(highlighted: highlighted, selected: selected, visible: visible)
        }
        XCTAssertEqual(targets(a, [], [a, b, c]), [a], "no selection: the highlighted row")
        XCTAssertEqual(targets(c, [a, b], [a, b, c]), [c], "a selection elsewhere is left alone")
        XCTAssertEqual(targets(b, [c, a, b], [a, b, c]), [a, b, c], "the selection, in name order")
        XCTAssertEqual(targets(a, [a, b, c], [a]), [a], "a filter showing only a: just a")
        XCTAssertEqual(targets(a, [a, b, c], [a, c]), [a, c], "hidden b is left out")
    }

    /// Trashing top-level shortcuts removes every one of them, not only a
    /// single item: the rest stayed as broken rows.
    func testRootShortcutURLs() {
        let one = URL(fileURLWithPath: "/tmp/One")
        let two = URL(fileURLWithPath: "/tmp/Two")
        let recent = URL(fileURLWithPath: "/tmp/Other/recent.txt")
        let items = [FileItem(url: one, role: .rootShortcut),
                     FileItem(url: two, role: .rootShortcut),
                     FileItem(url: recent)]
        XCTAssertEqual(CascadeModel.rootShortcutURLs(among: [one, two, recent], in: items), [one, two])
        XCTAssertEqual(CascadeModel.rootShortcutURLs(among: [recent], in: items), [],
                       "a Frequent row is no shortcut")
        XCTAssertEqual(CascadeModel.rootShortcutURLs(among: [two], in: items), [two])
    }
}
