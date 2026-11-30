import Foundation

// MARK: — Where leftovers live, and which entries there belong to the app
//
// The directory pass of the uninstaller scan, as a pure function of "what is in this folder" so it can be
// tested against a throw-away directory tree on any platform. (The macOS-only scanner adds Spotlight and
// package-receipt layers, sizes, deletability and the deletion safety gate on top of these candidates.)

struct LeftoverCandidate: Equatable {
    let path: String
    let source: String          // "~/Library", "/Library", "Temp Cache", optionally "… › Vendor"
    let strength: MatchStrength
}

enum LeftoverLayout {

    /// Folders under the home directory (relative) that apps leave data in.
    static let userLocations = [
        "Library/Application Support", "Library/Caches",
        "Library/Preferences",         "Library/Logs",
        "Library/Containers",          "Library/Group Containers",
        "Library/Cookies",             "Library/Saved Application State",
        "Library/WebKit",              "Library/HTTPStorages",
        "Library/Application Scripts", "Library/LaunchAgents",
        "Library/Preferences/ByHost",  "Library/PreferencePanes",
        "Library/QuickLook",           "Library/Internet Plug-Ins",
        "Library/Screen Savers",       "Library/Services",
        "Library/Logs/DiagnosticReports",
        "Library/Mail/Bundles",
        "Library/Automator",
        "Library/Fonts",
        "Library/PDF Services",
    ]

    /// Machine-wide folders (deleting from them needs administrator rights).
    static let systemLocations = [
        "/Library/Application Support",  "/Library/Caches",
        "/Library/Preferences",          "/Library/Logs",
        "/Library/LaunchAgents",         "/Library/LaunchDaemons",
        "/Library/PrivilegedHelperTools", "/Library/Extensions",
        "/Library/PreferencePanes",      "/Library/Fonts",
        "/Library/Logs/DiagnosticReports",
        "/Library/Security/SecurityAgentPlugins",
    ]

    static func source(forLocation loc: String, home: String) -> String {
        if loc.hasPrefix(home) { return "~/Library" }
        if loc.hasPrefix("/private/var/folders") || loc.hasPrefix("/var/folders") { return "Temp Cache" }
        return "/Library"
    }

    /// One level of every folder in `locations`; plus one level *inside* a vendor's shared folder
    /// (`Application Support/Google/Chrome`) — the vendor folder itself is never a candidate.
    /// - Parameters:
    ///   - listDirectory: names in a folder, or nil if it can't be read
    ///   - isRealDirectory: true for a real directory (not a symlink to one)
    static func directoryCandidates(matcher: LeftoverMatcher,
                                    locations: [String],
                                    home: String,
                                    listDirectory: (String) -> [String]?,
                                    isRealDirectory: (String) -> Bool) -> [LeftoverCandidate] {
        var out: [LeftoverCandidate] = []
        for loc in locations {
            guard let names = listDirectory(loc) else { continue }
            let source = source(forLocation: loc, home: home)
            for name in names {
                let path = (loc as NSString).appendingPathComponent(name)
                if let strength = matcher.strength(of: name) {
                    out.append(LeftoverCandidate(path: path, source: source, strength: strength))
                } else if matcher.isVendorFolder(name), isRealDirectory(path), let children = listDirectory(path) {
                    for child in children {
                        guard let strength = matcher.strengthInVendorFolder(child) else { continue }
                        out.append(LeftoverCandidate(path: (path as NSString).appendingPathComponent(child),
                                                     source: "\(source) › \(name)", strength: strength))
                    }
                }
            }
        }
        return out
    }
}
