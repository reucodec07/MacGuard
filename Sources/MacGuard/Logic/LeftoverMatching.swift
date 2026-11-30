import Foundation

// MARK: — Which files belong to an app being uninstalled?
//
// The previous rule was `lastName.contains(term)` for every bundle-id segment longer than two
// letters. Uninstalling "Microsoft Word" therefore matched anything containing "word"
// (…Password…, …Keywords…) inside /Library/Preferences, /Library/Application Support and friends,
// and then deleted it with administrator rights.
//
// This matcher is deliberately conservative and grades its answer so weak matches can default to
// "unchecked" in the UI.

enum MatchStrength: Int, Comparable {
    case namePrefix = 0     // "Slack Helper" for app "Slack" — plausible, but review it
    case exactName  = 1     // "Slack" for app "Slack"
    case bundleID   = 2     // "com.tinyspeck.slackmacgap.plist"

    static func < (l: MatchStrength, r: MatchStrength) -> Bool { l.rawValue < r.rawValue }

    /// Strong matches are pre-selected; weak ones are not.
    var selectedByDefault: Bool { self != .namePrefix }
}

struct LeftoverMatcher {
    let appName: String
    let bundleID: String
    /// Bundle ids of *other* installed apps that extend this app's id (Chrome → Chrome Canary).
    private let siblingIDs: [String]

    private let name: String
    private let bid: String
    private let appleOwned: Bool

    init(appName: String, bundleID: String, installedBundleIDs: Set<String> = []) {
        self.appName = appName
        self.bundleID = bundleID
        self.name = appName.lowercased()
        self.bid = bundleID.lowercased()
        self.appleOwned = bundleID.lowercased().hasPrefix("com.apple.")
        self.siblingIDs = installedBundleIDs
            .map { $0.lowercased() }
            .filter { $0 != bundleID.lowercased() && $0.hasPrefix(bundleID.lowercased() + ".") }
    }

    private static let strippableExtensions: Set<String> = [
        "plist", "savedstate", "binarycookies", "log", "crash", "ips", "diag", "db", "sqlite",
        "lockfile", "cache", "helper", "agent", "daemon", "app", "pkg", "bom", "xpc",
    ]

    private static let delimiters: [Character] = [" ", "-", "_", "."]

    func strength(of fileName: String) -> MatchStrength? {
        let original = fileName.lowercased()
        guard !original.isEmpty, !original.hasPrefix(".") else { return nil }

        // Never claim Apple's own preference/support files for a third-party app.
        if !appleOwned && original.hasPrefix("com.apple.") { return nil }

        var forms = [original]
        let ext = (original as NSString).pathExtension
        if !ext.isEmpty, LeftoverMatcher.strippableExtensions.contains(ext) {
            forms.append((original as NSString).deletingPathExtension)
        }

        var best: MatchStrength?
        func consider(_ s: MatchStrength) { if best == nil || s > best! { best = s } }

        for form in forms {
            // 1. bundle identifier (specific enough to be trusted)
            if bid.count >= 5, bid.contains(".") {
                if let range = form.range(of: bid) {
                    let before = range.lowerBound == form.startIndex ? nil : form[form.index(before: range.lowerBound)]
                    let after  = range.upperBound == form.endIndex   ? nil : form[range.upperBound]
                    let leftOK  = before == nil || before == "." || before == "-" || before == "_"
                    let rightOK = after  == nil || after  == "." || after  == "-" || after  == "_"
                    if leftOK && rightOK && !belongsToSibling(form) { consider(.bundleID) }
                }
            }

            // 2. the app's display name
            if name.count >= 3 {
                if form == name {
                    consider(.exactName)
                } else if form.hasPrefix(name), let next = form.dropFirst(name.count).first,
                          LeftoverMatcher.delimiters.contains(next) {
                    consider(.namePrefix)
                }
            }
        }
        return best
    }

    func matches(_ fileName: String) -> Bool { strength(of: fileName) != nil }

    /// `com.google.Chrome.canary.plist` must not be claimed by Chrome when Chrome Canary is installed.
    private func belongsToSibling(_ form: String) -> Bool {
        siblingIDs.contains { sibling in
            guard let range = form.range(of: sibling) else { return false }
            let after = range.upperBound == form.endIndex ? nil : form[range.upperBound]
            return after == nil || after == "." || after == "-" || after == "_"
        }
    }
}

// MARK: — pkgutil receipt helpers

enum PkgReceipt {
    /// Parses `pkgutil --pkg-info` output into the absolute install root ("/" + location).
    static func installRoot(fromPkgInfo output: String) -> String {
        var volume = "/"
        var location = ""
        for line in output.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("volume:") { volume = String(t.dropFirst("volume:".count)).trimmingCharacters(in: .whitespaces) }
            if t.hasPrefix("location:") { location = String(t.dropFirst("location:".count)).trimmingCharacters(in: .whitespaces) }
        }
        let base = volume.isEmpty ? "/" : volume
        // "location: /" and "location:" both mean "the volume root".
        let trimmed = location.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return base }
        let joined = (base as NSString).appendingPathComponent(trimmed)
        return joined.hasPrefix("/") ? joined : "/" + joined
    }

    /// `pkgutil --files` paths are relative to the install root.
    static func absolutePath(root: String, relative: String) -> String {
        let r = relative.hasPrefix("/") ? String(relative.dropFirst()) : relative
        return (root as NSString).appendingPathComponent(r)
    }
}

// MARK: — Deletion classification

enum LeftoverPaths {
    /// Roots macOS protects with SIP; nothing here can be deleted by any app.
    static let sipRoots = [
        "/System/", "/usr/bin/", "/usr/sbin/", "/usr/lib/",
        "/bin/", "/sbin/", "/Library/SystemExtensions/",
    ]

    /// Spelling- and case-independent (`//System/Library`, `/system/library` are the same SIP folder).
    static func isSIPProtected(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        let canonical = "/" + parts.joined(separator: "/").lowercased() + "/"
        return sipRoots.contains { canonical.hasPrefix($0.lowercased()) }
    }

    static func isUnder(_ path: String, home: String) -> Bool {
        let h = home.hasSuffix("/") ? home : home + "/"
        return path.hasPrefix(h)
    }

    /// True if `path` is `base` itself or lives inside it — on a path-component boundary, so
    /// `/Applications/Foo.application` is NOT inside `/Applications/Foo.app`. Spelling- and
    /// case-independent, like the deletion gate (macOS volumes are case-insensitive by default).
    static func isInside(_ path: String, of base: String) -> Bool {
        let p = UninstallSafety.canonicalForm(path)
        let b = UninstallSafety.canonicalForm(base)
        return p == b || p.hasPrefix(b == "/" ? "/" : b + "/")
    }

    /// Drops every path that lies inside another path of the set: a folder *and* the files in it would
    /// otherwise be listed (and size-counted) twice, and deleted twice.
    static func keepOutermost(_ paths: [String]) -> [String] {
        let canonical = Set(paths.map { UninstallSafety.canonicalForm($0) })
        return paths.filter { path in
            var parent = (UninstallSafety.canonicalForm(path) as NSString).deletingLastPathComponent
            while parent.count > 1 {
                if canonical.contains(parent) { return false }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return true
        }
    }

    /// Launchd label for a plist path (prefers the file name — the Label key is checked by the caller).
    static func serviceLabel(forPlistPath path: String) -> String {
        ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }
}
