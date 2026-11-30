import Foundation

// MARK: — Wire types (what the model is asked to return)

/// Decodes an array element without failing the whole array when one element is malformed
/// (a truncated or sloppy item used to throw away *every* override).
private struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

struct AIOverride: Codable {
    let path:       String
    let safety:     String
    let category:   String
    let reason:     String
    let include:    Bool?    // optional — default true if missing
    let confidence: Int?     // 0-100, nil = keep rule engine score
}

struct AIExtraPath: Codable {
    let path:     String
    let safety:   String
    let category: String
    let reason:   String
    let sizeMB:   Double
}

struct AICleanupResponse: Decodable {
    let overrides:  [AIOverride]
    let extraPaths: [AIExtraPath]
    let summary:    String?

    private enum CodingKeys: String, CodingKey { case overrides, extraPaths, summary }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        overrides  = ((try? c.decode([Lossy<AIOverride>].self, forKey: .overrides)) ?? []).compactMap { $0.value }
        extraPaths = ((try? c.decode([Lossy<AIExtraPath>].self, forKey: .extraPaths)) ?? []).compactMap { $0.value }
        summary    = try? c.decode(String.self, forKey: .summary)
    }

    init(overrides: [AIOverride], extraPaths: [AIExtraPath], summary: String? = nil) {
        self.overrides = overrides
        self.extraPaths = extraPaths
        self.summary = summary
    }
}

// MARK: — Parsing the model's text

enum CleanupAIParsing {

    /// Strips ``` fences and any prose around the JSON object.
    static func extractJSON(from text: String) -> String? {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            var lines = cleaned.components(separatedBy: "\n")
            lines.removeFirst()
            if lines.last?.trimmingCharacters(in: .whitespaces) == "```" { lines.removeLast() }
            cleaned = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let start = cleaned.firstIndex(of: "{") else { return nil }
        return String(cleaned[start...])
    }

    /// Best-effort candidates for a response that was cut off mid-way (token limit), best first:
    ///   [0]   close whatever is open (string-aware, correct closing order)
    ///   [1…]  cut back to just before an earlier comma and close from there, so a response truncated
    ///         in the middle of a key or value still yields all the *complete* elements before it.
    /// The old repair only counted brackets, which broke on "}" inside strings and could not recover
    /// from a dangling key at all (the whole reply was discarded).
    static func repairCandidates(_ text: String) -> [String] {
        var stack: [Character] = []
        var inString = false
        var escaped = false
        var cuts: [(index: String.Index, closers: [Character])] = []

        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else {
                switch ch {
                case "\"": inString = true
                case "{":  stack.append("}")
                case "[":  stack.append("]")
                case "}", "]": if stack.last == ch { stack.removeLast() }
                case ",":  cuts.append((i, stack))
                default: break
                }
            }
            i = text.index(after: i)
        }

        var full = text
        if inString { full += "\"" }
        full = full.trimmingCharacters(in: .whitespacesAndNewlines)
        while full.hasSuffix(",") || full.hasSuffix(":") { full.removeLast() }
        for closer in stack.reversed() { full.append(closer) }

        var candidates = [full]
        for cut in cuts.reversed().prefix(60) {
            candidates.append(String(text[..<cut.index]) + String(cut.closers.reversed()))
        }
        return candidates
    }

    static func repairTruncatedJSON(_ text: String) -> String { repairCandidates(text)[0] }

    static func parse(_ text: String) -> AICleanupResponse? {
        guard let json = extractJSON(from: text) else { return nil }
        for candidate in [json] + repairCandidates(json) {
            if let data = candidate.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(AICleanupResponse.self, from: data) {
                return decoded
            }
        }
        return nil
    }
}

// MARK: — Merging AI feedback into the rule engine's results

enum CleanupAIMerge {

    /// The AI is an *advisor*, never an authority:
    ///   • it may DROP a suggestion, or make it MORE cautious
    ///   • it can never raise a suggestion's safety level or confidence
    ///   • extra paths it proposes are never "safe" (so never auto-staged or permanently deletable),
    ///     must exist, and must pass the same safety gate as every other deletion
    /// Without these clamps a model reply — or text injected through a crafted file name that ends
    /// up in the prompt — could label anything "safe" with confidence 100 and unlock *Permanent Delete*.
    static func merge(items: [CleanupItem],
                      response: AICleanupResponse,
                      home: String,
                      fileExists: (String) -> Bool,
                      sizeOf: (URL) -> Int64) -> [CleanupItem] {

        var overrideMap: [String: AIOverride] = [:]
        for o in response.overrides { overrideMap[expand(o.path, home: home)] = o }

        var result: [CleanupItem] = items.compactMap { item in
            guard let o = overrideMap[item.url.path] else { return item }
            if o.include == false { return nil }

            let safety     = max(item.safety, parseSafety(o.safety))            // more cautious wins
            let confidence = clampConfidence(rule: item.confidence, ai: o.confidence, safety: safety)
            return CleanupItem(
                url:              item.url,
                name:             item.name,
                size:             item.size,
                category:         CleanupCategory(rawValue: o.category) ?? item.category,
                safety:           safety,
                reason:           sanitize(o.reason) + " ✦",
                confidence:       confidence,
                lastAccessedDays: item.lastAccessedDays
            )
        }

        for extra in response.extraPaths.prefix(5) {
            let path = expand(extra.path, home: home)
            let url = URL(fileURLWithPath: path)
            guard UninstallSafety.isSafeDeletionTarget(path, home: home),
                  fileExists(path),
                  !result.contains(where: { $0.url.path == path }) else { continue }

            let realSize = sizeOf(url)                       // Claude estimates; we verify
            guard realSize > 1_048_576 else { continue }

            result.append(CleanupItem(
                url:              url,
                name:             url.lastPathComponent,
                size:             realSize,
                category:         CleanupCategory(rawValue: extra.category) ?? .unknown,
                safety:           max(.caution, parseSafety(extra.safety)),     // never .safe
                reason:           sanitize(extra.reason) + " ✦",
                confidence:       50,
                lastAccessedDays: nil
            ))
        }

        return result.sorted {
            if $0.safety != $1.safety { return $0.safety < $1.safety }
            return $0.size > $1.size
        }
    }

    static func clampConfidence(rule: Int, ai: Int?, safety: SafetyLevel) -> Int {
        var value = min(rule, ai ?? rule)
        if safety == .review  { value = min(value, 60) }
        if safety == .caution { value = min(value, 79) }
        return max(0, min(100, value))
    }

    static func parseSafety(_ string: String) -> SafetyLevel {
        switch string.lowercased() {
        case "safe":   return .safe
        case "review": return .review
        default:       return .caution          // unknown text is treated as cautious, not safe
        }
    }

    /// `~/x` → `/Users/me/x`, so the prompt never has to contain the user's account name.
    static func expand(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + String(path.dropFirst(1)) }
        return path
    }

    static func collapse(_ path: String, home: String) -> String {
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + String(path.dropFirst(home.count)) }
        return path
    }

    /// Model text is shown in the UI: drop control characters and cap the length.
    static func sanitize(_ text: String) -> String {
        let filtered = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let s = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.count > 160 ? String(s.prefix(160)) + "…" : s
    }
}
