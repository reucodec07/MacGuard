import Foundation

// MARK: — `sfltool dumpbtm` parsing (Background Task Management)
//
// Foundation-only so it can be unit-tested anywhere. Handles the real macOS layout
//
//      #1:
//                     UUID: 6D7B…
//                     Name: Dropbox
//           Developer Name: Dropbox, Inc.
//          Team Identifier: G7HH3F8CAK
//                     Type: login item (0x4)
//              Disposition: [enabled, allowed, visible, notified] (0xb)
//               Identifier: 2.com.getdropbox.dropbox
//                      URL: Contents/Library/LoginItems/x.app/ (relative to file:///Applications/Dropbox.app/)
//
// as well as the simplified "Entry[n]" / lower-case layout older versions of MacGuard were tested with.

enum LoginItemKind: Equatable {
    case launchDaemon, launchAgent, loginItem, backgroundItem, unknown
}

struct BTMEntry: Equatable {
    var name = ""
    var identifier = ""          // as printed (may carry an "N." prefix)
    var url = ""
    var type = ""
    var developerName = ""
    var teamID = ""
    var disposition = 0
    var executablePath = ""

    var cleanIdentifier: String { BTMParser.stripIdentifierPrefix(identifier) }
    var resolvedPath: String { BTMParser.resolvedPath(fromURL: url) }
    var hasContent: Bool { !identifier.isEmpty || !url.isEmpty }

    /// "developer (0x20)" rows only group a team's items; they are not startup items themselves.
    var isDeveloperHeader: Bool { type.lowercased().hasPrefix("developer") }
}

enum BTMParser {

    static func parse(_ output: String) -> [BTMEntry] {
        var entries: [BTMEntry] = []
        var current = BTMEntry()
        var sawField = false

        func flush() {
            if sawField && current.hasContent { entries.append(current) }
            current = BTMEntry()
            sawField = false
        }

        for rawLine in output.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { flush(); continue }
            if isEntryStart(line) { flush(); continue }
            guard let colon = line.firstIndex(of: ":") else { continue }

            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)

            switch key {
            case "name":                                   current.name = value; sawField = true
            case "identifier":                             current.identifier = value; sawField = true
            case "url":                                    current.url = value; sawField = true
            case "type":                                   current.type = value; sawField = true
            case "developer name":                         current.developerName = value; sawField = true
            case "team identifier", "developer id":        current.teamID = value; sawField = true
            case "executable path":                        current.executablePath = value; sawField = true
            case "disposition":                            current.disposition = parseDisposition(value); sawField = true
            default: break
            }
        }
        flush()
        return entries
    }

    private static func isEntryStart(_ line: String) -> Bool {
        let lower = line.lowercased()
        if lower.hasPrefix("entry[") { return true }
        // "#12:" with nothing after the colon (nested "#0: 4.com.foo" lines are *not* entry starts)
        if lower.hasPrefix("#") && lower.hasSuffix(":") {
            let digits = lower.dropFirst().dropLast()
            return !digits.isEmpty && digits.allSatisfy { $0.isNumber }
        }
        return false
    }

    /// Prefers the hex mask ("(0xb)" or a bare "0x11"); falls back to the words in the list.
    static func parseDisposition(_ value: String) -> Int {
        if let range = value.range(of: "0x[0-9a-fA-F]+", options: .regularExpression),
           let mask = Int(value[range].dropFirst(2), radix: 16) {
            return mask
        }
        let lower = value.lowercased()
        var mask = 0
        if lower.contains("enabled")  && !lower.contains("not enabled")  && !lower.contains("disabled") { mask |= 0x1 }
        if lower.contains("allowed")  && !lower.contains("not allowed")  { mask |= 0x2 }
        if lower.contains("visible")  && !lower.contains("not visible")  { mask |= 0x4 }
        if lower.contains("notified") && !lower.contains("not notified") { mask |= 0x8 }
        return mask
    }

    /// "2.com.foo.bar" → "com.foo.bar". Only strips a purely numeric first segment, and only when a
    /// real identifier remains.
    static func stripIdentifierPrefix(_ identifier: String) -> String {
        guard let dot = identifier.firstIndex(of: ".") else { return identifier }
        let head = identifier[identifier.startIndex..<dot]
        let tail = identifier[identifier.index(after: dot)...]
        if !head.isEmpty, head.allSatisfy({ $0.isNumber }), tail.contains(".") { return String(tail) }
        return identifier
    }

    /// Turns a BTM `URL:` value into a filesystem path.
    ///   file:///Library/LaunchDaemons/x.plist                        → /Library/LaunchDaemons/x.plist
    ///   Contents/Library/LoginItems/H.app/ (relative to file:///Applications/A.app/)
    ///                                                                → /Applications/A.app/Contents/Library/LoginItems/H.app
    static func resolvedPath(fromURL raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return "" }

        var base = ""
        if let marker = text.range(of: "(relative to", options: .caseInsensitive) {
            var baseText = String(text[marker.upperBound...])
            if let close = baseText.lastIndex(of: ")") { baseText = String(baseText[..<close]) }
            base = fileSystemPath(baseText.trimmingCharacters(in: .whitespaces))
            text = String(text[..<marker.lowerBound]).trimmingCharacters(in: .whitespaces)
        }

        let relative = fileSystemPath(text)
        guard !base.isEmpty else { return relative }
        let joined = (base as NSString).appendingPathComponent(relative)
        return (joined as NSString).standardizingPath
    }

    private static func fileSystemPath(_ text: String) -> String {
        var t = text
        if t.hasPrefix("file://") { t = String(t.dropFirst("file://".count)) }
        t = t.removingPercentEncoding ?? t
        while t.count > 1 && t.hasSuffix("/") { t.removeLast() }
        return t
    }

    static func kind(urlPath: String, btmType: String) -> LoginItemKind {
        if urlPath.contains("/LaunchDaemons/") { return .launchDaemon }
        if urlPath.contains("/LaunchAgents/")  { return .launchAgent }
        let t = btmType.lowercased()
        if t.contains("daemon") { return .launchDaemon }
        if t.contains("agent")  { return .launchAgent }
        // Real values look like "app (0x2)" / "login item (0x4)" — the old exact-match on "app" never hit.
        if t == "app" || t.hasPrefix("app ") || t.hasPrefix("app(")
            || t.contains("login item") || t.contains("loginitem") || t.contains("login-item") { return .loginItem }
        if t.contains("background") { return .backgroundItem }
        return .unknown
    }
}
