import XCTest
@testable import MacGuard

final class LaunchctlScriptsTests: XCTestCase {
    private let daemon = LaunchctlScripts.Daemon(label: "com.example.d'aemon", plistPath: "/Library/LaunchDaemons/it's.plist")

    func testQuotingSurvivesApostrophes() {
        XCTAssertEqual(LaunchctlScripts.q("a'b"), "'a'\\''b'")
        XCTAssertEqual(LaunchctlScripts.q("plain"), "'plain'")
    }

    func testEveryScriptPropagatesFailure() {
        for script in [LaunchctlScripts.disable([daemon]), LaunchctlScripts.enable([daemon]), LaunchctlScripts.remove([daemon])] {
            XCTAssertEqual(script.first, "#!/bin/bash")
            XCTAssertEqual(script.last, "exit $FAIL")
            XCTAssertTrue(script.contains("FAIL=0"))
            XCTAssertTrue(script.contains(where: { $0.contains("|| FAIL=1") }))
        }
    }

    func testDisableDoesBootoutThenPersistentDisable() {
        let s = LaunchctlScripts.disable([daemon])
        let bootout = s.firstIndex { $0.hasPrefix("launchctl bootout system/") }
        let disable = s.firstIndex { $0.hasPrefix("launchctl disable system/") }
        XCTAssertNotNil(bootout); XCTAssertNotNil(disable)
        XCTAssertLessThan(bootout!, disable!)
        XCTAssertTrue(s[disable!].contains("'com.example.d'\\''aemon'"))
    }

    func testRemoveVerifiesFileIsGone() {
        let s = LaunchctlScripts.remove([daemon])
        XCTAssertTrue(s.contains(where: { $0.hasPrefix("rm -f ") }))
        XCTAssertTrue(s.contains(where: { $0.hasPrefix("[ ! -e ") && $0.hasSuffix("|| FAIL=1") }))
    }

    func testBatchHandlesSeveralDaemonsInOneScript() {
        let many = [daemon, LaunchctlScripts.Daemon(label: "com.b", plistPath: nil)]
        let s = LaunchctlScripts.disable(many)
        XCTAssertEqual(s.filter { $0.hasPrefix("launchctl disable") }.count, 2)
        XCTAssertEqual(s.filter { $0 == "exit $FAIL" }.count, 1, "one admin prompt for the whole batch")
    }

    /// The generated scripts must be valid bash and really exit non-zero when a command fails.
    func testScriptsAreValidBashAndExitStatusWorks() throws {
        for script in [LaunchctlScripts.disable([daemon]), LaunchctlScripts.enable([daemon]), LaunchctlScripts.remove([daemon])] {
            let path = try XCTUnwrap(ProcessRunner.makeSecureTempScript(lines: script))
            defer { try? FileManager.default.removeItem(atPath: path) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-n", path]          // syntax check only
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "bash -n failed for: \(script)")
        }
        // Behavioural check of the FAIL pattern with a stand-in for launchctl.
        let probe = try XCTUnwrap(ProcessRunner.makeSecureTempScript(lines: ["FAIL=0", "false || FAIL=1", "exit $FAIL"]))
        defer { try? FileManager.default.removeItem(atPath: probe) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash"); p.arguments = [probe]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 1)
    }
}
