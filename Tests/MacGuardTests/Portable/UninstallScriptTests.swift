import XCTest
@testable import MacGuard

final class UninstallSafetyTests: XCTestCase {
    private let home = "/Users/alex"

    func testRejectsRootsAndSharedDirectories() {
        for bad in ["/", "/Applications", "/Library", "/Library/Caches", "/Library/LaunchDaemons",
                    "/Users", "/Users/alex", "/Users/alex/", "/Users/alex/Library", "/Users/alex/Library/Caches",
                    "/Users/alex/Documents", "/usr/local", "/private/var/folders", "/System", "/System/Library/x",
                    "/usr/bin/ls", "/Library/Caches/", "relative/path", "", "/a/../b", "/a/./b", "/tmp/x\ny"] {
            XCTAssertFalse(UninstallSafety.isSafeDeletionTarget(bad, home: home), "\(bad.debugDescription) must be refused")
        }
    }

    func testAcceptsAppSpecificTargets() {
        for good in ["/Applications/Foo.app", "/Library/Caches/com.foo.bar", "/Library/LaunchDaemons/com.foo.plist",
                    "/Users/alex/Library/Caches/com.foo.bar", "/Users/alex/Library/Application Support/Foo",
                    "/Users/alex/Applications/Foo.app", "/private/var/folders/zz/abc/T/com.foo.bar"] {
            XCTAssertTrue(UninstallSafety.isSafeDeletionTarget(good, home: home), "\(good) should be allowed")
        }
    }

    func testPrefixOfAnotherUsersHomeIsNotHome() {
        XCTAssertTrue(UninstallSafety.isSafeDeletionTarget("/Users/alexandra/Library/Caches/com.foo", home: home))
    }
}

final class UninstallScriptTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("macguard-uninstall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func runScript(_ lines: [String]) throws -> (status: Int32, output: String) {
        let path = try XCTUnwrap(ProcessRunner.makeSecureTempScript(lines: lines))
        defer { try? FileManager.default.removeItem(atPath: path) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func testDeletesTrickyPathsAndReportsNothingFailed() throws {
        let fm = FileManager.default
        let dir = root.appendingPathComponent("it's a \"weird\" dir & more $HOME `x`")
        try fm.createDirectory(at: dir.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try "x".write(to: dir.appendingPathComponent("nested/file.txt"), atomically: true, encoding: .utf8)
        let single = root.appendingPathComponent("single file.plist")
        try "y".write(to: single, atomically: true, encoding: .utf8)
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: dir)
        let keeper = root.appendingPathComponent("keep-me.txt")
        try "z".write(to: keeper, atomically: true, encoding: .utf8)

        let script = UninstallScript.adminScript(paths: [dir.path, single.path, link.path], daemonLabels: [], pkgIDs: [])
        let result = try runScript(script)

        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(UninstallScript.parseFailures(result.output).isEmpty, result.output)
        XCTAssertFalse(fm.fileExists(atPath: dir.path))
        XCTAssertFalse(fm.fileExists(atPath: single.path))
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: link.path), "symlink removed")
        XCTAssertTrue(fm.fileExists(atPath: keeper.path), "unrelated files must survive")
    }

    func testReportsFailuresPrecisely() throws {
        // A directory we cannot delete: its parent is read-only (works when not running as root).
        guard getuid() != 0 else { throw XCTSkip("root can delete anything") }
        let fm = FileManager.default
        let locked = root.appendingPathComponent("locked")
        try fm.createDirectory(at: locked.appendingPathComponent("child"), withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        let ok = root.appendingPathComponent("deletable.txt")
        try "x".write(to: ok, atomically: true, encoding: .utf8)

        let script = UninstallScript.adminScript(paths: [locked.appendingPathComponent("child").path, ok.path],
                                                 daemonLabels: [], pkgIDs: [])
        let result = try runScript(script)
        let failures = UninstallScript.parseFailures(result.output)
        XCTAssertEqual(failures, [locked.appendingPathComponent("child").path])
        XCTAssertFalse(fm.fileExists(atPath: ok.path))
    }

    func testScriptShapeStopsDaemonsFirstAndForgetsPackages() {
        let s = UninstallScript.adminScript(paths: ["/Library/LaunchDaemons/com.foo.plist"],
                                            daemonLabels: ["com.foo"], pkgIDs: ["com.foo.pkg"])
        let bootout = s.firstIndex { $0.hasPrefix("launchctl bootout system/") }!
        let remove = s.firstIndex { $0.contains("rm -rf") }!
        XCTAssertLessThan(bootout, remove)
        XCTAssertTrue(s.contains(where: { $0.hasPrefix("pkgutil --forget 'com.foo.pkg'") }))
        // The old script ran `lsregister -kill -r` (rebuilds the whole Launch Services database).
        XCTAssertFalse(s.joined().contains("lsregister"))
        XCTAssertFalse(s.joined().contains("-kill"))
    }

    func testScriptIsValidBashForHostileInput() throws {
        let hostile = ["/tmp/a'b", "/tmp/a\"b", "/tmp/a b", "/tmp/$(touch /tmp/pwned)", "/tmp/`id`", "/tmp/;rm -rf x"]
        let script = UninstallScript.adminScript(paths: hostile, daemonLabels: ["x'y"], pkgIDs: ["p'q"])
        let path = try XCTUnwrap(ProcessRunner.makeSecureTempScript(lines: script))
        defer { try? FileManager.default.removeItem(atPath: path) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash"); p.arguments = ["-n", path]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/tmp/pwned"), "no command substitution may execute")
    }

    func testParseFailuresAcceptsCarriageReturnLineEndings() {
        // osascript prints `do shell script` results with \r line endings.
        XCTAssertEqual(UninstallScript.parseFailures("FAILED:/a\rFAILED:/b c\r\nFAILED:/d\n"), ["/a", "/b c", "/d"])
    }

    func testParseFailuresIgnoresNoise() {
        XCTAssertEqual(UninstallScript.parseFailures("hello\nFAILED:/a/b\nFAILED:\nFAILED:/c d\n"), ["/a/b", "/c d"])
    }
}
