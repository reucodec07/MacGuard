import Foundation

// MARK: — Deletion safety gate + root deletion script
//
// Everything that eventually reaches `rm -rf` as root passes through `isSafeDeletionTarget` first,
// no matter how the candidate was discovered (Spotlight, pkg receipt, directory scan).

enum UninstallSafety {

    /// Directories that are shared by every app and must never be deleted wholesale.
    static let sharedDirs: Set<String> = [
        "/", "/Applications", "/Applications/Utilities", "/Users", "/Users/Shared",
        "/Library", "/Library/Application Support", "/Library/Caches",
        "/Library/Preferences", "/Library/LaunchAgents", "/Library/LaunchDaemons",
        "/Library/Group Containers", "/Library/Containers", "/Library/Logs",
        "/Library/PrivilegedHelperTools", "/Library/Extensions", "/Library/Fonts",
        "/Library/Frameworks", "/Library/ColorSync", "/Library/PreferencePanes",
        "/Library/Security", "/Library/Internet Plug-Ins", "/Library/Receipts",
        "/private", "/private/var", "/private/var/folders", "/private/var/db",
        "/private/var/db/receipts", "/private/tmp", "/private/etc",
        "/usr", "/usr/local", "/usr/local/bin", "/usr/local/lib", "/opt", "/opt/homebrew",
        "/System", "/var", "/etc", "/tmp", "/Volumes",
    ]

    /// Per-user folders that are shared by every app, relative to the home directory.
    static let sharedHomeDirs: Set<String> = [
        "", "Library", "Library/Application Support", "Library/Caches", "Library/Preferences",
        "Library/Logs", "Library/Containers", "Library/Group Containers", "Library/LaunchAgents",
        "Library/Saved Application State", "Library/WebKit", "Library/HTTPStorages",
        "Library/Application Scripts", "Library/Cookies", "Library/Fonts", "Library/Services",
        "Library/Mobile Documents", "Library/Keychains", "Library/Mail", "Library/Safari",
        // Irreplaceable personal data stores — never a "cleanup" or "leftover" target as a whole.
        "Library/Messages", "Library/Calendars", "Library/Reminders", "Library/Photos", "Library/Accounts",
        "Library/Metadata", "Library/Biome", "Library/IdentityServices",
        "Pictures/Photos Library.photoslibrary", "Music/Music", "Music/iTunes", "Movies/TV",
        "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public", "Applications",
    ]

    /// Canonical, case-folded spelling used for every comparison: repeated slashes collapsed, no trailing
    /// slash, lower-cased. macOS volumes are case-INsensitive by default, so `/library/caches`,
    /// `/Library//Caches` and `/Library/Caches/` are all the same folder — comparing raw strings let
    /// any of those spellings walk straight past the checks below.
    static func canonicalForm(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return "/" + parts.joined(separator: "/").lowercased()
    }

    private static let sharedDirsCanonical: Set<String> = Set(sharedDirs.map(canonicalForm))
    private static let sharedHomeDirsCanonical: Set<String> =
        Set(sharedHomeDirs.map { $0.lowercased() })

    static func isSafeDeletionTarget(_ path: String, home: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\n"), !path.contains("\0") else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        if components.contains("..") || components.contains(".") { return false }
        guard components.count >= 2 else { return false }

        let canonical = canonicalForm(path)
        if sharedDirsCanonical.contains(canonical) { return false }
        if LeftoverPaths.isSIPProtected(path) { return false }

        let homeCanonical = canonicalForm(home)
        if canonical == homeCanonical { return false }
        if canonical.hasPrefix(homeCanonical + "/") {
            let relative = String(canonical.dropFirst(homeCanonical.count + 1))
            if sharedHomeDirsCanonical.contains(relative) { return false }
        }
        return true
    }
}

enum UninstallScript {

    /// Root script that removes `paths` (each already vetted by `UninstallSafety`), stops launch
    /// daemons first so they cannot respawn, optionally forgets package receipts, and reports
    /// exactly which paths could not be removed as `FAILED:<path>` lines.
    static func adminScript(paths: [String], daemonLabels: [String], pkgIDs: [String]) -> [String] {
        let q = LaunchctlScripts.q
        var lines = ["#!/bin/bash", ""]

        if !daemonLabels.isEmpty {
            lines.append("# Stop launch daemons BEFORE deleting their plists (prevents respawn)")
            for label in daemonLabels {
                lines.append("launchctl bootout system/\(q(label)) 2>/dev/null")
                lines.append("launchctl remove \(q(label)) 2>/dev/null")
            }
            lines.append("")
        }

        for path in paths {
            let p = q(path)
            lines += [
                "if [ -e \(p) ] || [ -L \(p) ]; then",
                "  chflags -R nouchg \(p) 2>/dev/null",
                "  chmod -RN \(p) 2>/dev/null",
                "  xattr -cr \(p) 2>/dev/null",
                "  rm -rf \(p) 2>/dev/null",
                "  if [ -e \(p) ] || [ -L \(p) ]; then printf 'FAILED:%s\\n' \(p); fi",
                "fi",
            ]
        }

        if !pkgIDs.isEmpty {
            lines.append("")
            for id in pkgIDs { lines.append("pkgutil --forget \(q(id)) >/dev/null 2>&1") }
        }

        lines += ["", "exit 0"]
        return lines
    }

    static func parseFailures(_ output: String) -> [String] {
        // AppleScript's `do shell script` converts "\n" in the result to "\r" (classic Mac line
        // endings), so accept every newline flavour.
        output.components(separatedBy: CharacterSet.newlines)
            .filter { $0.hasPrefix("FAILED:") }
            .map { String($0.dropFirst("FAILED:".count)) }
            .filter { !$0.isEmpty }
    }
}
