import Foundation

/// Builds the root shell scripts used to manage LaunchDaemons.
///
/// Every script ends in `exit $FAIL`, so a failed `launchctl` call is reported to the UI as a failure.
/// (Before, scripts ended in `echo OK` / `rm -f`, so failures were reported as success.)
enum LaunchctlScripts {

    /// Single-quote a value for bash.
    static func q(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    struct Daemon: Equatable {
        let label: String
        let plistPath: String?
    }

    static func disable(_ daemons: [Daemon]) -> [String] {
        var lines = ["#!/bin/bash", "FAIL=0"]
        for d in daemons {
            lines.append("launchctl bootout system/\(q(d.label)) 2>/dev/null")
            // `disable` persists across reboots and is what actually keeps it from coming back.
            lines.append("launchctl disable system/\(q(d.label)) || FAIL=1")
        }
        lines.append("exit $FAIL")
        return lines
    }

    static func enable(_ daemons: [Daemon]) -> [String] {
        var lines = ["#!/bin/bash", "FAIL=0"]
        for d in daemons {
            lines.append("launchctl enable system/\(q(d.label)) || FAIL=1")
            if let plist = d.plistPath {
                // Already-loaded is fine: succeed if bootstrap works OR the service is present.
                lines.append("launchctl bootstrap system \(q(plist)) 2>/dev/null || launchctl print system/\(q(d.label)) >/dev/null 2>&1 || FAIL=1")
            }
        }
        lines.append("exit $FAIL")
        return lines
    }

    static func remove(_ daemons: [Daemon]) -> [String] {
        var lines = ["#!/bin/bash", "FAIL=0"]
        for d in daemons {
            lines.append("launchctl bootout system/\(q(d.label)) 2>/dev/null")
            lines.append("launchctl disable system/\(q(d.label)) 2>/dev/null")
            if let plist = d.plistPath {
                lines.append("rm -f \(q(plist))")
                lines.append("[ ! -e \(q(plist)) ] || FAIL=1")
            }
        }
        lines.append("exit $FAIL")
        return lines
    }
}
