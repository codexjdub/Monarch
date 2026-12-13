import XCTest
@testable import Monarch

/// Text the rows and footers show: the bold filter match, today's times and
/// the footer's copy confirmation.
final class RowTextTests: XCTestCase {

    // MARK: - FilterMatch

    func testFilterMatchFindsThePartThatMatched() throws {
        let name = "Q3 report.key"
        let range = try XCTUnwrap(FilterMatch.range(of: "rep", in: name))
        XCTAssertEqual(String(name[range]), "rep")
        XCTAssertEqual(name.distance(from: name.startIndex, to: range.lowerBound), 3)
    }

    func testFilterMatchIgnoresCaseAndSurroundingSpaces() throws {
        let name = "Replies"
        XCTAssertEqual(try XCTUnwrap(FilterMatch.range(of: "rEP", in: name)).lowerBound, name.startIndex)
        XCTAssertNotNil(FilterMatch.range(of: "  rep ", in: name))
    }

    func testFilterMatchIsNilWithoutAFilterOrAMatch() {
        XCTAssertNil(FilterMatch.range(of: "", in: "report.pdf"))
        XCTAssertNil(FilterMatch.range(of: "   ", in: "report.pdf"))
        XCTAssertNil(FilterMatch.range(of: "zz", in: "report.pdf"))
    }

    /// The bold must land on every row the filter keeps, and on no other:
    /// same rule as `CascadeModel.itemMatchesFilter`.
    func testFilterMatchAgreesWithTheListFilter() {
        let names = ["Report.pdf", "Q3 report.key", "Replies", "notes.md", "Café menu", "ARCHIVE"]
        for filter in ["rep", "REP", "e", "café", "chive", " md", "x"] {
            let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
            for name in names {
                XCTAssertEqual(FilterMatch.range(of: filter, in: name) != nil,
                               name.localizedCaseInsensitiveContains(trimmed),
                               "\(filter) in \(name)")
            }
        }
    }

    // MARK: - FooterNotice

    func testCopiedTextSaysWhatWasCopied() {
        typealias Notice = CascadeModel.FooterNotice
        XCTAssertEqual(Notice.copiedText(firstName: "report.pdf", count: 1, paths: false), "Copied report.pdf")
        XCTAssertEqual(Notice.copiedText(firstName: "report.pdf", count: 3, paths: false), "Copied 3 items")
        XCTAssertEqual(Notice.copiedText(firstName: "report.pdf", count: 1, paths: true), "Copied path")
        XCTAssertEqual(Notice.copiedText(firstName: "report.pdf", count: 3, paths: true), "Copied 3 paths")
    }

    /// A repeated copy must not be cleared by the previous notice's timer.
    func testEachNoticeIsDistinct() {
        let a = CascadeModel.FooterNotice(level: 1, text: "Copied path")
        let b = CascadeModel.FooterNotice(level: 1, text: "Copied path")
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a, a)
    }
}
