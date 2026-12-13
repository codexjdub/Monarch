import XCTest
@testable import Monarch

/// Row frames live outside the published levels (`CascadeModel.RowFrameTable`),
/// filed under each level's `contentID`. Peek placement relies on one rule:
/// a frame never outlives the contents it was saved for, without any write
/// site having to remember to clear it.
final class RowFrameTableTests: XCTestCase {
    typealias Level = CascadeModel.Level
    typealias Table = CascadeModel.RowFrameTable

    private let rowFrame = NSRect(x: 10, y: 20, width: 200, height: 24)

    @MainActor
    private func folderLevel(_ items: [FileItem] = []) -> Level {
        Level(source: URL(fileURLWithPath: "/tmp/RowFrameTableTests"),
              content: .folder(items: items, sections: []))
    }

    @MainActor
    func testFrameIsFoundUnderTheContentItWasSavedFor() {
        let level = folderLevel()
        var table = Table()
        table.set(rowFrame, row: 3, in: level.contentID, liveIDs: [level.contentID])
        XCTAssertEqual(table.frame(row: 3, in: level.contentID), rowFrame)
        XCTAssertNil(table.frame(row: 4, in: level.contentID))
    }

    @MainActor
    func testReplacingContentsHidesTheOldFrames() {
        var level = folderLevel()
        var table = Table()
        table.set(rowFrame, row: 0, in: level.contentID, liveIDs: [level.contentID])
        level.setContents([], [])
        XCTAssertNil(table.frame(row: 0, in: level.contentID),
                     "row 0 of the new contents must not pick up the old row 0's frame")
    }

    @MainActor
    func testEveryNewLevelGetsItsOwnContentID() {
        XCTAssertNotEqual(folderLevel().contentID, folderLevel().contentID,
                          "a replacement level must not inherit the frames of the one it replaces")
    }

    @MainActor
    func testTextPreviewUpgradeKeepsTheFrames() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RowFrameTableTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("notes.zzqqx")
        try "plain words\n".data(using: .utf8)!.write(to: url)
        let item = FileItem(url: url)
        try XCTSkipUnless(item.previewKind == nil && item.needsContentSniff,
                          "needs an unrouted, sniffable file to exercise the upgrade")

        var level = folderLevel([item])
        let before = level.contentID
        level.upgradeToTextPreview([url])
        XCTAssertEqual(level.items.first?.previewKind, .text, "the upgrade must have happened")
        XCTAssertEqual(level.contentID, before,
                       "same rows, so their frames stay valid; nothing would re-report them")
    }

    @MainActor
    func testFilingNewContentsDropsContentsThatAreGone() {
        let closed = UUID(), opened = UUID()
        var table = Table()
        table.set(rowFrame, row: 0, in: closed, liveIDs: [closed])
        table.set(rowFrame, row: 0, in: opened, liveIDs: [opened])
        XCTAssertNil(table.frame(row: 0, in: closed))
        XCTAssertEqual(table.contentCount, 1)
    }

    @MainActor
    func testFilingNewContentsKeepsLiveOnes() {
        let parent = UUID(), child = UUID()
        var table = Table()
        table.set(rowFrame, row: 2, in: parent, liveIDs: [parent])
        table.set(rowFrame, row: 0, in: child, liveIDs: [parent, child])
        XCTAssertEqual(table.frame(row: 2, in: parent), rowFrame,
                       "opening a peek must keep its parent's frames")
        XCTAssertEqual(table.contentCount, 2)
    }

    /// Rows report on every scroll tick; only the first report for new
    /// contents should pay for collecting the live IDs.
    @MainActor
    func testLiveIDsAreCollectedOnlyForNewContents() {
        let id = UUID()
        var collected = 0
        func live() -> Set<UUID> { collected += 1; return [id] }
        var table = Table()
        for row in 0..<25 {
            table.set(rowFrame, row: row, in: id, liveIDs: live())
        }
        XCTAssertEqual(collected, 1)
        XCTAssertEqual(table.frame(row: 24, in: id), rowFrame)
    }
}
