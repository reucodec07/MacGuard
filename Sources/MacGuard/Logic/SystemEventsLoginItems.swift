import Foundation

// MARK: — "Open at Login" apps, via System Events
//
// Apps in System Settings ▸ General ▸ Login Items ▸ "Open at Login" are not launchd plists, and the
// Background Task Management dump that would list them is not always readable. System Events can always
// list (and remove) them, so that is the second source. Foundation-only so the parsing is testable anywhere.

enum SystemEventsLoginItems {

    struct Entry: Equatable {
        let name: String
        let path: String        // "" when System Events could not tell
        let hidden: Bool
    }

    /// AppleScript that prints one `name<TAB>path<TAB>hidden` line per login item.
    static let listScript = """
    set out to ""
    tell application "System Events"
        repeat with li in every login item
            set p to ""
            try
                set p to path of li
            end try
            set h to "false"
            try
                set h to (hidden of li) as text
            end try
            set out to out & (name of li) & "\\t" & p & "\\t" & h & linefeed
        end repeat
    end tell
    return out
    """

    /// Quotes `value` as an AppleScript string literal. Backslashes and quotes are escaped; line breaks
    /// (which cannot be part of a real name here) become spaces so they can never end the literal early.
    static func quote(_ value: String) -> String {
        let cleaned = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        return "\"" + cleaned + "\""
    }

    /// AppleScript that removes the login item(s) at `path` (or, if the path is unknown, with that name).
    static func removeScript(name: String, path: String) -> String {
        let predicate = path.isEmpty ? "name is \(quote(name))" : "path is \(quote(path))"
        return "tell application \"System Events\" to delete (every login item whose \(predicate))"
    }

    /// `osascript` prints the returned text; accept every kind of line ending (AppleScript text often
    /// carries classic `\r`).
    static func parse(_ output: String) -> [Entry] {
        var seen = Set<String>()
        var entries: [Entry] = []
        for rawLine in output.components(separatedBy: CharacterSet.newlines) {
            if rawLine.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let cols = rawLine.components(separatedBy: "\t")
            let name = cols[0].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name != "missing value" else { continue }
            var path = cols.count > 1 ? cols[1].trimmingCharacters(in: .whitespaces) : ""
            if path == "missing value" { path = "" }
            let hidden = cols.count > 2 && cols[2].trimmingCharacters(in: .whitespaces).lowercased() == "true"
            guard seen.insert(path.isEmpty ? "name:" + name : path).inserted else { continue }
            entries.append(Entry(name: name, path: path, hidden: hidden))
        }
        return entries
    }
}
