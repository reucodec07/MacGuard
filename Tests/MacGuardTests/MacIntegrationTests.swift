import XCTest
import Darwin
@testable import MacGuard

// End-to-end checks of the macOS-only code paths. They touch only temporary files (plus one uniquely
// named, self-cleaning folder in ~/Library/Caches) and read-only system state.

@MainActor
final class ProcessMonitorIntegrationTests: XCTestCase {

    func testPollingSeesThisProcessWithRealMetrics() async throws {
        let monitor = ProcessMonitor()          // private instance — leaves the shared monitor alone
        monitor.refresh()
        try await waitUntil(timeout: 10) { !monitor.allProcesses.isEmpty }

        let me = try XCTUnwrap(monitor.allProcesses.first { $0.pid == getpid() },
                               "the test process must appear in its own process list")
        XCTAssertEqual(me.uid, getuid())
        XCTAssertTrue(me.isOwnedByCurrentUser)
        XCTAssertFalse(me.user.isEmpty)
        XCTAssertGreaterThan(me.memoryMB, 1)
        XCTAssertGreaterThanOrEqual(me.threads, 1, "libproc thread count for our own process")
        XCTAssertFalse(me.path.isEmpty)
    }

    func testSystemStatisticsAreReal() async throws {
        let monitor = ProcessMonitor()
        monitor.refresh()
        try await waitUntil(timeout: 10) { monitor.system.memoryTotalBytes > 0 }
        XCTAssertGreaterThan(monitor.system.memoryUsedBytes, 0)
        XCTAssertLessThanOrEqual(monitor.system.memoryUsedBytes, monitor.system.memoryTotalBytes)

        // CPU % needs two samples.
        try await Task.sleep(nanoseconds: 1_200_000_000)
        monitor.refresh()
        try await waitUntil(timeout: 10) { monitor.systemCPUHistory.count >= 2 }
        XCTAssertTrue((0...100).contains(monitor.system.cpuPercent), "got \(monitor.system.cpuPercent)")
    }

    func testRefusesToSignalDangerousTargets() {
        let monitor = ProcessMonitor()
        let init1 = AppProcess(pid: 1, name: "launchd", path: "/sbin/launchd", cpuPercent: 0, rawCPU: 0,
                               memoryMB: 1, threads: 1, uid: 0, user: "root")
        XCTAssertFalse(monitor.quitProcess(init1))
        XCTAssertFalse(monitor.forceKillProcess(init1))
        let me = AppProcess(pid: getpid(), name: "self", path: "", cpuPercent: 0, rawCPU: 0,
                            memoryMB: 1, threads: 1, uid: getuid(), user: "me")
        XCTAssertFalse(monitor.forceKillProcess(me), "must never signal itself")
        XCTAssertEqual(monitor.actionNotice?.kind, .error, "a refused signal must be reported as an error")
    }

    func testForegroundOwnersAreIndependent() {
        let monitor = ProcessMonitor()
        monitor.beginForeground("a")
        monitor.beginForeground("b")
        monitor.endForeground("a")           // "b" still wants fast polling — must not crash or reset it
        monitor.endForeground("b")
        monitor.endForeground("never-registered")
    }

    private func waitUntil(timeout: TimeInterval, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for condition"); return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}

final class StartupScorerTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("macguard-scorer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func item(type: LoginItemType, plist: [String: Any]) throws -> LoginItem {
        let url = dir.appendingPathComponent("\(UUID().uuidString).plist")
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: url)
        return LoginItem(identifier: "com.example.\(type.rawValue)", plistURL: url, type: type,
                         developerName: "", developerID: "", rawDisposition: 0x3)
    }

    func testHeuristicAddsUpPlistSignals() throws {
        let scorer = StartupScorer()
        let agent = try item(type: .launchAgent, plist: ["KeepAlive": true, "RunAtLoad": true])
        let s = scorer.heuristicScore(agent)
        XCTAssertEqual(s.numeric, 20 + 25 + 10)      // agent + KeepAlive + RunAtLoad
        XCTAssertEqual(s.level, .high)
        XCTAssertEqual(s.source, .heuristic)
        XCTAssertFalse(s.isRunning)

        let daemon = try item(type: .launchDaemon, plist: ["StartInterval": 30, "Sockets": ["x": 1]])
        XCTAssertEqual(scorer.heuristicScore(daemon).numeric, 35 + 15 + 12)
    }

    func testLiveMetricsAreBlendedAndCapped() throws {
        let scorer = StartupScorer()
        let agent = try item(type: .launchAgent, plist: ["KeepAlive": true, "RunAtLoad": true])   // heuristic 55
        let proc = AppProcess(pid: 99, name: "x", path: "/x", cpuPercent: 50, rawCPU: 50, memoryMB: 100,
                              threads: 1, uid: 501, user: "me")
        let live = scorer.score(agent, live: proc)
        XCTAssertEqual(live.source, .live)
        XCTAssertTrue(live.isRunning)
        XCTAssertEqual(live.numeric, Int(55.0 * 0.6 + 20 + 4))   // 60 % structural + cpu(20) + ram(4)

        let hog = AppProcess(pid: 98, name: "y", path: "/y", cpuPercent: 900, rawCPU: 900, memoryMB: 99_999,
                             threads: 1, uid: 501, user: "me")
        XCTAssertLessThanOrEqual(scorer.score(agent, live: hog).numeric, 100)
    }

    func testRunningIdleItemNeverScoresBelowItsStaticScore() throws {
        let scorer = StartupScorer()
        let daemon = try item(type: .launchDaemon, plist: ["KeepAlive": true, "RunAtLoad": true, "Sockets": ["x": 1]])
        let idle = AppProcess(pid: 97, name: "z", path: "/z", cpuPercent: 0, rawCPU: 0, memoryMB: 5,
                              threads: 1, uid: 0, user: "root")
        XCTAssertGreaterThanOrEqual(scorer.score(daemon, live: idle).numeric, scorer.heuristicScore(daemon).numeric,
                                    "starting the process must not make the item look cheaper")
    }

    func testIdentityIsStableAcrossScoringPasses() throws {
        let a = try item(type: .launchAgent, plist: [:])
        XCTAssertEqual(ScoredLoginItem(item: a, score: StartupScorer().heuristicScore(a)).id, a.identifier)
        XCTAssertEqual(ScoredLoginItem(item: a, score: StartupScorer().heuristicScore(a)).id,
                       ScoredLoginItem(item: a, score: StartupScorer().heuristicScore(a)).id,
                       "ids used to be a fresh UUID per pass, rebuilding the whole list every tick")
    }
}

final class UninstallerIntegrationTests: XCTestCase {

    func testScannerFindsBundleIdLeftoversAndIgnoresLookalikes() async throws {
        let fm = FileManager.default
        let id = "com.macguard.tests.\(UUID().uuidString.prefix(8).lowercased())"
        let caches = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
        let leftover = caches.appendingPathComponent(id)
        let lookalike = caches.appendingPathComponent("\(id)x-unrelated")
        for url in [leftover, lookalike] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 4096).write(to: url.appendingPathComponent("blob"))
        }
        defer { try? fm.removeItem(at: leftover); try? fm.removeItem(at: lookalike) }

        let appURL = fm.temporaryDirectory.appendingPathComponent("MacGuardTestApp-\(UUID().uuidString).app")
        let app = AppBundle(name: "MacGuardTestApp", path: appURL, realPath: appURL, bundleID: id, appSize: 0,
                            isTranslocated: false, isOnReadOnlyVolume: false)

        let result = await LeftoverScanner.scan(app: app, installedBundleIDs: [])
        let paths = result.files.map { $0.url.path }
        XCTAssertTrue(paths.contains(leftover.path), "bundle-id leftover must be found: \(paths)")
        if let found = result.files.first(where: { $0.url.path == leftover.path }) {
            XCTAssertEqual(found.hardLinkCount, 1, "a directory's st_nlink is not a hard-link count")
            XCTAssertEqual(found.spaceSaved, found.size, "its size must count towards the space freed")
            XCTAssertTrue(found.isDirectory)
        }
        XCTAssertFalse(paths.contains(lookalike.path), "an id merely sharing a prefix must not be claimed")

        let found = try XCTUnwrap(result.files.first { $0.url.path == leftover.path })
        XCTAssertEqual(found.strength, .bundleID)
        XCTAssertTrue(found.canDeleteWithoutAdmin)
        XCTAssertFalse(found.requiresAdmin)
        XCTAssertFalse(found.isSIPProtected)
        XCTAssertGreaterThan(found.size, 0)
    }

    func testListedAppsIncludeSystemTools() async throws {
        let apps = await AppUninstaller.listInstalledAppsForTesting()
        XCTAssertFalse(apps.isEmpty, "/Applications should contain at least one app on any Mac")
        XCTAssertTrue(apps.allSatisfy { !$0.bundleID.isEmpty })
    }

    func testUninstallScriptActuallyDeletes() async throws {
        let fm = FileManager.default
        let victim = fm.temporaryDirectory.appendingPathComponent("macguard-victim-\(UUID().uuidString)")
        try fm.createDirectory(at: victim.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "x".write(to: victim.appendingPathComponent("sub/f"), atomically: true, encoding: .utf8)
        // immutable flag: a plain removeItem fails, the chflags step in the script must clear it
        _ = await ProcessRunner.shared.run("/usr/bin/chflags", ["uchg", victim.appendingPathComponent("sub/f").path])

        let script = UninstallScript.adminScript(paths: [victim.path], daemonLabels: [], pkgIDs: [])
        let path = try XCTUnwrap(ProcessRunner.makeSecureTempScript(lines: script))
        defer { try? fm.removeItem(atPath: path); _ = try? fm.removeItem(at: victim) }
        let res = await ProcessRunner.shared.run("/bin/bash", [path])
        XCTAssertEqual(res.exitCode, 0)
        XCTAssertTrue(UninstallScript.parseFailures(res.stdout).isEmpty, res.stdout)
        XCTAssertFalse(fm.fileExists(atPath: victim.path))
    }
}

final class CleanupEngineIntegrationTests: XCTestCase {
    func testRuleEngineStagesTempFilesButNeverUnlocksPermanentDeleteForFreshOnes() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("macguard-clean-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let tmp = dir.appendingPathComponent("session.tmp")
        let tmpl = dir.appendingPathComponent("Templates")
        try Data(repeating: 1, count: 2048).write(to: tmp)
        try fm.createDirectory(at: tmpl, withIntermediateDirectories: true)

        func disk(_ url: URL, size: Int64, dir: Bool) -> DiskItem {
            DiskItem(url: url, name: url.lastPathComponent, size: size, isDir: dir, isSymlink: false,
                     itemCount: 0, isPackage: false)
        }
        let items = await CleanupEngine.scanForSuggestions(
            allItems: [disk(tmp, size: 2048, dir: false), disk(tmpl, size: 600_000_000, dir: true)],
            runningBundleIDs: [], includeKnownJunkLocations: false)

        let t = try XCTUnwrap(items.first { $0.url.path == tmp.path })
        XCTAssertEqual(t.category, .temp)
        XCTAssertEqual(t.safety, .safe)
        XCTAssertFalse(t.canPermanentlyDelete, "a just-created file must not be permanently deletable")

        let big = items.first { $0.url.path == tmpl.path }
        XCTAssertNotEqual(big?.category, .temp, "'Templates' must not be mistaken for a temp folder")
        XCTAssertNotEqual(big?.safety, .safe)
    }
}
