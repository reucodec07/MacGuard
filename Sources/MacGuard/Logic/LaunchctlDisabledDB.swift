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
    static func disabledLabels(from output: String) -> Set<String> {
        var disabled = Set<String>()
        for rawLine in output.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("\""), let arrow = line.range(of: "=>") else { continue }

            let quoted = line[line.startIndex..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
            guard quoted.count >= 2, quoted.hasSuffix("\"") else { continue }
            let label = String(quoted.dropFirst().dropLast())
            guard !label.isEmpty else { continue }

            let value = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
            if value == "disabled" || value == "true" { disabled.insert(label) }
        }
        return disabled
    }
}
