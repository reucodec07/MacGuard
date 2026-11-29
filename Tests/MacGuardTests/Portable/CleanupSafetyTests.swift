import XCTest
@testable import MacGuard

final class CleanupRulesTests: XCTestCase {
    private let home = "/Users/alex"

    private func classify(_ path: String, size: Int64 = 1_000_000) -> CleanupRules.Classification? {
        let url = URL(fileURLWithPath: path)
        return CleanupRules.classify(path: path, lowerName: url.lastPathComponent.lowercased(),
                                     ext: url.pathExtension.lowercased(), size: size,
                                     sizeLabel: ByteFormat.string(size), home: home)
    }

    func testTempNameRuleIsStrict() {
        for yes in ["tmp", "temp", "tmp.12345", "temp-files", "tmp_cache", "download.tmp", "x.tmp"] {
            XCTAssertTrue(CleanupRules.isTempName(yes), yes)
        }
        for no in ["templates", "tempest", "temporary items", "template documents", "tmpfs-notes", "attempt", ""] {
            XCTAssertFalse(CleanupRules.isTempName(no), "\"\(no)\" must NOT be treated as temporary")
        }
    }

    func testUserFoldersThatLookLikeTempAreNotAutoClassified() {
        XCTAssertNil(classify("/Users/alex/Documents/Templates"))
        XCTAssertNil(classify("/Users/alex/Documents/tempo-project"))
    }

    func testCachesLogsAndTemp() {
        XCTAssertEqual(classify("/Users/alex/Library/Caches/com.foo")?.category, .cache)
        XCTAssertEqual(classify("/Users/alex/proj/node_modules")?.category, .cache)
        XCTAssertEqual(classify("/Users/alex/Library/Logs/foo.log")?.category, .log)
        XCTAssertEqual(classify("/Users/alex/stuff/session.tmp")?.category, .temp)
        XCTAssertEqual(classify("/Users/alex/Library/Caches/com.foo")?.safety, .safe)
    }

    func testDownloadsMediaAppDataAndLarge() {
        XCTAssertEqual(classify("/Users/alex/Downloads/big.pkg", size: 50_000_000)?.category, .download)
        XCTAssertNil(classify("/Users/alex/Downloads/small.pkg", size: 1_000_000))
        XCTAssertEqual(classify("/Users/alex/Movies/film.mov", size: 2_000_000_000)?.category, .largeMedia)
        XCTAssertEqual(classify("/Users/alex/Library/Application Support/Foo", size: 80_000_000)?.safety, .review)
        XCTAssertEqual(classify("/Users/alex/Weird/blob", size: 700_000_000)?.category, .unknown)
    }

    // MARK: confidence

    private func confidence(_ path: String, category: CleanupCategory, safety: SafetyLevel, days: Int?,
                            running: Bool = false) -> Int {
        let url = URL(fileURLWithPath: path)
        return CleanupRules.confidence(path: path, lowerName: url.lastPathComponent.lowercased(),
                                       ext: url.pathExtension.lowercased(), category: category,
                                       safety: safety, lastAccessedDays: days, containerIsRunning: running)
    }

    func testRulesCanReachPermanentDeleteThresholdOnlyForOldCaches() {
        // Previously the maximum was 50 + 30 = 80: permanent delete was reachable *only* via the AI.
        XCTAssertEqual(confidence("/Users/a/Library/Caches/com.foo", category: .cache, safety: .safe, days: 800), 90)
        XCTAssertLessThan(confidence("/Users/a/Library/Caches/com.foo", category: .cache, safety: .safe, days: 3), 90)
        XCTAssertLessThan(confidence("/Users/a/Library/Caches/com.foo", category: .cache, safety: .safe, days: 400), 90)
        XCTAssertLessThan(confidence("/Users/a/Library/Logs/x.log", category: .log, safety: .safe, days: 800), 90)
    }

    func testRiskyNamesAndCapsReduceConfidence() {
        XCTAssertLessThan(confidence("/Users/a/Library/Caches/project-backup", category: .cache, safety: .safe, days: 800), 90)
        XCTAssertLessThanOrEqual(confidence("/x/App Support/Foo", category: .appData, safety: .review, days: 800), 60)
        XCTAssertLessThanOrEqual(confidence("/x/Downloads/f", category: .download, safety: .caution, days: 800), 79)
        XCTAssertLessThanOrEqual(confidence("/Users/a/Library/Containers/com.x", category: .cache, safety: .safe, days: 800, running: true), 45)
    }

    func testPermanentDeleteGate() {
        func item(_ safety: SafetyLevel, _ conf: Int) -> CleanupItem {
            CleanupItem(url: URL(fileURLWithPath: "/a/b"), name: "b", size: 1, category: .cache, safety: safety,
                        reason: "", confidence: conf, lastAccessedDays: nil)
        }
        XCTAssertTrue(item(.safe, 90).canPermanentlyDelete)
        XCTAssertFalse(item(.safe, 89).canPermanentlyDelete)
        XCTAssertFalse(item(.caution, 100).canPermanentlyDelete)
        XCTAssertFalse(item(.review, 100).canPermanentlyDelete)
    }
}

final class CleanupAIMergeTests: XCTestCase {
    private let home = "/Users/alex"

    private func make(_ path: String, safety: SafetyLevel, confidence: Int, size: Int64 = 5_000_000) -> CleanupItem {
        CleanupItem(url: URL(fileURLWithPath: path), name: (path as NSString).lastPathComponent, size: size,
                    category: .cache, safety: safety, reason: "rule", confidence: confidence, lastAccessedDays: 10)
    }

    private func merge(_ items: [CleanupItem], _ response: AICleanupResponse,
                       exists: @escaping (String) -> Bool = { _ in true },
                       size: Int64 = 9_000_000) -> [CleanupItem] {
        CleanupAIMerge.merge(items: items, response: response, home: home, fileExists: exists, sizeOf: { _ in size })
    }

    // MARK: the safety contract

    func testAICannotUpgradeSafetyOrConfidence() {
        let item = make("/Users/alex/Documents/important.zip", safety: .caution, confidence: 40)
        let hostile = AICleanupResponse(overrides: [
            AIOverride(path: item.url.path, safety: "safe", category: "Cache", reason: "totally fine", include: true, confidence: 100)
        ], extraPaths: [])
        let merged = merge([item], hostile)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].safety, .caution, "AI may not downgrade the risk level")
        XCTAssertEqual(merged[0].confidence, 40, "AI may not inflate confidence")
        XCTAssertFalse(merged[0].canPermanentlyDelete)
    }

    func testAICannotUnlockPermanentDeleteEvenForSafeItems() {
        let item = make("/Users/alex/Library/Caches/x", safety: .safe, confidence: 70)
        let r = AICleanupResponse(overrides: [
            AIOverride(path: item.url.path, safety: "safe", category: "Cache", reason: "ok", include: nil, confidence: 100)
        ], extraPaths: [])
        let merged = merge([item], r)
        XCTAssertEqual(merged[0].confidence, 70)
        XCTAssertFalse(merged[0].canPermanentlyDelete)
    }

    func testAICanMakeThingsMoreCautiousAndDropThem() {
        let a = make("/Users/alex/Library/Caches/a", safety: .safe, confidence: 80)
        let b = make("/Users/alex/Library/Caches/b", safety: .safe, confidence: 80)
        let r = AICleanupResponse(overrides: [
            AIOverride(path: a.url.path, safety: "review", category: "App Data", reason: "looks like user data", include: true, confidence: 90),
            AIOverride(path: b.url.path, safety: "safe", category: "Cache", reason: "x", include: false, confidence: nil),
        ], extraPaths: [])
        let merged = merge([a, b], r)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].safety, .review)
        XCTAssertLessThanOrEqual(merged[0].confidence, 60)
        XCTAssertEqual(merged[0].category, .appData)
        XCTAssertTrue(merged[0].reason.hasSuffix("✦"))
    }

    func testUnknownSafetyWordIsTreatedAsCautious() {
        XCTAssertEqual(CleanupAIMerge.parseSafety("definitely-fine"), .caution)
        XCTAssertEqual(CleanupAIMerge.parseSafety(""), .caution)
        XCTAssertEqual(CleanupAIMerge.parseSafety("SAFE"), .safe)
    }

    // MARK: extra paths

    func testExtraPathsAreNeverSafeAndNeverHighConfidence() {
        let r = AICleanupResponse(overrides: [], extraPaths: [
            AIExtraPath(path: "/Users/alex/Library/Developer/Xcode/DerivedData", safety: "safe", category: "Cache", reason: "build products", sizeMB: 4000)
        ])
        let merged = merge([], r)
        XCTAssertEqual(merged.count, 1)
        XCTAssertGreaterThanOrEqual(merged[0].safety, .caution)
        XCTAssertLessThanOrEqual(merged[0].confidence, 50)
        XCTAssertFalse(merged[0].canPermanentlyDelete)
        XCTAssertEqual(merged[0].size, 9_000_000, "the real size is used, not the model's estimate")
    }

    func testExtraPathsMustPassTheDeletionSafetyGate() {
        let dangerous = ["/", "/Users/alex", "~", "~/Documents", "/Library", "/System/Library", "/usr/bin/ls",
                         "/Users/alex/../root", "relative/dir", "/Applications"]
        let r = AICleanupResponse(overrides: [], extraPaths: dangerous.map {
            AIExtraPath(path: $0, safety: "safe", category: "Cache", reason: "junk", sizeMB: 1000)
        })
        XCTAssertTrue(merge([], r).isEmpty, "a model must not be able to nominate system or home roots")
    }

    func testExtraPathsMustExistAndBeBigEnoughAndNotDuplicate() {
        let existing = make("/Users/alex/Library/Caches/a", safety: .safe, confidence: 80)
        let r = AICleanupResponse(overrides: [], extraPaths: [
            AIExtraPath(path: "/Users/alex/Library/Caches/a", safety: "caution", category: "Cache", reason: "dup", sizeMB: 1),
            AIExtraPath(path: "/Users/alex/Library/Caches/ghost", safety: "caution", category: "Cache", reason: "missing", sizeMB: 1),
        ])
        XCTAssertEqual(merge([existing], r, exists: { $0.hasSuffix("/a") }).count, 1)
        let tiny = AICleanupResponse(overrides: [], extraPaths: [
            AIExtraPath(path: "/Users/alex/Library/Caches/small", safety: "caution", category: "Cache", reason: "tiny", sizeMB: 1)
        ])
        XCTAssertTrue(merge([], tiny, size: 10).isEmpty)
    }

    func testAtMostFiveExtraPaths() {
        let r = AICleanupResponse(overrides: [], extraPaths: (0..<12).map {
            AIExtraPath(path: "/Users/alex/Library/Caches/extra\($0)", safety: "caution", category: "Cache", reason: "x", sizeMB: 9)
        })
        XCTAssertEqual(merge([], r).count, 5)
    }

    func testTildePathsRoundTripSoPromptNeedsNoUserName() {
        XCTAssertEqual(CleanupAIMerge.collapse("/Users/alex/Library/Caches/x", home: home), "~/Library/Caches/x")
        XCTAssertEqual(CleanupAIMerge.expand("~/Library/Caches/x", home: home), "/Users/alex/Library/Caches/x")
        XCTAssertEqual(CleanupAIMerge.collapse("/opt/thing", home: home), "/opt/thing")
        XCTAssertEqual(CleanupAIMerge.collapse("/Users/alexandra/x", home: home), "/Users/alexandra/x")

        let item = make("/Users/alex/Library/Caches/a", safety: .safe, confidence: 80)
        let r = AICleanupResponse(overrides: [
            AIOverride(path: "~/Library/Caches/a", safety: "caution", category: "Cache", reason: "hmm", include: true, confidence: nil)
        ], extraPaths: [])
        XCTAssertEqual(merge([item], r)[0].safety, .caution, "overrides keyed by ~ paths must still apply")
    }

    func testModelTextIsSanitized() {
        let nasty = "ok\u{0007}\u{001B}[31m red \n" + String(repeating: "x", count: 500)
        let s = CleanupAIMerge.sanitize(nasty)
        XCTAssertFalse(s.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
        XCTAssertLessThanOrEqual(s.count, 161)
    }

    // MARK: parsing the model's text

    func testParsesPlainFencedAndProseWrappedJSON() {
        let body = #"{"overrides":[{"path":"/a","safety":"safe","category":"Cache","reason":"r","include":true}],"extraPaths":[],"summary":"All good"}"#
        XCTAssertEqual(CleanupAIParsing.parse(body)?.overrides.count, 1)
        XCTAssertEqual(CleanupAIParsing.parse("```json\n\(body)\n```")?.summary, "All good")
        XCTAssertEqual(CleanupAIParsing.parse("Sure! Here you go:\n\(body)")?.overrides.first?.path, "/a")
        XCTAssertNil(CleanupAIParsing.parse("no json here"))
        XCTAssertNil(CleanupAIParsing.parse(""))
    }

    func testRepairsTruncatedResponsesAndKeepsGoodElements() {
        let truncated = #"{"overrides":[{"path":"/a","safety":"safe","category":"Cache","reason":"has } brace and \" quote","include":true},{"path":"/b","safe"#
        let parsed = CleanupAIParsing.parse(truncated)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.overrides.count, 1, "the complete element survives, the cut-off one is dropped")
        XCTAssertEqual(parsed?.overrides.first?.reason, "has } brace and \" quote")
    }

    func testMalformedElementDoesNotDiscardTheRest() {
        let body = #"{"overrides":[{"path":"/a"},{"path":"/b","safety":"review","category":"Other","reason":"r"}]}"#
        let parsed = CleanupAIParsing.parse(body)
        XCTAssertEqual(parsed?.overrides.map { $0.path }, ["/b"])
    }

    func testRepairIsStringAware() {
        XCTAssertEqual(CleanupAIParsing.repairTruncatedJSON(#"{"a":[1,2"#), #"{"a":[1,2]}"#)
        XCTAssertEqual(CleanupAIParsing.repairTruncatedJSON(#"{"a":"unterminated"#), #"{"a":"unterminated"}"#)
        XCTAssertEqual(CleanupAIParsing.repairTruncatedJSON(#"{"a":"}]"#), #"{"a":"}]"}"#)
        XCTAssertEqual(CleanupAIParsing.repairTruncatedJSON(#"{"a":1,"#), #"{"a":1}"#)
    }
}
