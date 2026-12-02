import XCTest
@testable import MacGuard

/// Runs the junk catalog against a real throw-away home directory.
final class JunkCatalogTests: XCTestCase {
    private var home = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        home = NSTemporaryDirectory() + "macguard-junk-\(UUID().uuidString)"
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(atPath: home) }

    private func make(_ rel: String, dir: Bool = true) throws {
        let path = home + "/" + rel
        if dir { try fm.createDirectory(atPath: path, withIntermediateDirectories: true) }
        else {
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: Data("x".utf8))
        }
    }
    private func isDir(_ p: String) -> Bool {
        (try? fm.attributesOfItem(atPath: p))?[.type] as? FileAttributeType == .typeDirectory
    }

    private func run(_ id: String, ages: [String: Int] = [:]) throws -> [JunkCandidate] {
        let target = try XCTUnwrap(JunkCatalog.targets(home: home).first { $0.id == id }, "no target \(id)")
        return JunkCatalog.candidates(
            for: target, home: home,
            list: { try? self.fm.contentsOfDirectory(atPath: $0) },
            exists: { self.fm.fileExists(atPath: $0) },
            isDirectory: { self.isDir($0) },
            ageDays: { ages[($0 as NSString).lastPathComponent] })
    }

    private func names(_ cs: [JunkCandidate]) -> [String] { cs.map { ($0.path as NSString).lastPathComponent } }

    // MARK: caches

    func testCachesAreSafeButSystemServiceCachesAreNotPreticked() throws {
        for n in ["com.spotify.client", "com.apple.Safari", "com.apple.bird", "CloudKit", "Google", ".hidden"] {
            try make("Library/Caches/\(n)")
        }
        let found = try Dictionary(uniqueKeysWithValues: run("user-caches").map { (($0.path as NSString).lastPathComponent, $0.safety) })
        XCTAssertEqual(found["com.spotify.client"], .safe)
        XCTAssertEqual(found["Google"], .safe)
        XCTAssertEqual(found["com.apple.Safari"], .safe, "Safari's web cache is a plain cache")
        XCTAssertEqual(found["com.apple.bird"], .caution, "iCloud Drive's sync cache belongs to a system service")
        XCTAssertEqual(found["CloudKit"], .caution)
        XCTAssertNil(found[".hidden"])
    }

    func testMissingFoldersGiveNothing() throws {
        XCTAssertTrue(try run("user-caches").isEmpty)
        XCTAssertTrue(try run("cookies-chrome").isEmpty)
        XCTAssertTrue(try run("npm-cache").isEmpty)
    }

    // MARK: cookies

    func testChromeCookiesPerProfileUsingTheNewOrOldLocation() throws {
        try make("Library/Application Support/Google/Chrome/Default/Network/Cookies", dir: false)
        try make("Library/Application Support/Google/Chrome/Default/Cookies", dir: false)          // old file too
        try make("Library/Application Support/Google/Chrome/Profile 1/Cookies", dir: false)        // only the old layout
        try make("Library/Application Support/Google/Chrome/Crashpad/settings.dat", dir: false)    // not a profile
        try make("Library/Application Support/Google/Chrome/Local State", dir: false)
        let found = try run("cookies-chrome")
        XCTAssertEqual(found.count, 2, "one cookie database per profile: \(found.map(\.path))")
        XCTAssertTrue(found.contains { $0.path.hasSuffix("Default/Network/Cookies") })
        XCTAssertTrue(found.contains { $0.path.hasSuffix("Profile 1/Cookies") })
        XCTAssertTrue(found.allSatisfy { $0.safety == .caution && $0.target.category == .cookies })
        XCTAssertEqual(Set(found.map(\.title)), ["Chrome cookies — Default", "Chrome cookies — Profile 1"])
    }

    func testFirefoxAndSafariCookies() throws {
        try make("Library/Application Support/Firefox/Profiles/abc.default-release/cookies.sqlite", dir: false)
        try make("Library/Application Support/Firefox/Profiles/abc.default-release/places.sqlite", dir: false)
        try make("Library/Cookies/Cookies.binarycookies", dir: false)
        XCTAssertEqual(names(try run("cookies-firefox")), ["cookies.sqlite"], "history/bookmarks (places.sqlite) are not cookies")
        XCTAssertEqual(names(try run("cookies-safari")), ["Cookies.binarycookies"])
        XCTAssertTrue(try run("cookies-safari-container").isEmpty)
    }

    // MARK: old installers

    func testOnlyOldInstallerImagesInDownloadsAreOffered() throws {
        try make("Downloads/old.dmg", dir: false)
        try make("Downloads/new.dmg", dir: false)
        try make("Downloads/tax-return.pdf", dir: false)
        try make("Downloads/Folder.dmg", dir: true)
        try make("Downloads/OLD.PKG", dir: false)
        let found = try run("old-installers", ages: ["old.dmg": 90, "new.dmg": 2, "tax-return.pdf": 400, "Folder.dmg": 400, "OLD.PKG": 45])
        XCTAssertEqual(Set(names(found)), ["old.dmg", "OLD.PKG"])
        XCTAssertTrue(found.allSatisfy { $0.safety == .caution }, "a download is never pre-ticked")
    }

    // MARK: developer + app caches

    func testDerivedDataAndNamedCaches() throws {
        try make("Library/Developer/Xcode/DerivedData/MyApp-abcdef/Build")
        try make(".npm/_cacache/content-v2")
        try make("Library/Application Support/Slack/Cache/data")
        let derived = try run("xcode-derived")
        XCTAssertEqual(names(derived), ["MyApp-abcdef"])
        XCTAssertEqual(derived.first?.safety, .safe)
        XCTAssertEqual(names(try run("npm-cache")), ["_cacache"])
        let slack = try run("slack-cache")
        XCTAssertEqual(slack.count, 1)
        XCTAssertEqual(slack.first?.target.appBundleIDs, ["com.tinyspeck.slackmacgap"])
    }

    // MARK: invariants over the whole catalog

    func testCatalogInvariants() {
        let targets = JunkCatalog.targets(home: home)
        XCTAssertEqual(Set(targets.map(\.id)).count, targets.count, "ids must be unique")
        for t in targets {
            XCTAssertTrue(t.path.hasPrefix("/"), "\(t.id) path must be absolute after resolving ~")
            XCTAssertFalse(t.path.contains("~"), t.id)
            switch t.category {
            case .cookies, .backup:
                XCTAssertNotEqual(t.safety, .safe, "\(t.id): cookies and backups are never pre-ticked")
            default: break
            }
            if t.category == .cookies {
                XCTAssertFalse(t.appBundleIDs.isEmpty, "\(t.id): cookie databases must not be touched while the browser runs")
            }
            if t.id.hasPrefix("xcode-archives") || t.id == "ios-backups" {
                XCTAssertEqual(t.safety, .review, t.id)
            }
            XCTAssertFalse(t.reason.isEmpty)
        }
    }

    func testNothingTheGateForbidsIsEverOffered() throws {
        // Even a mis-specified target must not be able to surface a shared folder.
        let hostile = JunkTarget(id: "x", title: "x", path: home + "/Library", mode: .itself,
                                 category: .cache, safety: .safe, reason: "x")
        try make("Library")
        let cs = JunkCatalog.candidates(for: hostile, home: home, list: { _ in nil },
                                        exists: { _ in true }, isDirectory: { _ in true }, ageDays: { _ in nil })
        XCTAssertTrue(cs.isEmpty, "~/Library itself must never be a candidate")

        let root = JunkTarget(id: "y", title: "y", path: "/", mode: .children, category: .cache, safety: .safe, reason: "y")
        let cs2 = JunkCatalog.candidates(for: root, home: home, list: { _ in ["System", "Applications", "Users", "etc"] },
                                         exists: { _ in true }, isDirectory: { _ in true }, ageDays: { _ in nil })
        XCTAssertTrue(cs2.isEmpty, "children of / are all protected: \(cs2.map(\.path))")
    }

    func testEveryCandidateFromARealisticTreePassesTheGate() throws {
        for n in ["com.a.b", "com.apple.bird"] { try make("Library/Caches/\(n)") }
        try make("Library/Logs/DiagnosticReports")
        try make("Library/Developer/Xcode/DerivedData/X")
        var all: [JunkCandidate] = []
        for t in JunkCatalog.targets(home: home) {
            all += JunkCatalog.candidates(for: t, home: home,
                                          list: { try? self.fm.contentsOfDirectory(atPath: $0) },
                                          exists: { self.fm.fileExists(atPath: $0) },
                                          isDirectory: { self.isDir($0) }, ageDays: { _ in 100 })
        }
        XCTAssertGreaterThanOrEqual(all.count, 4)
        for c in all { XCTAssertTrue(UninstallSafety.isSafeDeletionTarget(c.path, home: home), c.path) }
    }
}
