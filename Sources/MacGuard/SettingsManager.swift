import Foundation
import Combine

class SettingsManager: ObservableObject {
    static let shared = SettingsManager()

    private let defaults = UserDefaults.standard

    // CPU auto-kill
    @Published var autoKillEnabled: Bool {
        didSet { defaults.set(autoKillEnabled, forKey: "autoKillEnabled") }
    }
    @Published var autoKillThreshold: Double {
        didSet { defaults.set(autoKillThreshold, forKey: "autoKillThreshold") }
    }

    // Notification thresholds
    @Published var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: "notificationsEnabled") }
    }
    @Published var cpuAlertThreshold: Double {
        didSet { defaults.set(cpuAlertThreshold, forKey: "cpuAlertThreshold") }
    }
    @Published var ramAlertThreshold: Double {
        didSet { defaults.set(ramAlertThreshold, forKey: "ramAlertThreshold") }
    }

    // Sort preference
    @Published var sortMode: SortMode {
        didSet { defaults.set(sortMode.rawValue, forKey: "sortMode") }
    }

    // AI
    @Published var saveApiKey: Bool {
        didSet {
            defaults.set(saveApiKey, forKey: "saveApiKey")
            if saveApiKey {
                try? KeychainItem(service: "MacGuard", account: "anthropic-key").saveItem(anthropicApiKey)
            } else {
                try? KeychainItem(service: "MacGuard", account: "anthropic-key").deleteItem()
            }
        }
    }

    @Published var anthropicApiKey: String {
        didSet { 
            if saveApiKey {
                try? KeychainItem(service: "MacGuard", account: "anthropic-key").saveItem(anthropicApiKey)
            }
        }
    }

    private init() {
        autoKillEnabled    = defaults.bool(forKey: "autoKillEnabled")
        autoKillThreshold  = defaults.object(forKey: "autoKillThreshold")  as? Double ?? 80.0
        notificationsEnabled = defaults.bool(forKey: "notificationsEnabled")
        cpuAlertThreshold  = defaults.object(forKey: "cpuAlertThreshold")  as? Double ?? 80.0
        ramAlertThreshold  = defaults.object(forKey: "ramAlertThreshold")  as? Double ?? 500.0
        let raw            = defaults.string(forKey: "sortMode") ?? SortMode.cpu.rawValue
        sortMode           = SortMode(rawValue: raw) ?? .cpu
        
        let shouldSave = defaults.object(forKey: "saveApiKey") as? Bool ?? true
        saveApiKey = shouldSave
        
        if shouldSave {
            anthropicApiKey = (try? KeychainItem(service: "MacGuard", account: "anthropic-key").readItem()) ?? ""
        } else {
            anthropicApiKey = ""
            try? KeychainItem(service: "MacGuard", account: "anthropic-key").deleteItem()
        }
        
        // Remove the old insecure default if it exists
        if defaults.string(forKey: "anthropicApiKey") != nil {
            defaults.removeObject(forKey: "anthropicApiKey")
        }
    }
}
