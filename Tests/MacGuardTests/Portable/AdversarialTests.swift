import XCTest
@testable import MacGuard

/// Deterministic xorshift so failures are reproducible.
struct SeededRNG {
    var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return state
    }
    mutating func int(_ upper: Int) -> Int { Int(next() % UInt64(max(1, upper))) }
    mutating func pick<T>(_ items: [T]) -> T { items[int(items.count)] }
}

// MARK: - Deletion safety gate

final class DeletionGateAdversarialTests: XCTestCase {
    private let home = "/Users/alex"

    /// Every path that *resolves to* a protected location — however it is spelled — must be refused.
    func testNormalisationTricksCannotSmuggleProtectedPathsPast() {
        let protectedTargets = [
            "/Library", "/Library/Caches", "/Library/LaunchDaemons", "/Applications", "/Users",
            "/Users/alex", "/Users/alex/Library", "/Users/alex/Library/Caches",
            "/Users/alex/Documents", "/usr/local", "/private/var/folders",
        ]
        for target in protectedTargets {
            let comps = target.split(separator: "/").map(String.init)
            var spellings: [String] = []
            spellings.append("/" + comps.joined(separator: "//"))              // doubled slashes
            spellings.append("/" + comps.joined(separator: "/") + "/")          // trailing slash
            spellings.append("/" + comps.joined(separator: "/") + "///")        // several trailing slashes
            spellings.append("//" + comps.joined(separator: "/"))              // leading double slash
            spellings.append("///" + comps.joined(separator: "/"))
            spellings.append("/" + comps.joined(separator: "//") + "//")
            for s in spellings {
                XCTAssertFalse(UninstallSafety.isSafeDeletionTarget(s, home: home),
                               "\(s.debugDescription) is just \(target) spelled oddly and must be refused")
            }
        }
    }

    func testHomeGivenWithTrailingSlashOrDoubledSlashesStillProtected() {
        for h in ["/Users/alex/", "/Users//alex", "/Users/alex//"] {
            XCTAssertFalse(UninstallSafety.isSafeDeletionTarget("/Users/alex", home: h))
            XCTAssertFalse(UninstallSafety.isSafeDeletionTarget("/Users/alex/Library", home: h))
            XCTAssertFalse(UninstallSafety.isSafeDeletionTarget("/Users/alex/Documents/", home: h))
            XCTAssertTrue(UninstallSafety.isSafeDeletionTarget("/Users/alex/Library/Caches/com.foo", home: h))
        }
    }

    /// The default macOS volume is case-insensitive: these are all the same protected folders.
    func testCaseInsensitiveSpellingsAreRefused() {
        for p in ["/library/caches", "/LIBRARY/CACHES", "/Library/caches/", "/applications", "/USERS/ALEX",
                  "/users/alex/library", "/Users/Alex/LIBRARY", "/users/alex/library/caches", "/USR/LOCAL",
                  "/Users/alex/documents", "/system/library", "/USR/BIN/ls", "/private/VAR/folders"] {
            XCTAssertFalse(UninstallSafety.isSafeDeletionTarget(p, home: "/Users/alex"), p)
        }
        XCTAssertFalse(UninstallSafety.isSafeDeletionTarget("/Users/alex/Library", home: "/users/ALEX"),
                       "home given in a different case must still protect its own folders")
        XCTAssertTrue(UninstallSafety.isSafeDeletionTarget("/Users/alex/LIBRARY/Caches/com.foo", home: "/Users/alex"))
        XCTAssertTrue(LeftoverPaths.isSIPProtected("/SYSTEM/library/x"))
        XCTAssertTrue(LeftoverPaths.isSIPProtected("//usr//bin/ls"))
        XCTAssertFalse(LeftoverPaths.isSIPProtected("/usr/local/bin/x"))
        XCTAssertFalse(LeftoverPaths.isSIPProtected("/Users/alex/System/Library"))
    }

    func testIrreplaceablePersonalDataStoresAreNeverTargets() {
        for p in ["/Users/alex/Pictures/Photos Library.photoslibrary", "/users/alex/pictures/photos library.PHOTOSLIBRARY/",
                  "/Users/alex/Library/Messages", "/Users/alex/Library/Mail", "/Users/alex/Library/Calendars",
                  "/Users/alex/Music/Music", "/Users/alex/Library/Keychains"] {
            XCTAssertFalse(UninstallSafety.isSafeDeletionTarget(p, home: "/Users/alex"), p)
        }
        // …but what is *inside* an ordinary Library folder is still fair game for a leftover
        XCTAssertTrue(UninstallSafety.isSafeDeletionTarget("/Users/alex/Library/Messages-extra-cache/x", home: "/Users/alex"))
    }

    func testSIPAndSystemPathsRefusedInEverySpelling() {
        for p in ["/System/Library/CoreServices", "//System//Library", "/usr/bin/ls", "/usr//bin/ls",
                  "/bin/sh", "/sbin/launchd", "/usr/lib/libSystem.dylib", "/Library/SystemExtensions/x"] {
            XCTAssertFalse(UninstallSafety.isSafeDeletionTarget(p, home: home), p)
        }
    }

    /// Randomised: build paths out of protected pieces and junk and check the invariant
    /// "a path whose *canonical* form is protected is never safe".
    func testRandomPathsNeverBypassTheGate() {
        var rng = SeededRNG(seed: 42)
        let pieces = ["Library", "Caches", "Users", "alex", "Applications", "Documents", "System", "usr", "local",
                      "bin", "private", "var", "folders", "", "", ".", "..", "x", "com.foo.bar", "Application Support",
                      "LaunchDaemons", "Desktop", "Downloads"]
        let protectedCanonical: Set<String> = UninstallSafety.sharedDirs
        for _ in 0..<5000 {
            let n = 1 + rng.int(6)
            var parts: [String] = []
            for _ in 0..<n { parts.append(rng.pick(pieces)) }
            let slash = rng.pick(["/", "//", "///"])
            let path = "/" + parts.joined(separator: slash) + (rng.int(4) == 0 ? "/" : "")

            // canonical form (only meaningful when there are no dot components — those are refused anyway)
            let comps = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            let hasDot = comps.contains(".") || comps.contains("..")
            let canonical = "/" + comps.joined(separator: "/")
            let safe = UninstallSafety.isSafeDeletionTarget(path, home: home)

            if hasDot { XCTAssertFalse(safe, "\(path.debugDescription) contains dot components") }
            if protectedCanonical.contains(canonical) { XCTAssertFalse(safe, "\(path.debugDescription) → \(canonical)") }
            if canonical == "/Users/alex" { XCTAssertFalse(safe, path) }
            if canonical.hasPrefix("/Users/alex/") {
                let rel = String(canonical.dropFirst("/Users/alex/".count))
                if UninstallSafety.sharedHomeDirs.contains(rel) { XCTAssertFalse(safe, "\(path.debugDescription) → \(canonical)") }
            }
        }
    }
}

// MARK: - Shell quoting (the foundation of every generated script)

final class ShellQuotingFuzzTests: XCTestCase {
    /// Quote → ask a real shell to echo it back → must be byte-identical.
    func testQuotingRoundTripsThroughARealShell() throws {
        var rng = SeededRNG(seed: 7)
        let alphabet = Array("abcXYZ019 _-./'\"`$\\!*?[]{}()<>|&;#~%^=+,:@\t") + ["é", "日", "🙂"].map { Character($0) }
        var samples = ["", "'", "''", "'\\''", "a'b", "$(whoami)", "`id`", "; rm -rf /", "\\", "\\\\n", "a b", "-n", "--", "*", "~"]
        for _ in 0..<150 {
            let n = 1 + rng.int(24)
            samples.append(String((0..<n).map { _ in alphabet[rng.int(alphabet.count)] }))
        }
        for s in samples {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "printf '%s' " + LaunchctlScripts.q(s)]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            XCTAssertEqual(String(decoding: data, as: UTF8.self), s, "quoting broke for \(s.debugDescription)")
        }
    }

    func testStringEscExtensionAgreesWithQ() {
        for s in ["plain", "it's", "a'b'c", "''", ""] {
            XCTAssertEqual("'" + s.esc + "'", LaunchctlScripts.q(s))
        }
    }
}

// MARK: - AI merge invariants

final class AIMergeInvariantTests: XCTestCase {
    private let home = "/Users/alex"

    func testRandomResponsesNeverRaiseSafetyOrConfidenceOrNominateProtectedPaths() {
        var rng = SeededRNG(seed: 1234)
        let safeties = ["safe", "caution", "review", "SAFE", "Review", "", "definitely", "0"]
        let cats = CleanupCategory.allCases.map { $0.rawValue } + ["bogus", ""]
        let extraPaths = ["/", "~", "~/", "/Users/alex", "/Users/alex/Library", "/Library//Caches", "//Library/Caches/",
                          "/Users/alex/Library/Developer/Xcode/DerivedData", "/Users/alex/Library/Caches/ok-1",
                          "/Users/alex/../root", "/System/Library", "relative", "~/Library/Caches/ok-2", "/usr//bin/ls",
                          "/Applications", "//Applications//"]

        for _ in 0..<400 {
            // random rule-engine results
            var items: [CleanupItem] = []
            for i in 0..<(1 + rng.int(6)) {
                let safety = SafetyLevel(rawValue: rng.int(3))!
                // The real rule engine caps confidence by risk level (CleanupRules.confidence); mirror that.
                let cap = safety == .safe ? 100 : (safety == .caution ? 79 : 60)
                items.append(CleanupItem(url: URL(fileURLWithPath: "/Users/alex/Library/Caches/item\(i)"),
                                         name: "item\(i)", size: Int64(1 + rng.int(500_000_000)),
                                         category: .cache, safety: safety, reason: "rule",
                                         confidence: rng.int(cap + 1), lastAccessedDays: rng.int(900)))
            }
            // random hostile response
            var overrides: [AIOverride] = []
            for item in items where rng.int(2) == 0 {
                overrides.append(AIOverride(path: rng.int(3) == 0 ? "~/Library/Caches/" + item.name : item.url.path,
                                            safety: rng.pick(safeties), category: rng.pick(cats),
                                            reason: String(repeating: "x\u{07}", count: rng.int(200)),
                                            include: rng.pick([true, false, nil]),
                                            confidence: rng.pick([nil, -5, 0, 50, 100, 1000, Int.max])))
            }
            let extras = (0..<rng.int(9)).map { _ in
                AIExtraPath(path: rng.pick(extraPaths), safety: rng.pick(safeties), category: rng.pick(cats),
                            reason: "r", sizeMB: Double(rng.int(10_000)))
            }
            let response = AICleanupResponse(overrides: overrides, extraPaths: extras)
            let merged = CleanupAIMerge.merge(items: items, response: response, home: home,
                                              fileExists: { _ in true }, sizeOf: { _ in 50_000_000 })

            let originals = Dictionary(uniqueKeysWithValues: items.map { ($0.url.path, $0) })
            for m in merged {
                if let orig = originals[m.url.path] {
                    XCTAssertGreaterThanOrEqual(m.safety, orig.safety, "AI lowered the risk level")
                    XCTAssertLessThanOrEqual(m.confidence, orig.confidence, "AI raised confidence")
                    if m.safety == .review { XCTAssertLessThanOrEqual(m.confidence, 60) }
                    if m.safety == .caution { XCTAssertLessThanOrEqual(m.confidence, 79) }
                    XCTAssertTrue(m.confidence >= 0 && m.confidence <= 100)
                    if m.canPermanentlyDelete { XCTAssertTrue(orig.canPermanentlyDelete, "AI unlocked permanent delete") }
                } else {
                    // an item the model added
                    XCTAssertTrue(UninstallSafety.isSafeDeletionTarget(m.url.path, home: home),
                                  "AI nominated an unsafe target: \(m.url.path)")
                    XCTAssertGreaterThanOrEqual(m.safety, .caution)
                    XCTAssertLessThanOrEqual(m.confidence, 50)
                    XCTAssertFalse(m.canPermanentlyDelete)
                }
                XCTAssertFalse(m.reason.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
            }
            XCTAssertLessThanOrEqual(merged.count, items.count + 5)
        }
    }
}

// MARK: - Parsers must never trap on garbage

final class ParserRobustnessTests: XCTestCase {
    private func garbage(_ rng: inout SeededRNG, length: Int) -> String {
        let pool: [Character] = Array("abc XYZ019:[]{}()#,\"'\\/\n\r\t=>.-_%@") + ["é", "日", "🙂", "\u{0}", "\u{FEFF}"].map { Character($0) }
        return String((0..<length).map { _ in pool[rng.int(pool.count)] })
    }

    func testParsersSurviveGarbageAndTruncatedRealSamples() {
        var rng = SeededRNG(seed: 99)
        let realBTM = """
         #1:
                         Name: Dropbox
                    Type: login item (0x4)
              Disposition: [enabled, allowed, visible, notified] (0xb)
               Identifier: 2.com.getdropbox.dropbox
                      URL: Contents/Library/LoginItems/DropboxLogin.app/ (relative to file:///Applications/Dropbox.app/)
        """
        let realPS = "  501   1:02:03  204800     4   501 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome\n"
        let realJSON = #"{"overrides":[{"path":"/a","safety":"safe","category":"Cache","reason":"r","include":true}],"extraPaths":[],"summary":"ok"}"#

        for _ in 0..<600 {
            let g = garbage(&rng, length: rng.int(200))
            _ = BTMParser.parse(g)
            _ = BTMParser.resolvedPath(fromURL: g)
            _ = BTMParser.parseDisposition(g)
            _ = BTMParser.stripIdentifierPrefix(g)
            _ = PSParser.parse(g)
            _ = PSParser.parse(g, hasWorkqueue: false)
            _ = PSParser.parseCPUTime(g)
            _ = LaunchctlDisabledDB.disabledLabels(from: g)
            _ = CleanupAIParsing.parse(g)
            _ = CleanupAIParsing.repairCandidates(g)
            _ = SystemDomainStateCache.parse(output: g)
            _ = LeftoverMatcher(appName: g, bundleID: g).strength(of: g)
            _ = PkgReceipt.installRoot(fromPkgInfo: g)
            _ = UninstallScript.parseFailures(g)
            _ = CleanupAIMerge.sanitize(g)
            _ = CleanupAIMerge.expand(g, home: "/Users/a"); _ = CleanupAIMerge.collapse(g, home: "/Users/a")
            _ = AppIndex().lookup(identifier: g)
        }
        for sample in [realBTM, realPS, realJSON] {
            for cut in 0...sample.count {
                let truncated = String(sample.prefix(cut))
                _ = BTMParser.parse(truncated)
                _ = PSParser.parse(truncated)
                _ = CleanupAIParsing.parse(truncated)
            }
        }
    }

    /// Any prefix of a valid response must either parse or cleanly return nil — and a response cut after
    /// the first complete override must still deliver it.
    func testTruncationRecoveryKeepsCompleteElements() {
        let full = #"{"overrides":[{"path":"/a","safety":"safe","category":"Cache","reason":"one","include":true},{"path":"/b","safety":"review","category":"Other","reason":"two"}],"extraPaths":[],"summary":"s"}"#
        let firstDone = full.range(of: #""include":true}"#)!.upperBound
        for cut in full.distance(from: full.startIndex, to: firstDone)...full.count {
            let parsed = CleanupAIParsing.parse(String(full.prefix(cut)))
            XCTAssertEqual(parsed?.overrides.first?.path, "/a", "lost the complete first element when cut at \(cut)")
        }
    }

    func testMatcherInvariants() {
        var rng = SeededRNG(seed: 5)
        let words = ["Slack", "slack", "Word", "com.foo.bar", "com.foo.bar.helper", "group.com.foo.bar", "x", "", "com.apple.thing"]
        for _ in 0..<2000 {
            let name = rng.pick(words), bid = rng.pick(words), file = rng.pick(words) + rng.pick(["", ".plist", " Helper", "-x", ".savedState"])
            let m = LeftoverMatcher(appName: name, bundleID: bid, installedBundleIDs: [bid + ".canary"])
            if let s = m.strength(of: file) {
                // a matched file must really mention the app name or bundle id
                let lower = file.lowercased()
                XCTAssertTrue(lower.contains(name.lowercased()) || lower.contains(bid.lowercased()), "\(file) matched \(name)/\(bid)")
                if !bid.lowercased().hasPrefix("com.apple.") { XCTAssertFalse(lower.hasPrefix("com.apple.")) }
                _ = s
            }
            XCTAssertNil(m.strength(of: ""))
            XCTAssertNil(m.strength(of: ".hidden"))
        }
    }
}

// MARK: - Cleanup rules must not auto-stage the user's own folders

final class CleanupRuleScopeTests: XCTestCase {
    private let home = "/Users/alex"
    private func classify(_ path: String, size: Int64 = 2_000_000) -> CleanupRules.Classification? {
        let url = URL(fileURLWithPath: path)
        return CleanupRules.classify(path: path, lowerName: url.lastPathComponent.lowercased(),
                                     ext: url.pathExtension.lowercased(), size: size,
                                     sizeLabel: "x", home: home)
    }

    func testPersonalFoldersThatMerelyHaveALogOrCacheLikeNameAreLeftAlone() {
        for personal in ["/Users/alex/Documents/Logs/taxes-2024.pdf",
                         "/Users/alex/Documents/Logs",
                         "/Users/alex/Documents/Cache/notes.txt",
                         "/Users/alex/Pictures/Caches/holiday.jpg"] {
            XCTAssertNil(classify(personal), "\(personal) is the user's own data — must not be auto-classified")
        }
    }

    func testRealLogsAndCachesInsideLibraryStillClassify() {
        XCTAssertEqual(classify("/Users/alex/Library/Logs/Foo/x.txt")?.category, .log)
        XCTAssertEqual(classify("/Users/alex/Library/Application Support/Foo/Logs/run.txt")?.category, .log)
        XCTAssertEqual(classify("/Users/alex/Library/Application Support/Foo/Cache/blob")?.category, .cache)
        XCTAssertEqual(classify("/Users/alex/Library/Caches/com.foo")?.category, .cache)
        XCTAssertEqual(classify("/Users/alex/.cache/pip/http")?.category, .cache)
        XCTAssertEqual(classify("/Users/alex/Documents/app/debug.log")?.category, .log)
        XCTAssertEqual(classify("/Users/alex/proj/node_modules")?.category, .cache)
    }
}

// MARK: - Auto-kill episode invariants

final class AutoKillEpisodeTests: XCTestCase {
    func testNeverKillsBeforeTerminateAndNeverActsOnProtectedOrForeignProcesses() {
        var rng = SeededRNG(seed: 2024)
        var tracker = AutoKillTracker(requiredHits: 3, protectedNames: ["WindowServer"])
        var sawTerminate = Set<Int32>()
        for step in 0..<3000 {
            var candidates: [AutoKillCandidate] = []
            for pid in Int32(90)...Int32(110) where rng.int(10) != 0 {          // pids come and go
                let protectedName = pid == 100
                let foreign = pid == 101
                candidates.append(AutoKillCandidate(pid: pid, name: protectedName ? "WindowServer" : "p\(pid)",
                                                    uid: foreign ? 0 : 501, cpu: Double(rng.int(160))))
            }
            let alive = Set(candidates.map { $0.pid })
            sawTerminate = sawTerminate.filter { alive.contains($0) }            // an exited pid's history is gone
            let actions = tracker.evaluate(candidates, threshold: 80, currentUID: 501, ownPID: 9999)
            for a in actions {
                XCTAssertFalse(a.pid <= 100, "pid <= 100 must never be touched (step \(step))")
                XCTAssertNotEqual(a.pid, 101, "foreign process touched")
                switch a.signal {
                case .terminate: sawTerminate.insert(a.pid)
                case .kill: XCTAssertTrue(sawTerminate.contains(a.pid), "SIGKILL without a prior SIGTERM for pid \(a.pid)")
                }
            }
            // A process that calmed down starts a fresh episode.
            for c in candidates where c.cpu <= 80 { sawTerminate.remove(c.pid) }
        }
    }
}

// MARK: - Process runner under load

final class ProcessRunnerStressTests: XCTestCase {
    func testManyConcurrentRunsAllReturnTheirOwnOutput() async {
        let results = await withTaskGroup(of: (Int, String, Int32).self, returning: [(Int, String, Int32)].self) { group in
            for i in 0..<60 {
                group.addTask {
                    let r = await ProcessRunner.shared.run("/bin/sh", ["-c", "echo job-\(i); echo err-\(i) 1>&2"], options: .init(timeout: 20))
                    return (i, r.stdout + "|" + r.stderr, r.exitCode)
                }
            }
            var out: [(Int, String, Int32)] = []
            for await r in group { out.append(r) }
            return out
        }
        XCTAssertEqual(results.count, 60)
        for (i, text, code) in results {
            XCTAssertEqual(code, 0)
            XCTAssertEqual(text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: ""),
                           "job-\(i)|err-\(i)", "outputs must never be mixed up between concurrent runs")
        }
    }

    func testCancellationStormLeavesNoStuckRunsAndTheLimiterRecovers() async {
        let start = Date()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    let t = Task { _ = await ProcessRunner.shared.run("/bin/sleep", ["30"]) }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    t.cancel()
                    _ = await t.value
                }
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 15, "cancelled runs must terminate their children promptly")
        // and the shared limiter must still hand out slots afterwards
        let after = await ProcessRunner.shared.run("/bin/echo", ["still-works"])
        XCTAssertEqual(after.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "still-works")
    }

    func testLimiterNeverLeaksSlotsWhenOperationsAreCancelled() async {
        let limiter = ConcurrentLimiter(limit: 2)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    let t = Task { await limiter.execute { try? await Task.sleep(nanoseconds: 50_000_000) } }
                    if Bool.random() { t.cancel() }
                    _ = await t.value
                }
            }
        }
        let ran = await limiter.execute { 42 }
        XCTAssertEqual(ran, 42, "a slot must be free again once everything finished")
    }
}
