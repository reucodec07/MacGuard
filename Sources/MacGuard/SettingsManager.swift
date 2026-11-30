import Foundation
import Combine

class SettingsManager: ObservableObject {
    static let shared = SettingsManager()

    private let defaults = UserDefaults.standard
    private let keychain = KeychainItem(service: "MacGuard", account: "anthropic-key")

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

    // Window behaviour
    /// Open the main window when MacGuard starts. (Skipped automatically when it was started at login.)
    @Published var openWindowAtLaunch: Bool {
        didSet { defaults.set(openWindowAtLaunch, forKey: "openWindowAtLaunch") }
    }

    // MARK: AI key
    //
    // The Keychain is no longer touched when the app launches (an ad-hoc-signed rebuild makes macOS
    // show an access prompt for the stored item, and that used to appear before any window did).
    // It is read the first time the key is actually needed, and writes are debounced instead of
    // happening on every keystroke.

    @Published var saveApiKey: Bool {
        didSet {
            defaults.set(saveApiKey, forKey: "saveApiKey")
            if saveApiKey { scheduleKeySave(after: 0) } else { removeStoredKey() }
        }
    }

    @Published var anthropicApiKey: String {
        didSet {
            guard !isLoadingKey, saveApiKey else { return }
            scheduleKeySave(after: 0.8)
        }
    }

    /// Shown under the key field when the Keychain refused to read or write.
    @Published var keychainMessage: String?

    private var keyLoaded = false
    private var isLoadingKey = false
    private var pendingKeySave: DispatchWorkItem?

    private init() {
        autoKillEnabled      = defaults.bool(forKey: "autoKillEnabled")
        autoKillThreshold    = defaults.object(forKey: "autoKillThreshold")  as? Double ?? 80.0
        notificationsEnabled = defaults.bool(forKey: "notificationsEnabled")
        cpuAlertThreshold    = defaults.object(forKey: "cpuAlertThreshold")  as? Double ?? 80.0
        ramAlertThreshold    = defaults.object(forKey: "ramAlertThreshold")  as? Double ?? 500.0
        let raw              = defaults.string(forKey: "sortMode") ?? SortMode.cpu.rawValue
        sortMode             = SortMode(rawValue: raw) ?? .cpu
        openWindowAtLaunch   = defaults.object(forKey: "openWindowAtLaunch") as? Bool ?? true
        saveApiKey           = defaults.object(forKey: "saveApiKey") as? Bool ?? true
        anthropicApiKey      = ""

        // Remove the old insecure default if it exists
        if defaults.string(forKey: "anthropicApiKey") != nil {
            defaults.removeObject(forKey: "anthropicApiKey")
        }
    }

    /// Reads the stored key from the Keychain (once). Call before showing or using the key.
    func loadAPIKeyIfNeeded() {
        guard !keyLoaded else { return }
        keyLoaded = true

        guard saveApiKey else {
            try? keychain.deleteItem()      // "don't remember" must also mean "don't keep an old copy"
            return
        }
        do {
            if let stored = try keychain.readItem(), !stored.isEmpty {
                isLoadingKey = true
                anthropicApiKey = stored
                isLoadingKey = false
            }
            keychainMessage = nil
        } catch {
            keychainMessage = "\(error.localizedDescription). You can still paste a key; it will be kept for this session."
        }
    }

    /// The key to send with a request (loads it from the Keychain on first use).
    func apiKeyForUse() -> String {
        loadAPIKeyIfNeeded()
        return anthropicApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Writes any debounced key change immediately (called when the app quits).
    func flushPendingKeySave() {
        guard let pending = pendingKeySave, !pending.isCancelled else { return }
        pending.cancel()
        pendingKeySave = nil
        persistKey()
    }

    private func scheduleKeySave(after delay: TimeInterval) {
        guard keyLoaded || !anthropicApiKey.isEmpty else { return }   // never overwrite an unread stored key with ""
        pendingKeySave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingKeySave = nil
            self?.persistKey()
        }
        pendingKeySave = work
        if delay <= 0 { DispatchQueue.main.async(execute: work) }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) }
    }

    private func persistKey() {
        let key = anthropicApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if key.isEmpty { try keychain.deleteItem() } else { try keychain.saveItem(key) }
            keychainMessage = nil
        } catch {
            keychainMessage = "\(error.localizedDescription). The key is kept for this session only."
        }
    }

    private func removeStoredKey() {
        pendingKeySave?.cancel()
        pendingKeySave = nil
        do { try keychain.deleteItem(); keychainMessage = nil }
        catch { keychainMessage = error.localizedDescription }
    }
}
