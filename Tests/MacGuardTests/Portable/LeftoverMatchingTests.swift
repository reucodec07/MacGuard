import XCTest
@testable import MacGuard

final class LeftoverMatchingTests: XCTestCase {

    private func word() -> LeftoverMatcher {
        LeftoverMatcher(appName: "Word", bundleID: "com.microsoft.Word")
    }

    // The regression that motivated the rewrite.
    func testGenericWordsNoLongerMatchUnrelatedFiles() {
        let m = word()
        for innocent in ["Password Manager", "com.apple.Passwords.plist", "Keywords", "swordfish", "Crossword Helper.plist",
                         "Wordpress Backup", "com.example.word.plist"] {
            XCTAssertNil(m.strength(of: innocent), "\(innocent) must not be claimed by \"Word\"")
        }
    }

    func testBundleIdentifierMatches() {
        let m = word()
        XCTAssertEqual(m.strength(of: "com.microsoft.Word.plist"), .bundleID)
        XCTAssertEqual(m.strength(of: "com.microsoft.Word"), .bundleID)
        XCTAssertEqual(m.strength(of: "com.microsoft.Word.savedState"), .bundleID)
        XCTAssertEqual(m.strength(of: "com.microsoft.Word.helper"), .bundleID)
        XCTAssertEqual(m.strength(of: "UBF8T346G9.com.microsoft.Word"), .bundleID, "team-prefixed group container")
        XCTAssertEqual(m.strength(of: "group.com.microsoft.Word"), .bundleID)
        XCTAssertNil(m.strength(of: "xcom.microsoft.Wordx"), "must respect identifier boundaries")
        XCTAssertNil(m.strength(of: "com.microsoft.WordPad"), "different app id sharing a prefix")
    }

    func testNameMatches() {
        let m = LeftoverMatcher(appName: "Slack", bundleID: "com.tinyspeck.slackmacgap")
        XCTAssertEqual(m.strength(of: "Slack"), .exactName)
        XCTAssertEqual(m.strength(of: "slack"), .exactName)
        XCTAssertEqual(m.strength(of: "Slack Helper"), .namePrefix)
        XCTAssertEqual(m.strength(of: "Slack-Crashes"), .namePrefix)
        XCTAssertNil(m.strength(of: "Slackware"))
        XCTAssertNil(m.strength(of: "Black Slack Theme") )
    }

    func testWeakMatchesAreNotPreselected() {
        XCTAssertTrue(MatchStrength.bundleID.selectedByDefault)
        XCTAssertTrue(MatchStrength.exactName.selectedByDefault)
        XCTAssertFalse(MatchStrength.namePrefix.selectedByDefault)
    }

    func testShortNamesNeverMatchByName() {
        let m = LeftoverMatcher(appName: "X", bundleID: "com.example.x")
        XCTAssertNil(m.strength(of: "X"))
        XCTAssertNil(m.strength(of: "x.plist"))
    }

    func testSiblingAppsAreNotClaimed() {
        let installed: Set<String> = ["com.google.Chrome", "com.google.Chrome.canary", "com.google.Chrome.beta"]
        let m = LeftoverMatcher(appName: "Google Chrome", bundleID: "com.google.Chrome", installedBundleIDs: installed)
        XCTAssertEqual(m.strength(of: "com.google.Chrome.plist"), .bundleID)
        XCTAssertEqual(m.strength(of: "com.google.Chrome.helper.plist"), .bundleID)
        XCTAssertNil(m.strength(of: "com.google.Chrome.canary.plist"), "Chrome Canary's data belongs to Canary")
        XCTAssertNil(m.strength(of: "com.google.Chrome.beta"))
        // …but without Canary installed its leftovers are fair game for nobody else:
        let alone = LeftoverMatcher(appName: "Google Chrome", bundleID: "com.google.Chrome")
        XCTAssertEqual(alone.strength(of: "com.google.Chrome.canary.plist"), .bundleID)
    }

    func testAppleFilesAreProtectedFromThirdPartyApps() {
        let m = LeftoverMatcher(appName: "Notes Plus", bundleID: "com.notesplus.app")
        XCTAssertNil(m.strength(of: "com.apple.notes.plist"))
        let apple = LeftoverMatcher(appName: "GarageBand", bundleID: "com.apple.garageband10")
        XCTAssertEqual(apple.strength(of: "com.apple.garageband10.plist"), .bundleID)
    }

    func testHiddenAndEmptyNamesAreIgnored() {
        let m = word()
        XCTAssertNil(m.strength(of: ""))
        XCTAssertNil(m.strength(of: ".DS_Store"))
        XCTAssertNil(m.strength(of: ".com.microsoft.Word.plist"))
    }

    // MARK: pkg receipts

    func testPkgInstallRoot() {
        XCTAssertEqual(PkgReceipt.installRoot(fromPkgInfo: "package-id: x\nversion: 1\nvolume: /\nlocation: Applications\ninstall-time: 1"), "/Applications")
        XCTAssertEqual(PkgReceipt.installRoot(fromPkgInfo: "volume: /\nlocation: /"), "/")
        XCTAssertEqual(PkgReceipt.installRoot(fromPkgInfo: "volume: /\nlocation:"), "/")
        XCTAssertEqual(PkgReceipt.installRoot(fromPkgInfo: ""), "/")
        XCTAssertEqual(PkgReceipt.absolutePath(root: "/Applications", relative: "Foo.app/Contents"), "/Applications/Foo.app/Contents")
        XCTAssertEqual(PkgReceipt.absolutePath(root: "/", relative: "usr/local/bin/foo"), "/usr/local/bin/foo")
    }

    // MARK: path classification

    func testSIPAndHomeClassification() {
        XCTAssertTrue(LeftoverPaths.isSIPProtected("/System/Library/x"))
        XCTAssertTrue(LeftoverPaths.isSIPProtected("/usr/bin/tool"))
        XCTAssertFalse(LeftoverPaths.isSIPProtected("/usr/local/bin/tool"))
        XCTAssertFalse(LeftoverPaths.isSIPProtected("/Library/Preferences/x.plist"))
        XCTAssertTrue(LeftoverPaths.isUnder("/Users/me/Library/x", home: "/Users/me"))
        XCTAssertFalse(LeftoverPaths.isUnder("/Users/mel/Library/x", home: "/Users/me"), "prefix of a different user")
        XCTAssertEqual(LeftoverPaths.serviceLabel(forPlistPath: "/Library/LaunchDaemons/com.x.helper.plist"), "com.x.helper")
    }
}
