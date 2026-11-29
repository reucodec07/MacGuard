import XCTest
@testable import MacGuard

final class ProcessRunnerTests: XCTestCase {
    func testBasicExecution() async {
        let runner = ProcessRunner.shared
        let res = await runner.run("/bin/echo", ["hello"])
        XCTAssertEqual(res.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hello")
        XCTAssertEqual(res.exitCode, 0)
    }

    func testTimeout() async {
        let runner = ProcessRunner.shared
        // Use a command that sleeps longer than the timeout
        let res = await runner.run("/bin/sleep", ["2"], options: .init(timeout: 0.5))
        // It should be terminated (signal 15 or 9, exit code != 0)
        XCTAssertNotEqual(res.exitCode, 0)
    }

    func testCancellation() async {
        let task = Task {
            let res = await ProcessRunner.shared.run("/bin/sleep", ["5"])
            return res
        }

        // Wait a bit then cancel
        try? await Task.sleep(nanoseconds: 500_000_000)
        task.cancel()

        let res = await task.value
        XCTAssertNotEqual(res.exitCode, 0, "Process should have been terminated due to cancellation")
    }

    // Regression: stdout and stderr used to be read one after the other, so a child that filled the
    // 64 KB stderr pipe before finishing stdout deadlocked forever.
    func testLargeStderrDoesNotDeadlock() async {
        let script = "head -c 300000 /dev/zero | tr '\\0' 'x' 1>&2; echo done"
        let res = await ProcessRunner.shared.run("/bin/sh", ["-c", script], options: .init(timeout: 20))
        XCTAssertEqual(res.exitCode, 0)
        XCTAssertEqual(res.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "done")
        XCTAssertEqual(res.stderr.count, 300_000)
    }

    func testLargeInterleavedOutput() async {
        let script = "i=0; while [ $i -lt 2000 ]; do echo out-$i; echo err-$i 1>&2; i=$((i+1)); done"
        let res = await ProcessRunner.shared.run("/bin/sh", ["-c", script], options: .init(timeout: 30))
        XCTAssertEqual(res.exitCode, 0)
        XCTAssertEqual(res.stdout.split(separator: "\n").count, 2000)
        XCTAssertEqual(res.stderr.split(separator: "\n").count, 2000)
    }

    // A grandchild that keeps the pipes open after the child is terminated must not hang the caller.
    func testTimeoutWithLingeringGrandchildReturns() async {
        let start = Date()
        let res = await ProcessRunner.shared.run("/bin/sh", ["-c", "sleep 8 & wait"], options: .init(timeout: 0.5))
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNotEqual(res.exitCode, 0)
        XCTAssertLessThan(elapsed, 6.0, "run() must give up on a lingering grandchild instead of hanging")
    }

    func testMissingExecutableReportsFailure() async {
        let res = await ProcessRunner.shared.run("/nonexistent/definitely-not-here", [])
        XCTAssertEqual(res.exitCode, -1)
        XCTAssertFalse(res.stderr.isEmpty)
    }

    func testStdinIsNotInherited() async {
        // cat with stdin at EOF returns immediately; with an inherited tty it would hang.
        let res = await ProcessRunner.shared.run("/bin/cat", [], options: .init(timeout: 5))
        XCTAssertEqual(res.exitCode, 0)
        XCTAssertEqual(res.stdout, "")
    }

    func testStreamingDeliversOutput() async {
        let box = StreamBox()
        let code = await ProcessRunner.shared.runStreaming("/bin/sh", ["-c", "echo one; echo two"]) { chunk in
            box.append(chunk)
        }
        XCTAssertEqual(code, 0)
        XCTAssertTrue(box.text.contains("one"))
        XCTAssertTrue(box.text.contains("two"))
    }

    // Regression: mkstemp() on "macguard.XXXXXX.sh" always failed (template must end in XXXXXX),
    // so every administrator action was dead on arrival.
    func testSecureTempScriptIsCreatedPrivateAndExecutable() throws {
        let path = try XCTUnwrap(ProcessRunner.makeSecureTempScript(lines: ["#!/bin/bash", "echo hi"]))
        defer { try? FileManager.default.removeItem(atPath: path) }

        XCTAssertTrue(path.hasSuffix(".sh"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        let content = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(content, "#!/bin/bash\necho hi\n")
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o700, "script must be private to the user")
    }

    func testSecureTempScriptsAreUnique() throws {
        let a = try XCTUnwrap(ProcessRunner.makeSecureTempScript(lines: ["a"]))
        let b = try XCTUnwrap(ProcessRunner.makeSecureTempScript(lines: ["b"]))
        defer { try? FileManager.default.removeItem(atPath: a); try? FileManager.default.removeItem(atPath: b) }
        XCTAssertNotEqual(a, b)
    }

    func testAdminAppleScriptPreservesExitStatusAndEscapesQuotes() {
        let src = ProcessRunner.adminAppleScript(forScriptAt: "/tmp/it's \"odd\".sh")
        XCTAssertTrue(src.hasPrefix("do shell script \""))
        XCTAssertTrue(src.hasSuffix("with administrator privileges"))
        XCTAssertTrue(src.contains("rc=$?"), "script failures must not be masked by the trailing rm")
        XCTAssertTrue(src.contains("exit $rc"))
        // No unescaped double quote may appear inside the AppleScript string literal.
        let body = src.dropFirst("do shell script \"".count)
        let literal = body.dropLast("\" with administrator privileges".count)
        var previous: Character = " "
        for ch in literal {
            if ch == "\"" { XCTAssertEqual(previous, "\\", "unescaped quote inside AppleScript literal") }
            previous = ch
        }
    }

    // The privileged script is passed inline (no user-writable file for another process to tamper with).
    func testInlineAdminCommandRunsTheScriptExactlyAndKeepsExitStatus() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("macguard inline's \"test\" \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let cmd = ProcessRunner.adminInlineCommand(forScript: [
            "#!/bin/bash",
            "touch \(LaunchctlScripts.q(marker.path))",
            "echo 'it'\\''s fine'",
            "exit 7",
        ])
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", cmd]                 // what `do shell script` does with the string
        let pipe = Pipe(); p.standardOutput = pipe
        try p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 7)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(out.trimmingCharacters(in: .whitespacesAndNewlines), "it's fine")
    }

    func testInlineAdminAppleScriptHasNoRawLineBreaksAndEscapesEverything() {
        let cmd = ProcessRunner.adminInlineCommand(forScript: ["echo \"hi\"", "echo 'x'", "tab\there"])
        let source = ProcessRunner.adminAppleScript(forInlineCommand: cmd)
        XCTAssertFalse(source.contains("\n"), "raw newlines must be escaped inside the AppleScript literal")
        XCTAssertFalse(source.contains("\t"))
        XCTAssertTrue(source.hasPrefix("do shell script \""))
        XCTAssertTrue(source.hasSuffix("\" with administrator privileges"))
        XCTAssertFalse(source.contains("/tmp") || source.contains("macguard."), "no temp file involved")
    }

    func testLargeScriptsFallBackToTheFileRoute() {
        let big = (0..<8000).map { "rm -rf '/tmp/some/long/path/number-\($0)-xxxxxxxxxxxxxxxxxxxxxxxxxxxx'" }
        XCTAssertGreaterThan(ProcessRunner.adminInlineCommand(forScript: big).utf8.count,
                             ProcessRunner.maxInlineAdminCommandBytes)
        XCTAssertLessThan(ProcessRunner.adminInlineCommand(forScript: ["echo hi"]).utf8.count,
                          ProcessRunner.maxInlineAdminCommandBytes)
    }

    func testAppleScriptLiteralEscapesBackslashAndQuote() {
        XCTAssertEqual(ProcessRunner.appleScriptLiteral("a\\b\"c"), "a\\\\b\\\"c")
    }
}

final class StreamBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = ""
    func append(_ s: String) { lock.lock(); buffer += s; lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return buffer }
}

final class ConcurrentLimiterTests: XCTestCase {
    func testPeakConcurrency() async {
        let limiter = ConcurrentLimiter(limit: 2)
        let tracker = PeakTracker()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    await limiter.execute {
                        tracker.enter()
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        tracker.leave()
                    }
                }
            }
        }

        XCTAssertLessThanOrEqual(tracker.peak, 2)
        XCTAssertGreaterThanOrEqual(tracker.peak, 1)
    }
}

final class PeakTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private(set) var peak = 0
    func enter() { lock.lock(); active += 1; peak = max(peak, active); lock.unlock() }
    func leave() { lock.lock(); active -= 1; lock.unlock() }
}
