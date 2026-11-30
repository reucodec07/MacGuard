import Foundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import os.log

private let loginItemsLog = Logger(subsystem: "com.macguard", category: "LoginItems")

// MARK: — Types

enum LoginItemType: String, CaseIterable {
    case launchDaemon    = "LaunchDaemon"
    case launchAgent     = "LaunchAgent"
    case loginItem       = "LoginItem"
    case backgroundItem  = "BackgroundItem"
    case unknown         = "Unknown"

    init(_ kind: LoginItemKind) {
        switch kind {
        case .launchDaemon:   self = .launchDaemon
        case .launchAgent:    self = .launchAgent
        case .loginItem:      self = .loginItem
        case .backgroundItem: self = .backgroundItem
        case .unknown:        self = .unknown
        }
    }

    var displayName: String {
        switch self {
        case .launchDaemon:   return "Launch Daemon"
        case .launchAgent:    return "Launch Agent"
        case .loginItem:      return "Login Item"
        case .backgroundItem: return "Background Item"
        case .unknown:        return "Unknown"
        }
    }
    var icon: String {
        switch self {
        case .launchDaemon:   return "gearshape.2.fill"
        case .launchAgent:    return "gearshape.fill"
        case .loginItem:      return "person.badge.clock.fill"
        case .backgroundItem: return "clock.arrow.2.circlepath"
        case .unknown:        return "questionmark.circle"
        }
    }
    var color: Color {
        switch self {
        case .launchDaemon:   return .red
        case .launchAgent:    return .orange
        case .loginItem:      return .blue
        case .backgroundItem: return .purple
        case .unknown:        return .gray
        }
    }
    // LaunchDaemons run as root — toggling them needs admin
    var requiresAdmin: Bool { self == .launchDaemon }
}

struct LoginItem: Identifiable, Hashable {
    var id: String { identifier }
    let identifier:      String        // bundle ID / launchd label
    let plistURL:        URL?          // path to .plist on disk
    let type:            LoginItemType
    let developerName:   String
    let developerID:     String        // Team ID
    var rawDisposition:  Int           // BTM disposition bitmask
    var associatedApp:   URL?          // resolved .app bundle if found
    var btmName:         String = ""   // "Name:" from the BTM database

    // Disposition bitmask (from sfltool dumpbtm):
    // bit 0 (0x1) = enabled | bit 1 (0x2) = allowed by user
    // bit 2 (0x4) = visible in UI | bit 3 (0x8) = notified
    var isEnabled: Bool { (rawDisposition & 0x1) != 0 }
    var isAllowed: Bool { (rawDisposition & 0x2) != 0 }

    var displayName: String {
        if let app = associatedApp {
            return app.deletingPathExtension().lastPathComponent
        }
        if !btmName.isEmpty { return btmName }
        if !developerName.isEmpty { return developerName }
        // Friendly fallback: capitalise the last meaningful segment of the identifier
        return identifier
            .components(separatedBy: ".")
            .filter { $0.count > 2 }
            .last
            .map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? identifier
    }

    var plistFileName: String {
        plistURL?.lastPathComponent ?? "\(identifier).plist"
    }

    var startupScope: String {
        switch type {
        case .launchDaemon: return "Runs at boot (as root)"
        case .launchAgent:  return "Runs at login (as you)"
        case .loginItem:    return "Opens at login"
        default:            return "Background"
        }
    }

    static func == (l: LoginItem, r: LoginItem) -> Bool { l.identifier == r.identifier }
    func hash(into hasher: inout Hasher) { hasher.combine(identifier) }
}

// MARK: — Directory watching

/// Owns the file-system watchers for the launchd folders and cancels them when released.
/// (Previously the sources lived on the manager and were never cancelled, so every tab switch —
/// which creates a new manager — leaked three file descriptors.)
final class DirectoryWatchers {
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    private let onChange: () -> Void

    var count: Int { sources.count }

    init(paths: [String], onChange: @escaping () -> Void) {
        self.onChange = onChange
        for path in paths {
            let fd = open(path, O_EVTONLY)
            if fd == -1 {
                loginItemsLog.error("Failed to open watcher for \(path, privacy: .public)")
                continue
            }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete],
                queue: DispatchQueue.main
            )
            source.setEventHandler { [weak self] in self?.scheduleChange() }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    private func scheduleChange() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onChange() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    deinit {
        pending?.cancel()
        for source in sources { source.cancel() }
    }
}

// MARK: — LoginItemsManager

struct LoginItemsSnapshot {
    var items: [LoginItem]
    var message: String
    var usedBTM: Bool
}

@MainActor
class LoginItemsManager: ObservableObject {
    /// Shared so the Login Items and Startup tabs show the same data and switching tabs does not
    /// trigger a full re-scan (every tab switch used to create a fresh manager and reload).
    static let shared = LoginItemsManager()

    @Published var items:         [LoginItem] = []
    @Published var isLoading      = false
    @Published var statusMessage  = ""
    @Published var needsFDA       = false   // Full Disk Access required for BTM
    @Published var hasLoadedOnce  = false

    private let uid = getuid()
    nonisolated private let logger = Logger(subsystem: "com.macguard", category: "LoginItems")

    // Refresh generation token for overlapping cancellations
    private var refreshGeneration = 0
    private var currentRefreshTask: Task<Void, Never>?
    private var watchers: DirectoryWatchers?

    #if DEBUG
    var refreshCount = 0
    var btmParseCount = 0
    var lastRefreshDuration: TimeInterval = 0
    var diagnostics: [String: Any] {
        [
            "refreshCount": refreshCount,
            "btmParseCount": btmParseCount,
            "lastRefreshDuration": lastRefreshDuration,
            "watchedPaths": watchers?.count ?? 0
        ]
    }
    #endif

    init(watchPaths: [String]? = nil) {
        setupWatchers(paths: watchPaths)
    }

    private func setupWatchers(paths overridePaths: [String]? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = overridePaths ?? ["/Library/LaunchDaemons", "/Library/LaunchAgents", "\(home)/Library/LaunchAgents"]
        watchers = DirectoryWatchers(paths: paths) { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
    }

    // MARK: — Refresh

    func refresh() {
        refreshGeneration += 1
        let gen = refreshGeneration
        #if DEBUG
        refreshCount += 1
        #endif

        currentRefreshTask?.cancel()
        isLoading = true
        statusMessage = items.isEmpty ? "Loading background tasks…" : statusMessage
        let started = Date()

        // Items are kept on screen while the new scan runs (the old code blanked the list on every
        // refresh, including each file-system event).
        currentRefreshTask = Task { [weak self] in
            let snapshot = await LoginItemsManager.collect()
            guard let self = self else { return }
            guard gen == self.refreshGeneration, !Task.isCancelled else {
                self.logger.debug("Discarding stale refresh results (generation \(gen))")
                return
            }
            self.items         = snapshot.items
            self.statusMessage = snapshot.message
            self.needsFDA      = !snapshot.usedBTM
            self.isLoading     = false
            self.hasLoadedOnce = true
            #if DEBUG
            if snapshot.usedBTM { self.btmParseCount += 1 }
            self.lastRefreshDuration = Date().timeIntervalSince(started)
            #endif
            self.logger.debug("Refresh complete in \(Date().timeIntervalSince(started))s total.")
        }
    }

    /// All the heavy lifting. `nonisolated`, so — unlike the old implementation, whose child Task
    /// inherited the main actor — plist parsing, directory scans and app lookups run off the main thread.
    nonisolated static func collect() async -> LoginItemsSnapshot {
        // 1. Currently loaded labels in the user domain
        let userList = await ProcessRunner.shared.run("/bin/launchctl", ["list"]).stdout
        let loadedLabels = Set(
            userList.components(separatedBy: "\n")
                .compactMap { line -> String? in
                    let cols = line.components(separatedBy: "\t")
                    return cols.count >= 3 ? cols[2].trimmingCharacters(in: .whitespaces) : nil
                }
                .filter { !$0.isEmpty && $0 != "Label" }
        )

        let systemCache = await LoginItemsCaches.shared.getSystemCache()
        let appIndex    = await LoginItemsCaches.shared.getAppIndex()
        let limiter     = ConcurrentLimiter(limit: 4)

        // 2. Background Task Management database
        var scratch = [String: URL]()
        var parsed  = [LoginItem]()
        var usedBTM = false
        let btmOutput = await ProcessRunner.shared.run("/usr/bin/sfltool", ["dumpbtm"], timeout: 10.0).stdout
        if btmOutput.contains("Entry[") || btmOutput.lowercased().contains("identifier:") {
            parsed  = await parseBTM(btmOutput, loadedLabels: loadedLabels, systemCache: systemCache,
                                     fallbackLimiter: limiter, cache: &scratch)
            usedBTM = !parsed.isEmpty
        }

        // 3. Directory scan (always — also fills in anything BTM could not show us)
        let supplemental = await scanPlistDirectories(loadedLabels: loadedLabels, systemCache: systemCache,
                                                      fallbackLimiter: limiter)
        parsed = dedupe(parsed + supplemental)

        // 3b. launchd's own enable/disable overrides are authoritative for plist-backed items — they are
        //     exactly what MacGuard's toggles change. (BTM tracks user approval and can lag behind.)
        let disabledUser = LaunchctlDisabledDB.disabledLabels(
            from: await ProcessRunner.shared.run("/bin/launchctl", ["print-disabled", "gui/\(getuid())"], timeout: 5).stdout)
        let disabledSystem = LaunchctlDisabledDB.disabledLabels(
            from: await ProcessRunner.shared.run("/bin/launchctl", ["print-disabled", "system"], timeout: 5).stdout)
        for i in parsed.indices where parsed[i].plistURL != nil {
            let overridden = parsed[i].type == .launchDaemon
                ? disabledSystem.contains(parsed[i].identifier)
                : disabledUser.contains(parsed[i].identifier)
            if overridden { parsed[i].rawDisposition &= ~0x1 }
        }

        // 4. Associate each item with its app from the in-memory index (no per-item disk scans)
        for i in parsed.indices where parsed[i].associatedApp == nil {
            parsed[i].associatedApp = appIndex.lookup(identifier: parsed[i].identifier)
        }

        // 5. Hide Apple's own system services, sort
        let filtered = parsed.filter { item in
            guard let url = item.plistURL else { return true }
            return !url.path.hasPrefix("/System/Library")
        }

        let order: [LoginItemType] = [.launchDaemon, .launchAgent, .loginItem, .backgroundItem, .unknown]
        let sorted = filtered.sorted {
            if $0.isEnabled != $1.isEnabled { return $0.isEnabled }
            if $0.type != $1.type {
                let li = order.firstIndex(of: $0.type) ?? 99
                let ri = order.firstIndex(of: $1.type) ?? 99
                return li < ri
            }
            return $0.displayName.lowercased() < $1.displayName.lowercased()
        }

        let enabledCnt  = sorted.filter { $0.isEnabled }.count
        let disabledCnt = sorted.count - enabledCnt
        let adminCnt    = sorted.filter { $0.type.requiresAdmin }.count
        var msg = "\(sorted.count) items · \(enabledCnt) enabled · \(disabledCnt) disabled"
        if adminCnt > 0 { msg += " · \(adminCnt) need admin" }
        if !usedBTM     { msg += " · (BTM unavailable — grant Full Disk Access for full results)" }

        return LoginItemsSnapshot(items: sorted, message: msg, usedBTM: usedBTM)
    }

    // MARK: — Parsing

    nonisolated static func parseBTM(_ output: String, loadedLabels: Set<String>, systemCache: Set<String>,
                                     fallbackLimiter: ConcurrentLimiter, cache: inout [String: URL]) async -> [LoginItem] {
        let fm = FileManager.default
        var results = [LoginItem]()
        var daemonProbes = 0

        for entry in BTMParser.parse(output) where !entry.isDeveloperHeader {
            let path = entry.resolvedPath

            var plistURL: URL?
            var appURL: URL?
            if !path.isEmpty && fm.fileExists(atPath: path) {
                if path.hasSuffix(".plist") {
                    plistURL = URL(fileURLWithPath: path)
                } else {
                    // Login-item helper / app bundle: remember the app, but never treat it as a plist
                    // (toggling would otherwise try to `launchctl bootstrap` an .app).
                    appURL = AppIndex.enclosingApp(forPath: path)
                }
            }

            var ident = entry.cleanIdentifier
            if ident.isEmpty, let u = plistURL { ident = u.deletingPathExtension().lastPathComponent }
            guard !ident.isEmpty else { continue }

            let itemType = LoginItemType(BTMParser.kind(urlPath: path, btmType: entry.type))

            var disposition = entry.disposition
            if disposition == 0 && loadedLabels.contains(ident) { disposition = 0x3 }

            // SYSTEM-domain probe for daemons whose BTM disposition does not say "enabled"
            if (disposition & 0x1) == 0 && itemType == .launchDaemon {
                if !systemCache.isEmpty {
                    if systemCache.contains(ident) { disposition |= 0x3 }
                } else if daemonProbes < 20 {      // bounded: each probe can cost a 2 s timeout
                    daemonProbes += 1
                    let loaded = await fallbackLimiter.execute { () async -> Bool in
                        let out = await ProcessRunner.shared.run("/bin/launchctl", ["print", "system/\(ident)"], timeout: 2.0).stdout
                        return !out.contains("Bad request") && !out.contains("Could not find")
                    }
                    if loaded { disposition |= 0x3 }
                }
            }

            results.append(LoginItem(
                identifier:     ident,
                plistURL:       plistURL,
                type:           itemType,
                developerName:  entry.developerName,
                developerID:    entry.teamID,
                rawDisposition: disposition,
                associatedApp:  appURL,
                btmName:        entry.name
            ))
        }
        return results
    }

    nonisolated private static func scanPlistDirectories(loadedLabels: Set<String>, systemCache: Set<String>,
                                                         fallbackLimiter: ConcurrentLimiter) async -> [LoginItem] {
        let fm   = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var results = [LoginItem]()
        var daemonProbes = 0

        let dirs: [(String, LoginItemType)] = [
            ("/Library/LaunchDaemons",         .launchDaemon),
            ("/Library/LaunchAgents",          .launchAgent),
            ("\(home)/Library/LaunchAgents",   .launchAgent),
        ]

        for (dirPath, type) in dirs {
            let dirURL = URL(fileURLWithPath: dirPath)
            guard let plists = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil) else { continue }

            for plist in plists where plist.pathExtension == "plist" {
                var label = plist.deletingPathExtension().lastPathComponent
                var app: URL?
                if let data = try? Data(contentsOf: plist),
                   let root = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
                    if let l = root["Label"] as? String, !l.isEmpty { label = l }
                    let program = (root["Program"] as? String) ?? (root["ProgramArguments"] as? [String])?.first ?? ""
                    if !program.isEmpty { app = AppIndex.enclosingApp(forPath: program) }
                }

                var loaded = loadedLabels.contains(label)
                if type == .launchDaemon && !loaded {
                    if !systemCache.isEmpty {
                        loaded = systemCache.contains(label)
                    } else if daemonProbes < 20 {
                        daemonProbes += 1
                        loaded = await fallbackLimiter.execute { () async -> Bool in
                            let out = await ProcessRunner.shared.run("/bin/launchctl", ["print", "system/\(label)"], timeout: 2.0).stdout
                            return !out.contains("Bad request") && !out.contains("Could not find")
                        }
                    }
                }

                results.append(LoginItem(
                    identifier:     label,
                    plistURL:       plist,
                    type:           type,
                    developerName:  "",
                    developerID:    "",
                    rawDisposition: loaded ? 0x3 : 0x2,
                    associatedApp:  app
                ))
            }
        }
        return results
    }

    /// One row per identifier. `LoginItem.id` (and the Startup tab's `ScoredLoginItem.id`) *is* the
    /// identifier, and SwiftUI misbehaves with duplicate ids in a List/ForEach. Duplicates are real: the
    /// same label can appear in BTM for several users and again in the launchd folder scan. Keep the
    /// most informative record (has a plist, then enabled, then has an app), preserving first-seen order.
    nonisolated static func dedupe(_ items: [LoginItem]) -> [LoginItem] {
        func richness(_ item: LoginItem) -> Int {
            (item.plistURL != nil ? 4 : 0) + (item.isEnabled ? 2 : 0) + (item.associatedApp != nil ? 1 : 0)
        }
        var order: [String] = []
        var best: [String: LoginItem] = [:]
        for item in items {
            if let existing = best[item.identifier] {
                if richness(item) > richness(existing) { best[item.identifier] = item }
            } else {
                best[item.identifier] = item
                order.append(item.identifier)
            }
        }
        return order.compactMap { best[$0] }
    }

    // MARK: — Type derivation

    nonisolated static func deriveType(urlPath: String, btmType: String) -> LoginItemType {
        LoginItemType(BTMParser.kind(urlPath: urlPath, btmType: btmType))
    }

    // MARK: — Launchctl helpers

    private var userDomain: String { "gui/\(uid)" }

    private func launchctl(_ args: [String]) async -> RunResult {
        await ProcessRunner.shared.run("/bin/launchctl", args, timeout: 8.0)
    }

    private func managedElsewhere(_ item: LoginItem) -> (success: Bool, message: String) {
        openSystemSettings()
        return (false, "“\(item.displayName)” is managed by its own app. Switch it in System Settings ▸ General ▸ Login Items.")
    }

    // MARK: — Enable / disable

    private func enable(_ item: LoginItem) async -> (success: Bool, message: String) {
        guard let plist = item.plistURL else { return managedElsewhere(item) }

        var success = false
        if item.type.requiresAdmin {
            let script = LaunchctlScripts.enable([LaunchctlScripts.Daemon(label: item.identifier, plistPath: plist.path)])
            success = await ProcessRunner.shared.runAdminScript(script).success
        } else {
            let enabled = await launchctl(["enable", "\(userDomain)/\(item.identifier)"])
            if enabled.exitCode == 0 {
                let booted = await launchctl(["bootstrap", userDomain, plist.path])
                if booted.exitCode == 0 {
                    success = true
                } else {
                    // "already bootstrapped" is fine — check it is actually present.
                    success = await launchctl(["print", "\(userDomain)/\(item.identifier)"]).exitCode == 0
                }
            }
            if !success {
                success = await launchctl(["load", "-w", plist.path]).exitCode == 0
            }
        }
        return (success, success ? "✅ \(item.displayName) enabled" : "❌ Failed to enable \(item.displayName)")
    }

    private func disableUserItem(_ item: LoginItem) async -> Bool {
        guard let plist = item.plistURL else { return false }
        _ = await launchctl(["bootout", "\(userDomain)/\(item.identifier)"])      // may not be loaded — fine
        var success = await launchctl(["disable", "\(userDomain)/\(item.identifier)"]).exitCode == 0
        if !success {
            success = await launchctl(["unload", "-w", plist.path]).exitCode == 0
        }
        return success
    }

    private func disable(_ item: LoginItem) async -> (success: Bool, message: String) {
        guard let plist = item.plistURL else { return managedElsewhere(item) }

        var success = false
        if item.type.requiresAdmin {
            let script = LaunchctlScripts.disable([LaunchctlScripts.Daemon(label: item.identifier, plistPath: plist.path)])
            success = await ProcessRunner.shared.runAdminScript(script).success
        } else {
            // The old code reported success unconditionally here, even when every command failed.
            success = await disableUserItem(item)
        }
        return (success, success ? "✅ \(item.displayName) disabled" : "❌ Failed to disable \(item.displayName)")
    }

    func toggle(_ item: LoginItem, completion: @escaping (Bool, String) -> Void) {
        Task {
            let res = item.isEnabled ? await disable(item) : await enable(item)
            if res.success { refresh() }
            completion(res.success, res.message)
        }
    }

    /// Disables several items. User-level items one by one; all LaunchDaemons in a *single* admin
    /// script so the user is asked for their password once, not once per daemon.
    func disableMany(_ targets: [LoginItem], completion: @escaping (_ succeeded: Int, _ failed: Int) -> Void) {
        Task {
            var ok = 0
            var bad = 0
            var daemons: [LoginItem] = []

            for item in targets where item.isEnabled {
                guard item.plistURL != nil else { bad += 1; continue }
                if item.type.requiresAdmin { daemons.append(item); continue }
                if await disableUserItem(item) { ok += 1 } else { bad += 1 }
            }

            if !daemons.isEmpty {
                let spec = daemons.map { LaunchctlScripts.Daemon(label: $0.identifier, plistPath: $0.plistURL?.path) }
                let res = await ProcessRunner.shared.runAdminScript(LaunchctlScripts.disable(spec))
                if res.success { ok += daemons.count } else { bad += daemons.count }
            }

            refresh()
            completion(ok, bad)
        }
    }

    // MARK: — Remove

    func remove(_ item: LoginItem, completion: @escaping (Bool, String) -> Void) {
        guard let plist = item.plistURL else {
            completion(false, "❌ No plist file — cannot remove (items registered by an app must be removed by that app, or in System Settings ▸ Login Items)")
            return
        }

        Task {
            var success = false

            if item.type.requiresAdmin {
                let script = LaunchctlScripts.remove([LaunchctlScripts.Daemon(label: item.identifier, plistPath: plist.path)])
                success = await ProcessRunner.shared.runAdminScript(script).success
            } else {
                _ = await launchctl(["bootout", "\(userDomain)/\(item.identifier)"])
                _ = await launchctl(["disable", "\(userDomain)/\(item.identifier)"])
                do {
                    try FileManager.default.removeItem(at: plist)
                    success = true
                } catch {
                    loginItemsLog.error("Could not remove \(plist.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    success = false
                }
            }

            if success { refresh() }
            let msg = success ? "✅ \(item.displayName) removed" : "❌ Failed to remove \(item.displayName)"
            completion(success, msg)
        }
    }

    // MARK: — Helpers

    func revealInFinder(_ item: LoginItem) {
        if let url = item.plistURL {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func revealAppInFinder(_ item: LoginItem) {
        if let app = item.associatedApp {
            NSWorkspace.shared.activateFileViewerSelecting([app])
        }
    }

    /// Plain-text export of `subset` (or every item).
    func exportItems(_ subset: [LoginItem]? = nil) {
        let source = subset ?? items
        let text = source.map { "[\($0.isEnabled ? "ON" : "OFF")] \($0.displayName) (\($0.identifier)) - \($0.type.displayName)" }
            .joined(separator: "\n")
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "MacGuard_LoginItems.txt"

        if panel.runModal() == .OK, let url = panel.url {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    func exportItemsJSON() -> Data? {
        exportItemsJSON(items: items)
    }

    func exportItemsJSON(items source: [LoginItem]) -> Data? {
        let exportData = source.map { item in
            [
                "identifier": item.identifier,
                "type": item.type.rawValue,
                "developerName": item.developerName,
                "isEnabled": item.isEnabled,
                "associatedApp": item.associatedApp?.path ?? "",
                "plistPath": item.plistURL?.path ?? ""
            ] as [String: Any]
        }

        return try? JSONSerialization.data(withJSONObject: exportData, options: .prettyPrinted)
    }

    func showExportJSONPanel() {
        guard let data = exportItemsJSON() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "MacGuard_LoginItems.json"

        if panel.runModal() == .OK, let url = panel.url {
            try? data.write(to: url)
        }
    }

    func openSystemSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!)
    }
}

// Extension removed in favor of shared String+Escaping.swift
