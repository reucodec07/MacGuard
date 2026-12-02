import Foundation

/// The rule engine behind Smart Cleanup — pure functions so every rule is unit-tested.
enum CleanupRules {

    struct Classification: Equatable {
        let category: CleanupCategory
        let safety: SafetyLevel
        let reason: String
    }

    /// `tmp`, `temp`, `tmp.123`, `temp-files`, `x.tmp` — but NOT "templates", "tempest", "Temporary Items".
    /// (The old rule was `name.hasPrefix("tmp") || name.hasPrefix("temp")`, which auto-staged any folder
    /// whose name merely *started* with those letters.)
    static func isTempName(_ lowerName: String) -> Bool {
        if lowerName.hasSuffix(".tmp") { return true }
        if lowerName == "tmp" || lowerName == "temp" { return true }
        for prefix in ["tmp", "temp"] {
            for delimiter in [".", "-", "_"] where lowerName.hasPrefix(prefix + delimiter) { return true }
        }
        return false
    }

    static func classify(path: String, lowerName name: String, ext: String, size: Int64,
                         sizeLabel: String, home: String) -> Classification? {

        // ── Cache paths ─────────────────────────────────────
        // Generic "Cache"/"Caches" folders only count inside a Library — a folder the user happens to
        // call "Cache" under Documents or Pictures is their data, not junk.
        let cachePaths = [
            "/Library/Caches/",
            "/tmp/", "/private/tmp/",
            "/.gradle/caches/", "/.npm/", "/.yarn/cache", "/node_modules/", "/.cache/",
        ]
        let insideLibrary = path.contains("/Library/")
        let genericCache = insideLibrary && (path.contains("/Caches/") || path.contains("/Cache/"))
        if cachePaths.contains(where: { path.contains($0) }) || genericCache
            || name.hasSuffix(".cache") || name == ".ds_store" || name == "node_modules" {
            return Classification(category: .cache, safety: .safe,
                                  reason: "Cache — regenerated automatically on next app launch")
        }

        // ── Log files ────────────────────────────────────────
        // Same scoping for "Logs": only inside a Library (or an actual .log file).
        if (insideLibrary && path.contains("/Logs/")) || ext == "log" || name.hasSuffix(".log") {
            return Classification(category: .log, safety: .safe,
                                  reason: "Log file — apps recreate these automatically")
        }

        // ── Temp files ───────────────────────────────────────
        if ext == "tmp" || isTempName(name) {
            return Classification(category: .temp, safety: .safe,
                                  reason: "Temporary file — no longer needed")
        }

        // ── Large downloads ──────────────────────────────────
        if path.hasPrefix("\(home)/Downloads") && size > 10_000_000 {
            return Classification(category: .download, safety: .caution,
                                  reason: "Large download — check you no longer need this")
        }

        // ── Large media / archives ────────────────────────────
        let mediaExts: Set<String> = ["mov","mp4","avi","mkv","m4v","dmg","iso","zip","tar","gz"]
        if mediaExts.contains(ext) && size > 100_000_000 {
            return Classification(category: .largeMedia, safety: .caution,
                                  reason: "Large \(ext.uppercased()) (\(sizeLabel)) — verify you have another copy")
        }

        // ── App data ─────────────────────────────────────────
        if path.contains("/Application Support/") && size > 50_000_000 {
            return Classification(category: .appData, safety: .review,
                                  reason: "App data — may contain saved state or settings")
        }

        // ── Very large unknowns ───────────────────────────────
        if size > 524_288_000 {
            return Classification(category: .unknown, safety: .caution,
                                  reason: "Very large item (\(sizeLabel)) — worth reviewing")
        }
        return nil
    }

    // MARK: Confidence
    //
    // Confidence = how certain we are this item is safe to permanently delete (0–100).
    // Path certainty is worth up to 60 and recency up to 30, so a cache untouched for 2+ years can
    // reach exactly 90 — the bar for "Permanent Delete". (Before, the maxima were 50 + 30 = 80, so the
    // rule engine could *never* reach 90 and the only route to permanent deletion was a number
    // supplied by the AI.)
    static func confidence(path: String, lowerName name: String, ext: String,
                           category: CleanupCategory, safety: SafetyLevel,
                           lastAccessedDays: Int?, containerIsRunning: Bool) -> Int {
        var score = 0

        switch category {
        case .cache:
            if path.contains("/Library/Caches/") { score += 60 }
            else if path.contains("/Caches/") || path.contains("/Cache/") { score += 55 }
            else if path.contains("node_modules") || path.contains(".gradle") { score += 52 }
            else { score += 45 }
        case .log:
            score += path.contains("/Library/Logs/") ? 58 : 50
        case .temp:
            score += (ext == "tmp" || path.contains("/tmp/")) ? 60 : 48
        case .download:   score += 30
        case .largeMedia: score += 20
        case .appData:    score += 10
        case .userFile:   score += 15
        case .developer:  score += path.contains("DerivedData") || path.contains("_cacache") ? 58 : 45
        case .cookies:    score += 20
        case .backup:     score += 5
        case .unknown:    score += 10
        }

        if let days = lastAccessedDays {
            switch days {
            case 730...:    score += 30
            case 365..<730: score += 25
            case 180..<365: score += 18
            case 90..<180:  score += 10
            case 30..<90:   score += 5
            case 7..<30:    score += 2
            default:        score += 0
            }
        } else {
            score += 10
        }

        let riskyPatterns = [
            "backup", "archive", "final", "important", "original",
            "project", "invoice", "receipt", "passport", "contract",
            "license", "certificate", "private", "secret", "password"
        ]
        if riskyPatterns.contains(where: { name.contains($0) }) { score -= 20 }

        if safety == .review  { score = min(score, 60) }
        if safety == .caution { score = min(score, 79) }
        if containerIsRunning { score = min(score, 45) }

        return max(0, min(100, score))
    }
}
