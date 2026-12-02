import Foundation

/// Parses `launchctl print-disabled <domain>`:
///
///     disabled services = {
///         "com.apple.example" => disabled
///         "com.foo.bar" => enabled
///     }
///
/// (older macOS prints `=> true` / `=> false`). This override database is what `launchctl
/// disable/enable` — the commands MacGuard's toggles run — actually change. The BTM disposition
/// tracks *user approval*, so after a disable it could keep claiming the item is enabled.
enum LaunchctlDisabledDB {

    struct Overrides: Equatable {
        var disabled = Set<String>()
        var enabled  = Set<String>()
        /// False when the command failed or printed nothing recognisable — in which case "not listed" says
        /// nothing about a label and callers must not treat it as "enabled".
        var readable = false
    }

    static func disabledLabels(from output: String) -> Set<String> { parse(output).disabled }

    static func isReadable(_ output: String) -> Bool { parse(output).readable }

    static func parse(_ output: String) -> Overrides {
        var result = Overrides()
        for rawLine in output.components(separatedBy: CharacterSet.newlines) {
            if rawLine.lowercased().contains("services = {") { result.readable = true }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("\""), let arrow = line.range(of: "=>") else { continue }

            let quoted = line[line.startIndex..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
            guard quoted.count >= 2, quoted.hasSuffix("\"") else { continue }
            let label = String(quoted.dropFirst().dropLast())
            guard !label.isEmpty else { continue }

            let value = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
            if value == "disabled" || value == "true" { result.disabled.insert(label) }
            else if value == "enabled" || value == "false" { result.enabled.insert(label) }
        }
        return result
    }
}
