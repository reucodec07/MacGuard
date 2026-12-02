import Foundation
import UserNotifications

/// By default macOS does not show a banner while the posting app is frontmost — and MacGuard is
/// frontmost whenever its window is open — so alerts silently vanished. This delegate opts in.
private final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

class NotificationManager: ObservableObject {
    static let shared = NotificationManager()

    private let presenter = NotificationPresenter()

    /// True when macOS refused (or the user previously denied) notifications for MacGuard, so Settings can
    /// explain *why* the "Enable alerts" switch snapped back off instead of failing silently.
    @Published var permissionDenied = false

    /// Notifications need a real app bundle (a bare `swift run` binary has no bundle identifier and
    /// UNUserNotificationCenter would crash). `scripts/build_app.sh` produces one.
    var isAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    // Lazily resolved — never touched until app is fully launched
    private var center: UNUserNotificationCenter? {
        guard isAvailable else { return nil }
        let c = UNUserNotificationCenter.current()
        if c.delegate == nil { c.delegate = presenter }
        return c
    }

    private var lastNotified: [String: Date] = [:]
    // Per process and kind. 30 s meant a browser sitting above the RAM threshold re-notified every
    // half minute for as long as it ran.
    private let cooldown: TimeInterval = 600.0
    private init() {}

    func requestPermission() {
        guard let c = center else {
            DispatchQueue.main.async { SettingsManager.shared.notificationsEnabled = false }
            return
        }
        c.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async {
                SettingsManager.shared.notificationsEnabled = granted
                self.permissionDenied = !granted
            }
        }
    }

    /// Posts an immediate sample alert (ignores the cooldown) so the user can see that notifications work.
    func sendTestNotification() {
        guard let c = center else { return }
        let content      = UNMutableNotificationContent()
        content.title    = "MacGuard alerts are working"
        content.body     = "You'll see a notice like this when a process uses too much CPU or memory."
        content.sound    = .default
        c.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { _ in }
    }

    func checkPermission() {
        guard let c = center else { return }
        c.getNotificationSettings { settings in
            DispatchQueue.main.async {
                if settings.authorizationStatus != .authorized {
                    SettingsManager.shared.notificationsEnabled = false
                }
                self.permissionDenied = settings.authorizationStatus == .denied
            }
        }
    }

    func checkProcess(_ process: AppProcess) {
        let settings = SettingsManager.shared
        guard settings.notificationsEnabled else { return }
        if process.cpuPercent > settings.cpuAlertThreshold {
            fire(id: "cpu-\(process.pid)",
                 title: "⚠️ High CPU — \(process.name)",
                 body: "\(process.name) is using \(String(format: "%.1f", process.cpuPercent))% CPU",
                 subtitle: "PID \(process.pid)")
        }
        if process.memoryMB > settings.ramAlertThreshold {
            fire(id: "ram-\(process.pid)",
                 title: "🧠 High Memory — \(process.name)",
                 body: "\(process.name) is using \(String(format: "%.0f MB", process.memoryMB)) RAM",
                 subtitle: "PID \(process.pid)")
        }
    }

    private func fire(id: String, title: String, body: String, subtitle: String) {
        guard let c = center else { return }
        if let last = lastNotified[id],
           Date().timeIntervalSince(last) < cooldown { return }
        // Keys include the PID, so without pruning this dictionary grew for as long as the app ran.
        if lastNotified.count > 200 {
            let now = Date()
            lastNotified = lastNotified.filter { now.timeIntervalSince($0.value) < cooldown }
        }
        lastNotified[id] = Date()
        let content      = UNMutableNotificationContent()
        content.title    = title
        content.body     = body
        content.subtitle = subtitle
        content.sound    = .default
        c.add(UNNotificationRequest(identifier: UUID().uuidString,
                                    content: content, trigger: nil)) { _ in }
    }

    func notifyAutoKill(processName: String, cpu: Double) {
        fire(id: "autokill-\(processName)",
             title: "🛑 Process Terminated",
             body: "\(processName) was closed for using \(Int(cpu))% CPU consistently.",
             subtitle: "MacGuard Auto-Kill")
    }

    func clearAll() {
        guard let c = center else { return }
        c.removeAllDeliveredNotifications()
        c.removeAllPendingNotificationRequests()
        lastNotified.removeAll()
    }
}
