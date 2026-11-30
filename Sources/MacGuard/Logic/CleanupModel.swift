import Foundation

enum ByteFormat {
    static func string(_ bytes: Int64) -> String {
        if bytes <= 0            { return "—" }
        if bytes < 1_024         { return "\(bytes) B" }
        if bytes < 1_048_576     { return String(format: "%.1f KB", Double(bytes)/1_024) }
        if bytes < 1_073_741_824 { return String(format: "%.1f MB", Double(bytes)/1_048_576) }
        return String(format: "%.2f GB", Double(bytes)/1_073_741_824)
    }
}

// MARK: — Safety classification

enum CleanupCategory: String, CaseIterable {
    case cache       = "Cache"
    case log         = "Log"
    case temp        = "Temporary"
    case download    = "Download"
    case largeMedia  = "Large Media"
    case appData     = "App Data"
    case userFile    = "User File"
    case developer   = "Developer"
    case cookies     = "Cookies"
    case backup      = "Backups"
    case unknown     = "Other"
}

enum SafetyLevel: Int, Comparable {
    case safe     = 0   // caches, logs, temp — regenerated automatically
    case caution  = 1   // downloads, large files — user created but may be wanted
    case review   = 2   // app data, preferences — could break things

    static func < (l: SafetyLevel, r: SafetyLevel) -> Bool { l.rawValue < r.rawValue }

    var label: String {
        switch self {
        case .safe:    return "Safe to remove"
        case .caution: return "Review first"
        case .review:  return "Be careful"
        }
    }

    var icon: String {
        switch self {
        case .safe:    return "checkmark.shield.fill"
        case .caution: return "exclamationmark.triangle.fill"
        case .review:  return "xmark.shield.fill"
        }
    }

    var color: String {   // returned as string so View layer picks the Color
        switch self {
        case .safe:    return "green"
        case .caution: return "orange"
        case .review:  return "red"
        }
    }
}

// MARK: — Classified disk item

struct CleanupItem: Identifiable, Hashable {
    let id              = UUID()
    let url:              URL
    let name:             String
    let size:             Int64
    let category:         CleanupCategory
    let safety:           SafetyLevel
    let reason:           String
    let confidence:       Int       // 0–100: certainty this is safe to delete
    let lastAccessedDays: Int?      // nil = unknown, 0 = today, 730 = 2 years ago

    var sizeLabel: String { ByteFormat.string(size) }

    // Only safe + confidence ≥ 90 items are offered for permanent delete
    var canPermanentlyDelete: Bool {
        safety == .safe && confidence >= 90
    }

    var confidenceLabel: String {
        switch confidence {
        case 90...100: return "High confidence"
        case 70...89:  return "Moderate"
        case 50...69:  return "Low confidence"
        default:       return "Uncertain"
        }
    }

    var lastAccessedLabel: String {
        guard let days = lastAccessedDays else { return "Unknown" }
        switch days {
        case 0:        return "Today"
        case 1:        return "Yesterday"
        case 2...6:    return "\(days) days ago"
        case 7...29:   return "\(days / 7) week\(days / 7 == 1 ? "" : "s") ago"
        case 30...364: return "\(days / 30) month\(days / 30 == 1 ? "" : "s") ago"
        default:       return "\(days / 365) year\(days / 365 == 1 ? "" : "s") ago"
        }
    }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (l: CleanupItem, r: CleanupItem) -> Bool { l.id == r.id }
}
