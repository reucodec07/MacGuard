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
        "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public", "Applications",
    ]

    static func isSafeDeletionTarget(_ path: String, home: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\n"), !path.contains("\0") else { return false }
        // Standardise only to *detect* tricks; the original string is what would be deleted.
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        if components.contains("..") || components.contains(".") { return false }

        var normalized = path
        while normalized.count > 1 && normalized.hasSuffix("/") { normalized.removeLast() }
        if sharedDirs.contains(normalized) { return false }
        if LeftoverPaths.isSIPProtected(normalized + "/") { return false }

        let h = home.hasSuffix("/") && home.count > 1 ? String(home.dropLast()) : home
        if normalized == h { return false }
        if normalized.hasPrefix(h + "/") {
            let relative = String(normalized.dropFirst(h.count + 1))
            if sharedHomeDirs.contains(relative) { return false }
        }
        return components.count >= 2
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
