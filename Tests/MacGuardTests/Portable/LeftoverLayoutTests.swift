import XCTest
@testable import MacGuard

/// Runs the directory pass of the uninstaller scan against a real (throw-away) directory tree laid out the
/// way macOS apps actually leave their data.
final class LeftoverLayoutTests: XCTestCase {
    private var home = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        home = NSTemporaryDirectory() + "macguard-layout-\(UUID().uuidString)"
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(atPath: home) }

    private func make(_ rel: String, dir: Bool = true) throws {
        let path = home + "/" + rel
        if dir {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
        } else {
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: Data("x".utf8))
        }
    }

    private func isDir(_ path: String) -> Bool {
        (try? fm.attributesOfItem(atPath: path))?[.type] as? FileAttributeType == .typeDirectory
    }

    private func candidates(_ matcher: LeftoverMatcher) -> [LeftoverCandidate] {
        LeftoverLayout.directoryCandidates(
            matcher: matcher,
            locations: LeftoverLayout.userLocations.map { "\(home)/\($0)" },
            home: home,
            listDirectory: { try? self.fm.contentsOfDirectory(atPath: $0) },
            isRealDirectory: { self.isDir($0) })
    }

    private func relative(_ cs: [LeftoverCandidate]) -> [String: MatchStrength] {
        Dictionary(cs.map { (String($0.path.dropFirst(home.count + 1)), $0.strength) }, uniquingKeysWith: { a, _ in a })
    }

    func testChromeLeftoversIncludingVendorSubfolders() throws {
        try make("Library/Application Support/Google/Chrome/Default/History", dir: false)
        try make("Library/Application Support/Google/Drive/data", dir: false)
        try make("Library/Caches/Google/Chrome/Cache", dir: true)
        try make("Library/Caches/com.google.Chrome", dir: true)
        try make("Library/Preferences/com.google.Chrome.plist", dir: false)
        try make("Library/Preferences/com.google.Chrome.canary.plist", dir: false)
        try make("Library/Preferences/com.google.Keystone.Agent.plist", dir: false)
        try make("Library/Saved Application State/com.google.Chrome.savedState", dir: true)
        try make("Library/LaunchAgents/com.google.keystone.agent.plist", dir: false)

        let matcher = LeftoverMatcher(appName: "Google Chrome", bundleID: "com.google.Chrome",
                                      installedBundleIDs: ["com.google.Chrome", "com.google.Chrome.canary"])
        let found = relative(candidates(matcher))

        XCTAssertEqual(found["Library/Application Support/Google/Chrome"], .namePrefix, "profile data, but only a guess")
        XCTAssertEqual(found["Library/Caches/Google/Chrome"], .namePrefix)
        XCTAssertEqual(found["Library/Caches/com.google.Chrome"], .bundleID)
        XCTAssertEqual(found["Library/Preferences/com.google.Chrome.plist"], .bundleID)
        XCTAssertEqual(found["Library/Saved Application State/com.google.Chrome.savedState"], .bundleID)

        XCTAssertNil(found["Library/Application Support/Google"], "the shared vendor folder must never be offered")
        XCTAssertNil(found["Library/Application Support/Google/Drive"], "another Google product")
        XCTAssertNil(found["Library/Preferences/com.google.Chrome.canary.plist"], "Canary is installed and owns it")
        XCTAssertNil(found["Library/Preferences/com.google.Keystone.Agent.plist"])
        XCTAssertNil(found["Library/LaunchAgents/com.google.keystone.agent.plist"])
    }

    func testVSCodeFindsItsDataUnderTheOtherNameButUnticked() throws {
        try make("Library/Application Support/Code/User/settings.json", dir: false)
        try make("Library/Application Support/Electron/x", dir: false)
        try make("Library/Caches/com.microsoft.VSCode", dir: true)
        try make("Library/Preferences/com.microsoft.VSCode.plist", dir: false)

        let matcher = LeftoverMatcher(appName: "Visual Studio Code", bundleID: "com.microsoft.VSCode",
                                      alternateNames: ["Code", "Electron", "Visual Studio Code"])
        let found = relative(candidates(matcher))
        XCTAssertEqual(found["Library/Application Support/Code"], .namePrefix)
        XCTAssertEqual(found["Library/Caches/com.microsoft.VSCode"], .bundleID)
        XCTAssertNil(found["Library/Application Support/Electron"], "every Electron app's folder")
        XCTAssertFalse(MatchStrength.namePrefix.selectedByDefault)
    }

    func testEveryCandidatePassesTheDeletionGateAndNothingSharedIsOffered() throws {
        try make("Library/Application Support/Slack/Cache/x", dir: false)
        try make("Library/Containers/com.tinyspeck.slackmacgap/Data/x", dir: false)
        try make("Library/Group Containers/BQR82RBBHL.com.tinyspeck.slackmacgap/x", dir: false)
        try make("Library/Application Support/Google/Chrome", dir: true)
        let matcher = LeftoverMatcher(appName: "Slack", bundleID: "com.tinyspeck.slackmacgap")
        let cs = candidates(matcher)
        XCTAssertGreaterThanOrEqual(cs.count, 3)
        for c in cs {
            XCTAssertTrue(UninstallSafety.isSafeDeletionTarget(c.path, home: home), "\(c.path) must pass the gate")
            XCTAssertFalse(["Library", "Library/Application Support", "Library/Containers"].contains(String(c.path.dropFirst(home.count + 1))))
        }
        let paths = Set(cs.map { String($0.path.dropFirst(home.count + 1)) })
        XCTAssertTrue(paths.contains("Library/Application Support/Slack"))
        XCTAssertTrue(paths.contains("Library/Containers/com.tinyspeck.slackmacgap"))
        XCTAssertTrue(paths.contains("Library/Group Containers/BQR82RBBHL.com.tinyspeck.slackmacgap"))
        XCTAssertFalse(paths.contains("Library/Application Support/Google/Chrome"), "someone else's data")
    }

    func testSymlinkedVendorFolderIsNotFollowed() throws {
        try make("elsewhere/Chrome/precious", dir: false)
        try make("Library/Application Support", dir: true)
        try fm.createSymbolicLink(atPath: home + "/Library/Application Support/Google", withDestinationPath: home + "/elsewhere")
        let matcher = LeftoverMatcher(appName: "Google Chrome", bundleID: "com.google.Chrome")
        let found = relative(candidates(matcher))
        XCTAssertTrue(found.isEmpty, "a symlinked vendor folder must not be walked into: \(found)")
    }

    func testMissingLocationsAreSkippedAndSourcesAreLabelled() throws {
        let matcher = LeftoverMatcher(appName: "Nothing", bundleID: "com.example.nothing")
        XCTAssertTrue(candidates(matcher).isEmpty)
        XCTAssertEqual(LeftoverLayout.source(forLocation: home + "/Library/Caches", home: home), "~/Library")
        XCTAssertEqual(LeftoverLayout.source(forLocation: "/Library/Caches", home: home), "/Library")
        XCTAssertEqual(LeftoverLayout.source(forLocation: "/private/var/folders/ab/cd/C", home: home), "Temp Cache")
    }

    func testNestedMatchesCollapseToTheOutermost() {
        let base = home + "/Library/Application Support/Slack"
        let kept = LeftoverPaths.keepOutermost([base, base + "/Cache", base + "/Cache/x", home + "/Library/Caches/com.x"])
        XCTAssertEqual(Set(kept), [base, home + "/Library/Caches/com.x"])
    }
}
