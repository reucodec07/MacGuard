import XCTest
@testable import MacGuard

final class ProcessParsingTests: XCTestCase {

    // MARK: cpu time

    func testCPUTimeFormats() {
        XCTAssertEqual(PSParser.parseCPUTime("0:00.05"), 0.05, accuracy: 0.0001)
        XCTAssertEqual(PSParser.parseCPUTime("12:34.56"), 754.56, accuracy: 0.0001)
        XCTAssertEqual(PSParser.parseCPUTime("123:45.67"), 7425.67, accuracy: 0.0001, "minutes may exceed 59 on macOS")
        XCTAssertEqual(PSParser.parseCPUTime("1:02:03"), 3723, accuracy: 0.0001)
        XCTAssertEqual(PSParser.parseCPUTime("1-02:03:04"), 86_400 + 7_384, accuracy: 0.0001)
        XCTAssertEqual(PSParser.parseCPUTime("42.5"), 42.5, accuracy: 0.0001)
        XCTAssertEqual(PSParser.parseCPUTime("garbage"), 0)
    }

    // MARK: ps lines

    func testParsesTypicalMacOSLines() {
        let out = """
            1   0:12.34   2048     0     0 /sbin/launchd
          501   1:02:03  204800     4   501 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome
          777   0:00.00      16     0   501 /usr/libexec/something with  double  spaces
        """
        let rows = PSParser.parse(out)
        XCTAssertEqual(rows.count, 3)

        XCTAssertEqual(rows[0].pid, 1)
        XCTAssertEqual(rows[0].uid, 0)
        XCTAssertEqual(rows[0].name, "launchd")

        XCTAssertEqual(rows[1].pid, 501)
        XCTAssertEqual(rows[1].cpuSeconds, 3723, accuracy: 0.001)
        XCTAssertEqual(rows[1].rssKB, 204_800)
        XCTAssertEqual(rows[1].workqueueThreads, 4)
        XCTAssertEqual(rows[1].uid, 501)
        XCTAssertEqual(rows[1].command, "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        XCTAssertEqual(rows[1].name, "Google Chrome", "executable names with spaces must survive")

        XCTAssertEqual(rows[2].command, "/usr/libexec/something with  double  spaces")
    }

    func testIgnoresMalformedLines() {
        let out = """
        PID TIME RSS WQ UID COMM
        abc 0:01 1 1 1 /bin/x
        12 0:01 1 1
        13 0:01 1 1 501
        14 0:01 1 1 501 /bin/ok
        """
        let rows = PSParser.parse(out)
        XCTAssertEqual(rows.map { $0.pid }, [14])
    }

    func testKernelTaskWithoutPath() {
        let rows = PSParser.parse("    0   5:55.55   1024     0     0 kernel_task\n")
        XCTAssertEqual(rows.first?.name, "kernel_task")
    }

    func testUsesNumericUIDNotTruncatedUserName() {
        // `ps -o user` truncates long account names; the numeric uid does not.
        XCTAssertTrue(PSParser.arguments.contains("-axo"))
        XCTAssertTrue(PSParser.arguments.contains(where: { $0.contains("uid=") }))
        XCTAssertFalse(PSParser.arguments.contains(where: { $0.contains("user=") }))
    }

    // MARK: fallback column set

    func testParsesFallbackFormatWithoutWorkqueueColumn() {
        let out = """
            1   0:12.34   2048     0 /sbin/launchd
          501   1:02:03  204800   501 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome
        """
        let rows = PSParser.parse(out, hasWorkqueue: false)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[1].pid, 501)
        XCTAssertEqual(rows[1].uid, 501)
        XCTAssertEqual(rows[1].workqueueThreads, 0)
        XCTAssertEqual(rows[1].name, "Google Chrome")
    }

    func testFallbackColumnsAreTheFullSetMinusWQ() {
        XCTAssertTrue(PSParser.arguments.last!.contains("wq="))
        XCTAssertFalse(PSParser.fallbackArguments.last!.contains("wq="))
        XCTAssertEqual(PSParser.fallbackArguments.last, "pid=,time=,rss=,uid=,comm=")
    }

    /// Against the *real* `ps` of whatever machine runs the tests. On macOS the first column set
    /// works; on systems whose `ps` rejects `wq` (like the Linux CI image) this proves the fallback
    /// still produces a usable snapshot instead of an empty monitor.
    func testLiveSnapshotContainsThisTestProcess() throws {
        guard FileManager.default.isExecutableFile(atPath: "/bin/ps") else { throw XCTSkip("no /bin/ps") }
        let snap = try XCTUnwrap(PSParser.snapshotSync(), "ps produced nothing usable")
        XCTAssertFalse(snap.rows.isEmpty)
        let me = snap.rows.first { $0.pid == getpid() }
        XCTAssertNotNil(me, "the current process must appear in its own snapshot")
        XCTAssertEqual(me?.uid, UInt32(getuid()))
        XCTAssertGreaterThan(me?.rssKB ?? 0, 0)
    }

    func testPreferFallbackSkipsTheFullColumnSet() throws {
        guard FileManager.default.isExecutableFile(atPath: "/bin/ps") else { throw XCTSkip("no /bin/ps") }
        let snap = try XCTUnwrap(PSParser.snapshotSync(preferFallback: true))
        XCTAssertTrue(snap.usedFallback)
    }

    // MARK: system math

    func testCPUUsagePercent() {
        let a = CPUTicks(user: 100, system: 100, idle: 800, nice: 0)
        let b = CPUTicks(user: 200, system: 150, idle: 850, nice: 0)   // +150 busy, +50 idle
        XCTAssertEqual(SystemMath.cpuUsagePercent(previous: a, current: b), 75, accuracy: 0.001)
    }

    func testCPUUsageHandlesNoElapsedTimeAndCounterReset() {
        let a = CPUTicks(user: 100, system: 100, idle: 800, nice: 0)
        XCTAssertEqual(SystemMath.cpuUsagePercent(previous: a, current: a), 0)
        let reset = CPUTicks(user: 1, system: 1, idle: 1, nice: 0)
        XCTAssertEqual(SystemMath.cpuUsagePercent(previous: a, current: reset), 0)
    }

    func testCPUCounterWrapIsASmallStepNotAReset() {
        // Kernel tick counters are 32-bit and summed over all cores: they wrap, and that must not read as 0 %.
        let top: UInt64 = 4_294_967_000
        let a = CPUTicks(user: 1_000, system: 1_000, idle: top, nice: 0)
        let b = CPUTicks(user: 1_300, system: 1_100, idle: 100, nice: 0)      // idle wrapped: +396, user +300, system +100
        XCTAssertEqual(SystemMath.cpuUsagePercent(previous: a, current: b), 100.0 * 400.0 / 796.0, accuracy: 0.001)
        XCTAssertEqual(SystemMath.tickDelta(5, 4_294_967_290), 11)
        XCTAssertEqual(SystemMath.tickDelta(10, 4), 6)
        XCTAssertNil(SystemMath.tickDelta(1, 100), "a drop that is not near the wrap point is a reset")
        XCTAssertEqual(SystemMath.tickDelta(7, 7), 0)
    }

    func testUsedMemoryMatchesActivityMonitorFormula() {
        let used = SystemMath.usedMemoryBytes(internalPages: 1000, purgeablePages: 200,
                                              wiredPages: 300, compressedPages: 100, pageSize: 4096)
        XCTAssertEqual(used, (800 + 300 + 100) * 4096)
        // purgeable > internal must not underflow
        let safe = SystemMath.usedMemoryBytes(internalPages: 10, purgeablePages: 50,
                                              wiredPages: 1, compressedPages: 1, pageSize: 1)
        XCTAssertEqual(safe, 2)
    }

    func testSnapshotFractionIsClamped() {
        var s = SystemSnapshot()
        s.memoryTotalBytes = 100
        s.memoryUsedBytes = 250
        XCTAssertEqual(s.memoryFraction, 1)
        XCTAssertEqual(SystemSnapshot().memoryFraction, 0)
    }

    // MARK: auto kill

    private func tracker() -> AutoKillTracker {
        AutoKillTracker(requiredHits: 3, protectedNames: ["WindowServer", "Finder"])
    }
    private func hog(_ pid: Int32 = 500, name: String = "hog", uid: UInt32 = 501, cpu: Double = 95) -> AutoKillCandidate {
        AutoKillCandidate(pid: pid, name: name, uid: uid, cpu: cpu)
    }

    func testNothingHappensBeforeRequiredHits() {
        var t = tracker()
        XCTAssertTrue(t.evaluate([hog()], threshold: 80, currentUID: 501, ownPID: 1).isEmpty)
        XCTAssertTrue(t.evaluate([hog()], threshold: 80, currentUID: 501, ownPID: 1).isEmpty)
    }

    func testFirstActionIsSIGTERMThenEscalatesToKill() {
        var t = tracker()
        var actions: [AutoKillAction] = []
        for _ in 0..<3 { actions = t.evaluate([hog()], threshold: 80, currentUID: 501, ownPID: 1) }
        XCTAssertEqual(actions.map { $0.signal }, [.terminate], "must be polite first — the UI promises SIGTERM")

        for _ in 0..<2 { XCTAssertTrue(t.evaluate([hog()], threshold: 80, currentUID: 501, ownPID: 1).isEmpty) }
        actions = t.evaluate([hog()], threshold: 80, currentUID: 501, ownPID: 1)
        XCTAssertEqual(actions.map { $0.signal }, [.kill])
    }

    func testDroppingBelowThresholdResetsEscalation() {
        var t = tracker()
        for _ in 0..<3 { _ = t.evaluate([hog()], threshold: 80, currentUID: 501, ownPID: 1) }
        _ = t.evaluate([hog(cpu: 5)], threshold: 80, currentUID: 501, ownPID: 1)   // calmed down
        var actions: [AutoKillAction] = []
        for _ in 0..<3 { actions = t.evaluate([hog()], threshold: 80, currentUID: 501, ownPID: 1) }
        XCTAssertEqual(actions.map { $0.signal }, [.terminate], "a new episode starts with SIGTERM again")
    }

    func testNeverTouchesProtectedForeignOrLowPIDProcesses() {
        var t = tracker()
        let victims = [hog(600, name: "WindowServer"), hog(601, uid: 0), hog(50), hog(42, name: "me")]
        var all: [AutoKillAction] = []
        for _ in 0..<3 { all += t.evaluate(victims, threshold: 80, currentUID: 501, ownPID: 42) }
        XCTAssertTrue(all.isEmpty)
    }

    func testKillGuard() {
        XCTAssertFalse(KillGuard.canSignal(pid: 0, ownPID: 10))   // would signal our process group
        XCTAssertFalse(KillGuard.canSignal(pid: -1, ownPID: 10))  // would signal EVERYTHING
        XCTAssertFalse(KillGuard.canSignal(pid: 1, ownPID: 10))
        XCTAssertFalse(KillGuard.canSignal(pid: 10, ownPID: 10))
        XCTAssertTrue(KillGuard.canSignal(pid: 500, ownPID: 10))
    }
}
