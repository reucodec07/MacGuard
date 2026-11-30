import XCTest
@testable import MacGuard

final class BTMParsingTests: XCTestCase {

    // A trimmed-down but structurally faithful `sfltool dumpbtm` excerpt.
    private let realistic = """
    ========================
     Records for UID 501 : 5E3D7C1A-0000-0000-0000-000000000000
    ========================

     ServiceManagement migrated: true
     Items:

     #1:
                     UUID: 6D7B7B4D-1111-2222-3333-444444444444
                     Name: Dropbox
           Developer Name: Dropbox, Inc.
          Team Identifier: G7HH3F8CAK
                     Type: login item (0x4)
                    Flags: [  ] (0)
              Disposition: [enabled, allowed, visible, notified] (0xb)
               Identifier: 2.com.getdropbox.dropbox
                      URL: Contents/Library/LoginItems/DropboxLogin.app/ (relative to file:///Applications/Dropbox.app/)
          Executable Path: /Applications/Dropbox.app/Contents/MacOS/Dropbox

     #2:
                     UUID: 9B4C0000-1111-2222-3333-444444444444
                     Name: Adobe Creative Cloud
           Developer Name: Adobe Inc.
          Team Identifier: JQ525L2MZD
                     Type: legacy agent (0x10004)
                    Flags: [ legacy ] (0x1)
              Disposition: [disabled, allowed, visible, notified] (0xa)
               Identifier: com.adobe.AdobeCreativeCloud
                      URL: file:///Library/LaunchAgents/com.adobe.AdobeCreativeCloud.plist
          Executable Path: /Applications/Utilities/Adobe%20Creative%20Cloud/ACC/Creative%20Cloud

     #3:
                     Name: Example Corp
                     Type: developer (0x20)
               Identifier: Example Corp

     #4:
                     Name: Little Snitch Daemon
                     Type: legacy daemon (0x10008)
              Disposition: [enabled, allowed, visible, notified] (0xb)
               Identifier: at.obdev.littlesnitch.daemon
                      URL: file:///Library/LaunchDaemons/at.obdev.littlesnitch.daemon.plist
    """

    func testParsesRealisticDump() {
        let entries = BTMParser.parse(realistic)
        XCTAssertEqual(entries.count, 4)

        let dropbox = entries[0]
        XCTAssertEqual(dropbox.name, "Dropbox")
        XCTAssertEqual(dropbox.developerName, "Dropbox, Inc.")
        XCTAssertEqual(dropbox.teamID, "G7HH3F8CAK")
        XCTAssertEqual(dropbox.identifier, "2.com.getdropbox.dropbox")
        XCTAssertEqual(dropbox.cleanIdentifier, "com.getdropbox.dropbox")
        XCTAssertEqual(dropbox.disposition, 0xb)
        XCTAssertEqual(BTMParser.kind(urlPath: dropbox.resolvedPath, btmType: dropbox.type), .loginItem,
                       "\"login item (0x4)\" used to fall through to Unknown")

        let adobe = entries[1]
        XCTAssertEqual(adobe.disposition & 0x1, 0, "disabled items must not read as enabled")
        XCTAssertEqual(adobe.resolvedPath, "/Library/LaunchAgents/com.adobe.AdobeCreativeCloud.plist")
        XCTAssertEqual(BTMParser.kind(urlPath: adobe.resolvedPath, btmType: adobe.type), .launchAgent)

        XCTAssertTrue(entries[2].isDeveloperHeader)

        let daemon = entries[3]
        XCTAssertEqual(BTMParser.kind(urlPath: daemon.resolvedPath, btmType: daemon.type), .launchDaemon)
        XCTAssertEqual(daemon.disposition & 0x1, 1)
    }

    func testParsesLegacyMockFormat() {
        let mock = """
        Entry[0]
            url: file:///Library/LaunchDaemons/com.example.daemon.plist
            type: launchd
            disposition: [enabled, allowed, visible, notified] 0x11
            identifier: com.example.daemon
            developer name: Example Corp
            team identifier: EX123456
        """
        let entries = BTMParser.parse(mock)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].identifier, "com.example.daemon")
        XCTAssertEqual(entries[0].disposition, 0x11)
        XCTAssertEqual(entries[0].teamID, "EX123456")
    }

    func testEntriesSeparatedOnlyByBlankLines() {
        let out = """
        identifier: com.a.one
        url: file:///Library/LaunchAgents/com.a.one.plist

        identifier: com.b.two
        url: file:///Library/LaunchAgents/com.b.two.plist
        """
        XCTAssertEqual(BTMParser.parse(out).map { $0.identifier }, ["com.a.one", "com.b.two"])
    }

    func testNestedHashLinesDoNotSplitAnEntry() {
        let out = """
         #1:
                   Name: Thing
             Identifier: 3.com.thing.app
        Embedded Item Identifiers:
                     #0: 4.com.thing.helper
                    Type: app (0x2)
        """
        let entries = BTMParser.parse(out)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].type, "app (0x2)")
    }

    func testToleratesCarriageReturnLineEndings() {
        let out = "#1:\r  Identifier: com.a.one\r  URL: file:///Library/LaunchAgents/com.a.one.plist\r\r#2:\r  Identifier: com.b.two\r"
        XCTAssertEqual(BTMParser.parse(out).map { $0.identifier }, ["com.a.one", "com.b.two"])
    }

    func testDispositionParsing() {
        XCTAssertEqual(BTMParser.parseDisposition("[enabled, allowed, visible, notified] (0xb)"), 0xb)
        XCTAssertEqual(BTMParser.parseDisposition("[enabled] 0x11"), 0x11)
        XCTAssertEqual(BTMParser.parseDisposition("[disabled, allowed]") & 0x1, 0)
        XCTAssertEqual(BTMParser.parseDisposition("[enabled, allowed, visible]"), 0x7)
        XCTAssertEqual(BTMParser.parseDisposition("garbage"), 0)
    }

    func testIdentifierPrefixStripping() {
        XCTAssertEqual(BTMParser.stripIdentifierPrefix("16.com.apple.thing"), "com.apple.thing")
        XCTAssertEqual(BTMParser.stripIdentifierPrefix("com.apple.thing"), "com.apple.thing")
        XCTAssertEqual(BTMParser.stripIdentifierPrefix("1password.helper.x"), "1password.helper.x")
        XCTAssertEqual(BTMParser.stripIdentifierPrefix("1.0"), "1.0", "must not strip down to a non-identifier")
        XCTAssertEqual(BTMParser.stripIdentifierPrefix("Example Corp"), "Example Corp")
    }

    func testURLResolution() {
        XCTAssertEqual(BTMParser.resolvedPath(fromURL: "file:///Library/LaunchDaemons/x.plist"),
                       "/Library/LaunchDaemons/x.plist")
        XCTAssertEqual(BTMParser.resolvedPath(fromURL: "file:///Users/me/My%20Agents/y.plist"),
                       "/Users/me/My Agents/y.plist")
        XCTAssertEqual(
            BTMParser.resolvedPath(fromURL: "Contents/Library/LoginItems/H.app/ (relative to file:///Applications/A.app/)"),
            "/Applications/A.app/Contents/Library/LoginItems/H.app")
        XCTAssertEqual(BTMParser.resolvedPath(fromURL: ""), "")
    }

    func testKindDerivation() {
        XCTAssertEqual(BTMParser.kind(urlPath: "/Library/LaunchDaemons/a.plist", btmType: "launchd"), .launchDaemon)
        XCTAssertEqual(BTMParser.kind(urlPath: "/Library/LaunchAgents/a.plist", btmType: "launchd"), .launchAgent)
        XCTAssertEqual(BTMParser.kind(urlPath: "file:///Applications/E.app/Contents/Library/LoginItems/H.app", btmType: "loginitem"), .loginItem)
        XCTAssertEqual(BTMParser.kind(urlPath: "", btmType: "app (0x2)"), .loginItem)
        XCTAssertEqual(BTMParser.kind(urlPath: "", btmType: "legacy daemon (0x10008)"), .launchDaemon)
        XCTAssertEqual(BTMParser.kind(urlPath: "", btmType: "legacy agent (0x10004)"), .launchAgent)
        XCTAssertEqual(BTMParser.kind(urlPath: "", btmType: "mystery"), .unknown)
    }
}

final class AppIndexTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("macguard-appindex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func makeApp(_ name: String, bundleID: String?, in dir: URL? = nil) throws -> URL {
        let base = dir ?? root!
        let app = base.appendingPathComponent("\(name).app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        if let bundleID = bundleID {
            let data = try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": bundleID], format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
        }
        return app
    }

    func testExactAndParentIdentifierLookup() throws {
        let dropbox = try makeApp("Dropbox", bundleID: "com.getdropbox.dropbox")
        let index = AppIndex.build(directories: [root])

        XCTAssertEqual(index.lookup(identifier: "com.getdropbox.dropbox")?.path, dropbox.path)
        XCTAssertEqual(index.lookup(identifier: "COM.GetDropbox.Dropbox")?.path, dropbox.path)
        XCTAssertEqual(index.lookup(identifier: "2.com.getdropbox.dropbox")?.path, dropbox.path, "BTM numeric prefix")
        XCTAssertEqual(index.lookup(identifier: "com.getdropbox.dropbox.helper.login")?.path, dropbox.path,
                       "helpers resolve to the parent app")
        XCTAssertNil(index.lookup(identifier: "com.somebody.else"))
    }

    func testVendorSubfolderIsScanned() throws {
        let sub = root.appendingPathComponent("Adobe")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let app = try makeApp("Adobe Photoshop", bundleID: "com.adobe.Photoshop", in: sub)
        let index = AppIndex.build(directories: [root])
        XCTAssertEqual(index.lookup(identifier: "com.adobe.photoshop")?.path, app.path)
    }

    func testNameFallbackIsConservative() throws {
        let slack = try makeApp("Slack", bundleID: "com.tinyspeck.slackmacgap")
        let index = AppIndex.build(directories: [root])
        XCTAssertEqual(index.lookup(identifier: "com.example.slack.agent")?.path, slack.path)
        // short / generic segments must never match by name
        try makeApp("App", bundleID: nil)
        let index2 = AppIndex.build(directories: [root])
        XCTAssertNil(index2.lookup(identifier: "com.example.app.helper"))
    }

    func testAppWithoutInfoPlistDoesNotCrash() throws {
        try makeApp("Broken", bundleID: nil)
        let index = AppIndex.build(directories: [root])
        XCTAssertEqual(index.count, 0)
    }
}

final class EnclosingAppTests: XCTestCase {
    func testOutermostAppWins() {
        XCTAssertEqual(
            AppIndex.enclosingApp(forPath: "/Applications/Dropbox.app/Contents/Library/LoginItems/DropboxLogin.app/Contents/MacOS/x")?.path,
            "/Applications/Dropbox.app")
        XCTAssertEqual(AppIndex.enclosingApp(forPath: "/Applications/Foo.app")?.path, "/Applications/Foo.app")
        XCTAssertNil(AppIndex.enclosingApp(forPath: "/usr/local/bin/tool"))
        XCTAssertNil(AppIndex.enclosingApp(forPath: ""))
    }
}
