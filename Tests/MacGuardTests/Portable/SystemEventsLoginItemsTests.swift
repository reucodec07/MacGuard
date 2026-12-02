import XCTest
@testable import MacGuard

final class SystemEventsLoginItemsTests: XCTestCase {

    func testParsesNamePathAndHidden() {
        let out = "Dropbox\t/Applications/Dropbox.app\tfalse\nAlfred 5\t/Applications/Alfred 5.app\ttrue\n"
        XCTAssertEqual(SystemEventsLoginItems.parse(out), [
            .init(name: "Dropbox", path: "/Applications/Dropbox.app", hidden: false),
            .init(name: "Alfred 5", path: "/Applications/Alfred 5.app", hidden: true),
        ])
    }

    func testAcceptsClassicMacLineEndingsAndBlankLines() {
        let out = "A\t/Applications/A.app\tfalse\rB\t/Applications/B.app\tfalse\r\r"
        XCTAssertEqual(SystemEventsLoginItems.parse(out).map(\.name), ["A", "B"])
        XCTAssertTrue(SystemEventsLoginItems.parse("").isEmpty)
        XCTAssertTrue(SystemEventsLoginItems.parse("\n\n  \n").isEmpty)
    }

    func testMissingPathAndMissingValueAreHandled() {
        let out = "Orphan\tmissing value\tfalse\nNoCols\nmissing value\t/x\tfalse\n"
        let entries = SystemEventsLoginItems.parse(out)
        XCTAssertEqual(entries.map(\.name), ["Orphan", "NoCols"])
        XCTAssertEqual(entries.map(\.path), ["", ""])
    }

    func testDuplicatePathsCollapse() {
        let out = "X\t/Applications/X.app\tfalse\nX\t/Applications/X.app\tfalse\n"
        XCTAssertEqual(SystemEventsLoginItems.parse(out).count, 1)
    }

    func testQuotingCannotBreakOutOfTheLiteral() {
        XCTAssertEqual(SystemEventsLoginItems.quote("plain"), "\"plain\"")
        XCTAssertEqual(SystemEventsLoginItems.quote("a\"b"), "\"a\\\"b\"")
        XCTAssertEqual(SystemEventsLoginItems.quote("a\\b"), "\"a\\\\b\"")
        XCTAssertEqual(SystemEventsLoginItems.quote("a\nb\rc"), "\"a b c\"")
        // The hostile case: a name that tries to close the string and append a command.
        let hostile = SystemEventsLoginItems.quote("x\" & (do shell script \"rm -rf ~\") & \"")
        XCTAssertFalse(hostile.dropFirst().dropLast().contains("\"") && !hostile.contains("\\\""),
                       "every inner quote must be escaped")
        var inside = false
        var escaped = false
        var unescapedQuotes = 0
        for ch in hostile {
            if escaped { escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if ch == "\"" { unescapedQuotes += 1; inside.toggle() }
        }
        XCTAssertEqual(unescapedQuotes, 2, "only the opening and closing quote may be unescaped: \(hostile)")
    }

    func testRemoveScriptTargetsThePathOrTheName() {
        XCTAssertEqual(SystemEventsLoginItems.removeScript(name: "Dropbox", path: "/Applications/Dropbox.app"),
                       "tell application \"System Events\" to delete (every login item whose path is \"/Applications/Dropbox.app\")")
        XCTAssertEqual(SystemEventsLoginItems.removeScript(name: "Odd \"One\"", path: ""),
                       "tell application \"System Events\" to delete (every login item whose name is \"Odd \\\"One\\\"\")")
    }

    func testListScriptEmitsTabSeparatedLines() {
        XCTAssertTrue(SystemEventsLoginItems.listScript.contains("every login item"))
        XCTAssertTrue(SystemEventsLoginItems.listScript.contains("\\t"), "the tab must reach AppleScript as an escape")
    }
}
