import Foundation
import AppKit
import Darwin

// MARK: — Types

enum FileDeletability {
    case normal         // user can delete it directly
    case needsAdmin     // owned by root / protected directory
    case launchService  // LaunchAgent/Daemon — unload before deleting
    case sipProtected   // /System, /usr/bin — immovable
}

struct PreflightIssue {
    enum Severity { case blocker, warning, info }
    let severity: Severity
    let icon:     String
    let title:    String
    let detail:   String
}

struct AppBundle: Identifiable, Hashable {
    /// Stable across rescans (a random UUID per scan orphaned the selection every time you rescanned).
    var id: String { path.path }
    let name:              String
    let path:              URL   // as found (may be translocated)
    let realPath:          URL   // canonical path via realpath()
    let bundleID:          String
    var appSize:           Int64
    let isTranslocated:    Bool
    let isOnReadOnlyVolume: Bool
    /// CFBundleName / CFBundleDisplayName / CFBundleExecutable — other names the app's data may use.
    var alternateNames:    [String] = []
    static func == (l: AppBundle, r: AppBundle) -> Bool { l.id == r.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// MacGuard must never be able to uninstall itself.
    var isMacGuardItself: Bool {
        if let own = Bundle.main.bundleIdentifier, own.lowercased() == bundleID.lowercased() { return true }
        return realPath.standardizedFileURL.path == Bundle.main.bundleURL.standardizedFileURL.path
    }
}

struct RelatedFile: Identifiable {
    let id            = UUID()
    let url:            URL
    let size:           Int64
    let source:         String
    let deletability:   FileDeletability
    let isSymlink:      Bool
    let hardLinkCount:  Int
    let isICloudEvicted: Bool
    let canDeleteWithoutAdmin: Bool
    let strength:       MatchStrength
    /// Decided once during the scan. (It used to hit the disk on every redraw of every row.)
    let isDirectory:    Bool

    var label:     String { url.lastPathComponent }
    var sizeLabel: String { RelatedFile.formatSize(size) }

    var canBeDeleted:    Bool { deletability != .sipProtected && !isICloudEvicted }
    /// Admin is only needed when the current user genuinely cannot delete the item. (LaunchAgents in
    /// ~/Library used to be flagged as needing admin just because they are launch services.)
    var requiresAdmin:   Bool { canBeDeleted && !canDeleteWithoutAdmin }
    var isSIPProtected:  Bool { deletability == .sipProtected }
    var isLaunchService: Bool { deletability == .launchService }
    // Hard-linked files: deleting one path frees nothing if other links exist
    var spaceSaved:      Int64 { hardLinkCount > 1 ? 0 : size }

    static func formatSize(_ bytes: Int64) -> String {
        if bytes <= 0            { return "—" }
        if bytes < 1_024         { return "\(bytes) B" }
        if bytes < 1_048_576     { return String(format: "%.1f KB", Double(bytes)/1_024) }
        if bytes < 1_073_741_824 { return String(format: "%.1f MB", Double(bytes)/1_048_576) }
        return String(format: "%.2f GB", Double(bytes)/1_073_741_824)
    }
}

// MARK: — Low-level helpers (nonisolated, usable from any thread)

enum FileProbe {
    static func lstatInfo(_ path: String) -> (exists: Bool, isSymlink: Bool, nlink: Int) {
        var st = Darwin.stat()
        guard lstat(path, &st) == 0 else { return (false, false, 0) }
        let isLink = (st.st_mode & S_IFMT) == S_IFLNK
        return (true, isLink, Int(st.st_nlink))
    }

    /// Does MacGuard have Full Disk Access? Probed by opening the per-user TCC database, which macOS only
    /// lets Full-Disk-Access apps read. `nil` = can't tell (file missing).
    static func hasFullDiskAccess() -> Bool? {
        let fd = open(NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        if fd >= 0 { close(fd); return true }
        if errno == EPERM || errno == EACCES { return false }
        return nil
    }

    /// True for a real directory; a symlink to one is NOT (it is removed as a link, never followed).
    static func isRealDirectory(_ path: String) -> Bool {
        var st = Darwin.stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// realpath() resolves the bind-mount macOS uses for Gatekeeper App Translocation.
    /// (SecTranslocateCreateOriginalPathForURL is unsupported for third-party use.)
    static func resolveTranslocation(_ url: URL) -> (resolved: URL, isTranslocated: Bool) {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        if realpath(url.path, &buf) != nil {
            let resolved = URL(fileURLWithPath: String(cString: buf))
            return (resolved, url.path.contains("AppTranslocation") && resolved.path != url.path)
        }
        return (url, url.path.contains("AppTranslocation"))
    }

    /// statfs() is a fast syscall compared to invoking `diskutil info`.
    static func isOnReadOnlyVolume(_ path: String) -> Bool {
        var st = statfs()
        guard statfs(path, &st) == 0 else { return false }
        return (st.f_flags & UInt32(MNT_RDONLY)) != 0
    }

    static func isICloudEvicted(_ url: URL) -> Bool {
        guard let vals = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]) else { return false }
        return vals.ubiquitousItemDownloadingStatus == .notDownloaded
    }

    /// Size on disk in bytes. `du` is far quicker than walking the tree with FileManager and,
    /// because ProcessRunner drains stderr, cannot hang on "permission denied" noise.
    static func size(of path: String) async -> Int64 {
        let (exists, isLink, _) = lstatInfo(path)
        guard exists else { return 0 }
        if isLink {
            return (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64 ?? 0
        }
        let res = await ProcessRunner.shared.run("/usr/bin/du", ["-sk", path], timeout: 30)
        if let first = res.stdout.split(whereSeparator: { $0 == "\t" || $0 == " " }).first, let kb = Int64(first) {
            return kb * 1024
        }
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64 ?? 0
    }

    static var lsregisterPath: String {
        [
            "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
            "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister"
        ].first { FileManager.default.fileExists(atPath: $0) } ?? ""
    }
}

// MARK: — Leftover scanning (runs entirely off the main thread)

struct LeftoverScanResult {
    var files: [RelatedFile] = []
    var warnings: [String] = []
    var vendorUninstaller: URL?
    var pkgIDs: [String] = []
}

private final class ScanState {
    var seen = Set<String>()
    var found: [RelatedFile] = []
    var warnings: [String] = []
    var sharedCache: [String: Bool] = [:]
}

enum LeftoverScanner {

    private static let userLocations = [
        "Library/Application Support", "Library/Caches",
        "Library/Preferences",         "Library/Logs",
        "Library/Containers",          "Library/Group Containers",
        "Library/Cookies",             "Library/Saved Application State",
        "Library/WebKit",              "Library/HTTPStorages",
        "Library/Application Scripts", "Library/LaunchAgents",
        "Library/Preferences/ByHost",  "Library/PreferencePanes",
        "Library/QuickLook",           "Library/Internet Plug-Ins",
        "Library/Screen Savers",       "Library/Services",
        "Library/Logs/DiagnosticReports",
        "Library/Mail/Bundles",
        "Library/Automator",
        "Library/Fonts",
        "Library/PDF Services",
    ]

    private static let systemLocations = [
        "/Library/Application Support",  "/Library/Caches",
        "/Library/Preferences",          "/Library/Logs",
        "/Library/LaunchAgents",         "/Library/LaunchDaemons",
        "/Library/PrivilegedHelperTools", "/Library/Extensions",
        "/Library/PreferencePanes",      "/Library/Fonts",
        "/Library/Logs/DiagnosticReports",
        "/Library/Security/SecurityAgentPlugins",
    ]

    // Only do pkgutil --file-info cross-reference for these paths (expensive)
    private static let sharedLibPaths = ["/Library/Frameworks", "/Library/ColorSync", "/Library/Fonts"]

    static func scan(app: AppBundle, installedBundleIDs: Set<String>) async -> LeftoverScanResult {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let scanBase = app.realPath
        let matcher = LeftoverMatcher(appName: app.name, bundleID: app.bundleID,
                                      installedBundleIDs: installedBundleIDs, alternateNames: app.alternateNames)
        let state = ScanState()
        var result = LeftoverScanResult()

        // Vendor uninstaller check
        result.vendorUninstaller = [
            "Contents/Resources/uninstall.sh", "Contents/Resources/Uninstall.sh",
            "Contents/Resources/uninstaller.sh",
            "Contents/Resources/Uninstaller.app", "Contents/Resources/Uninstall.app",
        ].map { scanBase.appendingPathComponent($0) }
         .first { fm.fileExists(atPath: $0.path) }

        // Layer 1: directory scan of the usual Library locations (one level, strict name matching)
        var locations = userLocations.map { "\(home)/\($0)" } + systemLocations
        // Per-user temp/cache dirs (…/var/folders/xx/yyyy/{C,T}) — found via getconf, not a blind mdfind.
        for key in ["DARWIN_USER_CACHE_DIR", "DARWIN_USER_TEMP_DIR"] {
            let out = await ProcessRunner.shared.run("/usr/bin/getconf", [key], timeout: 5).stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if out.hasPrefix("/") { locations.append(out) }
        }
        for loc in locations {
            if Task.isCancelled { return result }
            let source = loc.hasPrefix(home) ? "~/Library" : (loc.hasPrefix("/private/var/folders") || loc.hasPrefix("/var/folders") ? "Temp Cache" : "/Library")
            guard let items = try? fm.contentsOfDirectory(atPath: loc) else { continue }
            for name in items {
                if let strength = matcher.strength(of: name) {
                    await consider(URL(fileURLWithPath: loc).appendingPathComponent(name), source: source,
                                   strength: strength, app: app, home: home, state: state)
                } else if matcher.isVendorFolder(name) {
                    // "Application Support/Google/Chrome": look one level into the vendor's shared folder.
                    // Only the matching sub-folder is ever offered (unticked), never the vendor folder itself.
                    let vendorURL = URL(fileURLWithPath: loc).appendingPathComponent(name)
                    guard FileProbe.isRealDirectory(vendorURL.path),
                          let children = try? fm.contentsOfDirectory(atPath: vendorURL.path) else { continue }
                    for child in children {
                        guard let strength = matcher.strengthInVendorFolder(child) else { continue }
                        await consider(vendorURL.appendingPathComponent(child), source: "\(source) › \(name)",
                                       strength: strength, app: app, home: home, state: state)
                    }
                }
            }
        }

        // Layer 2: Spotlight name search (finds things in unusual sub-folders), same strict matcher
        for base in ["\(home)/Library", "/Library"] {
            if Task.isCancelled { return result }
            let stdout = await ProcessRunner.shared.run("/usr/bin/mdfind", ["-onlyin", base, "-name", app.name], timeout: 20).stdout
            for p in stdout.nonEmptyLines {
                let url = URL(fileURLWithPath: p)
                guard let strength = matcher.strength(of: url.lastPathComponent) else { continue }
                // Whatever Spotlight finds beyond the standard folders (layer 1) sits somewhere unusual — e.g. a
                // "Slack" folder inside *another* app's container. A name alone must not pre-tick that: only
                // an id-based match is trusted, everything else starts unticked.
                let graded: MatchStrength = strength == .bundleID ? .bundleID : .namePrefix
                await consider(url, source: "Spotlight", strength: graded, app: app, home: home, state: state)
            }
        }

        // Layer 3: installer receipts
        let bid = app.bundleID.lowercased()
        if Task.isCancelled { return result }
        if bid.count >= 5, bid.contains(".") {
            let allPkgs = await ProcessRunner.shared.run("/usr/sbin/pkgutil", ["--pkgs"], timeout: 20).stdout.nonEmptyLines
            let owned = allPkgs.filter { $0.lowercased() == bid || $0.lowercased().hasPrefix(bid + ".") }
            for pkgID in owned {
                result.pkgIDs.append(pkgID)
                let info = await ProcessRunner.shared.run("/usr/sbin/pkgutil", ["--pkg-info", pkgID], timeout: 10).stdout
                let root = PkgReceipt.installRoot(fromPkgInfo: info)
                let files = await ProcessRunner.shared.run("/usr/sbin/pkgutil", ["--files", pkgID], timeout: 30).stdout.nonEmptyLines
                for rel in files {
                    let abs = PkgReceipt.absolutePath(root: root, relative: rel)
                    guard let strength = matcher.strength(of: (abs as NSString).lastPathComponent) else { continue }
                    await consider(URL(fileURLWithPath: abs), source: "Package (\(pkgID))", strength: strength,
                                   app: app, home: home, state: state)
                }
            }
        }

        // Nested results (a folder *and* files inside it) double-count and double-delete: keep outermost.
        let keep = Set(LeftoverPaths.keepOutermost(state.found.map { $0.url.path }))
        let outermost = state.found.filter { keep.contains($0.url.path) }
        result.files = outermost.sorted {
            if $0.isSIPProtected != $1.isSIPProtected { return !$0.isSIPProtected }
            return $0.size > $1.size
        }
        let advice = await advisories(for: app, home: home)
        result.warnings = state.warnings + advice
        return result
    }

    private static func consider(_ url: URL, source: String, strength: MatchStrength,
                                 app: AppBundle, home: String, state: ScanState) async {
        let path = url.path
        let info = FileProbe.lstatInfo(path)
        // SIP-protected paths are still *listed* (greyed out, never deleted); everything else must pass
        // the same safety gate that guards the deletion itself.
        let isSIP = LeftoverPaths.isSIPProtected(path)
        guard info.exists,
              !state.seen.contains(path),
              !LeftoverPaths.isInside(path, of: app.realPath.path),        // the bundle itself / anything inside it
              url.pathExtension != "app",                       // another install of an app is not a leftover
              isSIP || UninstallSafety.isSafeDeletionTarget(path, home: home) else { return }

        if await isSharedByOtherPackages(url, bundleID: app.bundleID, state: state) {
            state.warnings.append("⚠️ Shared lib skipped (other apps use it): \(url.lastPathComponent)")
            return
        }

        let isCloud = FileProbe.isICloudEvicted(url)
        if isCloud {
            state.warnings.append("☁️ iCloud evicted placeholder: \(url.lastPathComponent) — delete from iCloud.com or re-download first")
        }
        state.seen.insert(path)

        let deletability: FileDeletability
        if LeftoverPaths.isSIPProtected(path) {
            deletability = .sipProtected
        } else if path.contains("/LaunchAgents/") || path.contains("/LaunchDaemons/") {
            deletability = .launchService
        } else if FileManager.default.isDeletableFile(atPath: path) {
            deletability = .normal
        } else {
            deletability = .needsAdmin
        }

        let isDir = FileProbe.isRealDirectory(path)
        state.found.append(RelatedFile(
            url:                   url,
            size:                  await FileProbe.size(of: path),
            source:                source,
            deletability:          deletability,
            isSymlink:             info.isSymlink,
            // st_nlink of a DIRECTORY is its sub-folder count + 2, not a hard-link count. Using it as one made
            // every folder "hard-linked" — its size was left out of "space to be freed" and the pre-flight
            // check warned about it.
            hardLinkCount:         isDir ? 1 : info.nlink,
            isICloudEvicted:       isCloud,
            canDeleteWithoutAdmin: FileManager.default.isDeletableFile(atPath: path),
            strength:              strength,
            isDirectory:           isDir
        ))
    }

    // Only for files under sharedLibPaths — cached to avoid N subprocess spawns
    private static func isSharedByOtherPackages(_ url: URL, bundleID: String, state: ScanState) async -> Bool {
        let path = url.path
        guard sharedLibPaths.contains(where: { path.hasPrefix($0) }) else { return false }
        if let cached = state.sharedCache[path] { return cached }

        let info     = await ProcessRunner.shared.run("/usr/sbin/pkgutil", ["--file-info", path], timeout: 10).stdout
        let pkgLines = info.components(separatedBy: "\n").filter { $0.contains("pkgid:") }
        var isShared = pkgLines.count > 1
        if !isShared, let line = pkgLines.first {
            let owner = line.replacingOccurrences(of: "pkgid:", with: "").trimmingCharacters(in: .whitespaces).lowercased()
            isShared = !owner.contains(bundleID.lowercased())
        }
        state.sharedCache[path] = isShared
        return isShared
    }

    /// Things MacGuard cannot (or should not) automate: shown as advice, never acted on.
    private static func advisories(for app: AppBundle, home: String) async -> [String] {
        var warnings: [String] = []
        let name = app.name.lowercased()
        let bid = app.bundleID.lowercased()

        let netPlist = URL(fileURLWithPath: "/Library/Preferences/SystemConfiguration/preferences.plist")
        if let prefs = NSDictionary(contentsOf: netPlist),
           let svcs  = prefs["NetworkServices"] as? NSDictionary {
            for (_, val) in svcs {
                if let svc = val as? NSDictionary,
                   let serviceName = svc["UserDefinedName"] as? String,
                   (name.count >= 4 && serviceName.lowercased().contains(name)) || serviceName.lowercased().contains(bid) {
                    warnings.append("🌐 VPN profile '\(serviceName)': System Settings → Network → remove manually, or:\nsudo networksetup -removenetworkservice '\(serviceName)'")
                }
            }
        }

        warnings.append("🔒 Privacy permissions (Camera/Mic/Full Disk Access) will be reset automatically via tccutil.")

        let btmDump = await ProcessRunner.shared.run("/usr/bin/sfltool", ["dumpbtm"], timeout: 10).stdout
        let registered = BTMParser.parse(btmDump).contains { entry in
            let id = entry.cleanIdentifier.lowercased()
            return id == bid || id.hasPrefix(bid + ".") || entry.resolvedPath.hasPrefix(app.realPath.path + "/")
        }
        if registered {
            warnings.append(
                "⚙️ Login Item registered for \(app.name) in the BTM database.\n" +
                "MacGuard cannot unregister another app's SMAppService entries. " +
                "Manual fix: System Settings ▸ General ▸ Login Items, or sudo sfltool resetbtm (clears ALL apps — use with care, requires restart).")
        }

        if let dock = NSDictionary(contentsOf: URL(fileURLWithPath: "\(home)/Library/Preferences/com.apple.dock.plist")),
           let pApps = dock["persistent-apps"] as? [[String: Any]] {
            let inDock = pApps.contains { item in
                if let td = item["tile-data"] as? [String: Any],
                   let fd = td["file-data"]  as? [String: Any],
                   let us = fd["_CFURLString"] as? String {
                    return us.lowercased().contains(app.path.lastPathComponent.lowercased())
                }
                return false
            }
            if inDock { warnings.append("🖥 Dock entry found — right-click the broken icon → Options → Remove from Dock after uninstall.") }
        }

        warnings.append("🔔 Notification Center ghost entry will clear on next login.")
        return warnings
    }
}

// MARK: — AppUninstaller

@MainActor
class AppUninstaller: ObservableObject {
    /// Shared so the selected app and scan results survive switching tabs.
    static let shared = AppUninstaller()

    @Published var installedApps:         [AppBundle]      = []
    @Published var relatedFiles:          [RelatedFile]    = []
    @Published var selectedApp:           AppBundle?
    @Published var isScanning             = false
    @Published var isFindingFiles         = false
    @Published var isUninstalling         = false
    /// Summary of the *selected app's* leftovers (detail pane).
    @Published var statusMessage          = ""
    /// Status of the app list on the left ("124 apps found"). It used to share `statusMessage`, so picking an
    /// app replaced it with "12 files · 1.2 GB to free" and a rescan overwrote the detail pane's summary.
    @Published var listStatus             = ""
    @Published var vendorUninstallerURL:  URL?
    @Published var advisoryWarnings:      [String]         = []
    @Published var preflightIssues:       [PreflightIssue] = []
    /// Files the user (or the matcher, for weak matches) chose NOT to delete.
    @Published var excluded:              Set<UUID>        = []
    /// MacGuard has no Full Disk Access: macOS then hides / protects other apps' containers and data.
    @Published var lacksFullDiskAccess    = false
    /// The last uninstall left things behind; the usual cause on macOS 13+ is a missing privacy permission.
    @Published var privacyHelpSuggested   = false
    /// Sizes of the listed apps are still being measured (a size of 0 means "not yet" only while this is true).
    @Published var isSizingApps           = false

    private var scanGeneration = 0
    private var fileScanGeneration = 0
    private var foundPkgIDs: [String] = []
    private var leftoverScanTask: Task<Void, Never>?

    // MARK: — Selection

    var includedFiles: [RelatedFile] {
        relatedFiles.filter { $0.canBeDeleted && !excluded.contains($0.id) }
    }
    func isIncluded(_ file: RelatedFile) -> Bool { file.canBeDeleted && !excluded.contains(file.id) }
    func setIncluded(_ file: RelatedFile, _ included: Bool) {
        if included { excluded.remove(file.id) } else { excluded.insert(file.id) }
        if let app = selectedApp { updateStatusMessage(for: app) }
    }
    func includeAll()  { excluded.removeAll(); if let app = selectedApp { updateStatusMessage(for: app) } }
    func excludeAll()  { excluded = Set(relatedFiles.map { $0.id }); if let app = selectedApp { updateStatusMessage(for: app) } }

    var hasBlocker: Bool { preflightIssues.contains { $0.severity == .blocker } }

    // MARK: — Scan installed apps

    func refreshPrivacyStatus() {
        lacksFullDiskAccess = FileProbe.hasFullDiskAccess() == false
    }

    func scanApps() {
        refreshPrivacyStatus()
        guard !isScanning else { return }
        isScanning    = true
        listStatus    = "Scanning applications…"
        scanGeneration += 1
        let gen = scanGeneration

        Task { [weak self] in
            var apps = await AppUninstaller.listInstalledApps()
            guard let self = self, gen == self.scanGeneration else { return }
            // Keep the sizes we already know, so a rescan doesn't blank every row to "Calculating size…".
            let known = Dictionary(self.installedApps.map { ($0.id, $0.appSize) }, uniquingKeysWith: { a, _ in a })
            for i in apps.indices { if let s = known[apps[i].id], s > 0 { apps[i].appSize = s } }
            self.installedApps = apps
            self.isScanning    = false
            self.reconcileSelection(with: apps)
            self.listStatus    = "\(apps.count) apps found"

            // Sizes arrive afterwards (in bounded parallel batches) so the list appears immediately.
            self.isSizingApps = true
            var index = 0
            let batchSize = 8
            while index < apps.count {
                let batch = Array(apps[index..<min(index + batchSize, apps.count)])
                index += batchSize
                let sizes = await withTaskGroup(of: (String, Int64).self, returning: [(String, Int64)].self) { group in
                    for app in batch {
                        group.addTask { (app.id, await FileProbe.size(of: app.realPath.path)) }
                    }
                    var out: [(String, Int64)] = []
                    for await entry in group { out.append(entry) }
                    return out
                }
                guard gen == self.scanGeneration else { return }
                for (id, size) in sizes {
                    if let idx = self.installedApps.firstIndex(where: { $0.id == id }) {
                        self.installedApps[idx].appSize = size
                    }
                    if self.selectedApp?.id == id {
                        self.selectedApp?.appSize = size
                        if !self.isFindingFiles, let sel = self.selectedApp, !self.relatedFiles.isEmpty { self.updateStatusMessage(for: sel) }
                    }
                }
            }
            self.isSizingApps = false
        }
    }

    /// After a rescan: point the selection at the fresh copy of the app, or drop it if the app is gone
    /// (uninstalled from Finder meanwhile) — the detail pane used to keep offering to uninstall a ghost.
    private func reconcileSelection(with apps: [AppBundle]) {
        guard let sel = selectedApp, !isUninstalling else { return }
        if let fresh = apps.first(where: { $0.id == sel.id }) {
            selectedApp = fresh
        } else if !isFindingFiles {
            selectedApp   = nil
            relatedFiles  = []
            excluded      = []
            preflightIssues = []
            advisoryWarnings = []
            vendorUninstallerURL = nil
        }
    }

    /// Exposed for tests.
    nonisolated static func listInstalledAppsForTesting() async -> [AppBundle] { await listInstalledApps() }

    nonisolated private static func listInstalledApps() async -> [AppBundle] {
        let fm   = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var apps: [AppBundle] = []

        // /Applications and ~/Applications, plus one level of sub-folders (/Applications/Utilities,
        // vendor folders such as "Adobe Photoshop 2024/"). The old scan stopped at the top level.
        var bundles: [URL] = []
        for dir in ["/Applications", "\(home)/Applications"] {
            guard let children = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for child in children {
                if child.pathExtension == "app" {
                    bundles.append(child)
                } else if (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                          let nested = try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil) {
                    bundles.append(contentsOf: nested.filter { $0.pathExtension == "app" })
                }
            }
        }

        for item in bundles {
            let name = item.deletingPathExtension().lastPathComponent
            var bundleID = "com.\(name.lowercased().replacingOccurrences(of: " ", with: "."))"
            var altNames: [String] = []
            let plist = item.appendingPathComponent("Contents/Info.plist")
            if let data = try? Data(contentsOf: plist),
               let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
                if let bid = dict["CFBundleIdentifier"] as? String, !bid.isEmpty { bundleID = bid }
                altNames = ["CFBundleName", "CFBundleDisplayName", "CFBundleExecutable"].compactMap { dict[$0] as? String }
            }

            let (realPath, isTranslocated) = FileProbe.resolveTranslocation(item)
            apps.append(AppBundle(
                name:               name,
                path:               item,
                realPath:           realPath,
                bundleID:           bundleID,
                appSize:            0,
                isTranslocated:     isTranslocated,
                isOnReadOnlyVolume: FileProbe.isOnReadOnlyVolume(item.path),
                alternateNames:     altNames
            ))
        }
        return apps.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    // MARK: — Pre-flight checks

    /// Computes (does not publish) the pre-flight issues. The caller publishes them only if the user has
    /// not moved on to another app meanwhile — these checks run several slow commands, and assigning
    /// the result unconditionally let app A's blocker overwrite app B's state.
    /// The checks that cost nothing — including every *blocker*. They are published the moment an app is
    /// picked, so the Uninstall button can never be pressed in the gap before the slow checks finish
    /// (they used to be computed after `tmutil`, which can take seconds).
    func quickPreflightIssues(for app: AppBundle) -> [PreflightIssue] {
        var issues = [PreflightIssue]()

        if app.isMacGuardItself {
            issues.append(.init(
                severity: .blocker, icon: "shield.slash",
                title: "MacGuard cannot uninstall itself",
                detail: "Quit MacGuard and drag it to the Trash from Finder if you want to remove it."))
        }

        if app.isOnReadOnlyVolume {
            issues.append(.init(
                severity: .blocker, icon: "externaldrive.badge.exclamationmark",
                title: "\(app.name) is on a read-only volume",
                detail: "Eject the disk image and copy the app to /Applications first."))
        }

        if app.isTranslocated {
            if app.realPath.path == app.path.path {
                issues.append(.init(
                    severity: .blocker, icon: "arrow.triangle.branch",
                    title: "App is Gatekeeper-translocated — real path unresolvable",
                    detail: "Drag the app to /Applications, launch it once to clear quarantine, then uninstall."))
            } else {
                issues.append(.init(
                    severity: .warning, icon: "arrow.triangle.branch",
                    title: "Gatekeeper App Translocation resolved",
                    detail: "Operations will use real path: \(app.realPath.path)"))
            }
        }

        if !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).isEmpty {
            issues.append(.init(
                severity: .info, icon: "play.circle",
                title: "\(app.name) is running",
                detail: "MacGuard will ask it to quit first. It is never force-quit — if it asks to save changes, finish that and press Uninstall again."))
        }

        return issues
    }

    /// The slower, informational checks (they run external tools / read directories).
    func computePreflightIssues(for app: AppBundle) async -> [PreflightIssue] {
        var issues = [PreflightIssue]()
        let fm = FileManager.default

        // APFS local snapshots
        let snaps = await ProcessRunner.shared.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"], timeout: 10).stdout
        if !snaps.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.init(
                severity: .info, icon: "clock.arrow.circlepath",
                title: "APFS snapshots will retain deleted files until expiry",
                detail: "Force-purge: sudo tmutil deletelocalsnapshots /"))
        }

        // kexts
        let matcher = LeftoverMatcher(appName: app.name, bundleID: app.bundleID)
        if let items = try? fm.contentsOfDirectory(atPath: "/Library/Extensions") {
            for item in items where item.hasSuffix(".kext") && matcher.matches(item) {
                issues.append(.init(
                    severity: .warning, icon: "memorychip",
                    title: "Kernel Extension: \(item)",
                    detail: "It will be deleted, but the code stays loaded until you restart."))
            }
        }

        // Hard links on large files
        let multiLinked = includedFiles.filter { $0.hardLinkCount > 1 && $0.size > 1_048_576 }
        if !multiLinked.isEmpty {
            let names = multiLinked.prefix(3).map { $0.label }.joined(separator: ", ")
            issues.append(.init(
                severity: .warning, icon: "link",
                title: "\(multiLinked.count) file(s) are hard-linked — reported space may not be freed",
                detail: "Deleting one path frees nothing until all links are gone: \(names)"))
        }

        return issues
    }

    // MARK: — Deep scan

    func findRelatedFiles(for app: AppBundle) {
        guard !isUninstalling else { return }       // never swap the file list out from under a running removal
        isFindingFiles       = true
        relatedFiles         = []
        excluded             = []
        advisoryWarnings     = []
        preflightIssues      = quickPreflightIssues(for: app)      // blockers apply immediately
        vendorUninstallerURL = nil
        foundPkgIDs          = []
        statusMessage        = "Running deep scan…"
        fileScanGeneration  += 1
        let gen = fileScanGeneration
        let installedIDs = Set(installedApps.map { $0.bundleID })

        // A scan is several external tools (mdfind ×2, pkgutil, getconf ×2, sfltool …). Arrowing down the list
        // used to start one complete scan per row passed over, all running at once. Now: a superseded scan is
        // cancelled, and the first 250 ms are a debounce so merely passing over a row costs nothing.
        leftoverScanTask?.cancel()
        leftoverScanTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
            // Runs off the main actor. The old implementation was a detached task that *called back into*
            // main-actor methods for every candidate — so the recursive size walks all ran on the UI thread.
            let result = await LeftoverScanner.scan(app: app, installedBundleIDs: installedIDs)
            guard !Task.isCancelled, let self = self, gen == self.fileScanGeneration else { return }   // user picked another app meanwhile

            self.relatedFiles         = result.files
            self.excluded             = Set(result.files.filter { !$0.strength.selectedByDefault }.map { $0.id })
            self.vendorUninstallerURL = result.vendorUninstaller
            self.advisoryWarnings     = result.warnings
            self.foundPkgIDs          = result.pkgIDs
            self.isFindingFiles       = false
            self.updateStatusMessage(for: app)
            let slow = await self.computePreflightIssues(for: app)
            guard gen == self.fileScanGeneration else { return }   // a newer scan owns the state now
            self.preflightIssues = self.quickPreflightIssues(for: app) + slow
        }
    }

    private func updateStatusMessage(for app: AppBundle) {
        let deletable  = includedFiles
        let sipFiles   = relatedFiles.filter { $0.isSIPProtected }
        // `app` is the copy captured when the scan started — its size is often still 0 then.
        let appSize    = (selectedApp?.id == app.id ? selectedApp?.appSize : nil) ?? app.appSize
        let actualSave = deletable.reduce(appSize) { $0 + $1.spaceSaved }
        let adminCnt   = deletable.filter { $0.requiresAdmin }.count
        let svcCnt     = deletable.filter { $0.isLaunchService }.count

        var msg = "\(relatedFiles.count) files · \(RelatedFile.formatSize(actualSave)) to free"
        if sipFiles.count > 0 { msg += " · \(sipFiles.count) SIP-protected" }
        if adminCnt > 0       { msg += " · \(adminCnt) need admin" }
        if svcCnt > 0         { msg += " · \(svcCnt) services to unload" }
        let weak = relatedFiles.filter { !$0.strength.selectedByDefault }.count
        if weak > 0           { msg += " · \(weak) weak match(es) unchecked" }
        statusMessage = msg
    }

    // MARK: — Uninstall

    func uninstall(app: AppBundle, completion: @escaping (Bool, String) -> Void) {
        guard !isUninstalling, !isFindingFiles else { return }
        guard !app.isMacGuardItself else {
            completion(false, "❌ MacGuard cannot uninstall itself.")
            return
        }
        // The view disables the button for these too, but the model is the last line of defence.
        if let blocker = preflightIssues.first(where: { $0.severity == .blocker }) {
            completion(false, "❌ \(blocker.title)\n\n\(blocker.detail)")
            return
        }
        isUninstalling = true
        privacyHelpSuggested = false

        let targets  = includedFiles
        let skipped  = relatedFiles.filter { $0.isSIPProtected }.count
        let pkgIDs   = foundPkgIDs

        Task { [weak self] in
            guard let self = self else { return }
            let appPath = app.realPath
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let myUID = getuid()

            // 1. Ask the app to quit. We deliberately do NOT force-quit it: an app that is still running
            //    after the grace period is usually showing "save changes?" and force-quitting would
            //    destroy that work (the old code ran `kill -9` straight away). Nothing has been
            //    deleted yet, so stop here and let the user finish up.
            guard await self.quitRunningApp(app) else {
                self.isUninstalling = false
                completion(false,
                    "⏸ \(app.name) is still running — it may be asking whether to save changes.\n\n" +
                    "Quit it yourself, then press Uninstall again. Nothing was deleted.")
                return
            }
            // Helpers / updaters of the (now quit) app that are still running from inside its bundle.
            await AppUninstaller.terminateProcesses(insideBundle: appPath.path)

            // 2. Unregister from Launch Services (user level) before the bundle disappears.
            let lsregister = FileProbe.lsregisterPath
            if !lsregister.isEmpty {
                _ = await ProcessRunner.shared.run(lsregister, ["-u", appPath.path], timeout: 20)
            }

            // 3. Unload the user's launch services BEFORE their plists are deleted so launchd cannot respawn them.
            //    (The old code ran `id -u` inside the root script, got 0, and tried `user/0/…`.)
            // (Agents in /Library/LaunchAgents are also in the user's session: they need the same unload even
            // though deleting their plist needs admin — they used to keep running, and respawn, until logout.)
            for file in targets where file.isLaunchService && file.url.path.contains("/LaunchAgents/") {
                let label = AppUninstaller.serviceLabel(of: file.url)
                _ = await ProcessRunner.shared.run("/bin/launchctl", ["bootout", "gui/\(myUID)/\(label)"], timeout: 8)
            }

            // 4. The app bundle FIRST. If it cannot be removed — even with administrator rights — stop here,
            //    before touching the user's data: previously everything was deleted in one pass, so a
            //    cancelled password prompt left a still-installed app stripped of its preferences,
            //    caches and containers.
            guard UninstallSafety.isSafeDeletionTarget(appPath.path, home: home) else {
                self.isUninstalling = false
                completion(false, "❌ MacGuard will not delete \(appPath.path) — it is not a safe target.")
                return
            }
            let adminTargets = targets.filter { !$0.canDeleteWithoutAdmin }
            var failures: [String] = []
            var adminAlreadyRan = false

            let appFailures = await AppUninstaller.deleteDirectly([appPath.path])
            if !appFailures.isEmpty {
                // Needs administrator rights: one prompt that also covers every other item that needs them.
                adminAlreadyRan = true
                failures = await AppUninstaller.runAdminDeletion(
                    paths: [appPath.path] + adminTargets.map { $0.url.path },
                    targets: targets, pkgIDs: pkgIDs, home: home)
                if FileManager.default.fileExists(atPath: appPath.path) {
                    self.isUninstalling = false
                    self.privacyHelpSuggested = true
                    completion(false,
                        "❌ \(app.name).app could not be deleted.\n\n" +
                        "Nothing else was removed, so \(app.name) is exactly as it was.\n\n" +
                        "• If you cancelled the password prompt, just try again.\n" + AppUninstaller.privacyHint)
                    return
                }
            }

            // 5. The user's own leftovers — no password prompt for these.
            let directPaths = targets.filter { $0.canDeleteWithoutAdmin }.map { $0.url.path }
                .filter { UninstallSafety.isSafeDeletionTarget($0, home: home) }
            let directFailures = await AppUninstaller.deleteDirectly(directPaths)

            // 6. Whatever still needs administrator rights (and was not handled by the prompt above).
            var pendingAdmin = directFailures
            if !adminAlreadyRan { pendingAdmin += adminTargets.map { $0.url.path } }
            if !pendingAdmin.isEmpty {
                let remaining = await AppUninstaller.runAdminDeletion(paths: pendingAdmin, targets: targets,
                                                                     pkgIDs: adminAlreadyRan ? [] : pkgIDs, home: home)
                failures = (adminAlreadyRan ? failures : []) + remaining
            }

            let appGone = !FileManager.default.fileExists(atPath: appPath.path)

            // 7. Reset the user's privacy permissions — only for an app that is really gone (resetting them
            //    for one that is still installed would silently revoke its Camera/Mic/Disk access).
            if appGone {
                _ = await ProcessRunner.shared.run("/usr/bin/tccutil", ["reset", "All", app.bundleID], timeout: 10)
            }
            self.isUninstalling = false

            if appGone {
                self.installedApps.removeAll { $0.id == app.id }
                // Only clear the detail pane if it still shows this app — the user may have moved on.
                if self.selectedApp?.id == app.id {
                    self.relatedFiles  = []
                    self.excluded      = []
                    self.selectedApp   = nil
                    self.statusMessage = ""
                }
            }

            let names = failures.map { URL(fileURLWithPath: $0).lastPathComponent }
            if failures.isEmpty && appGone {
                var notes: [String] = []
                if skipped > 0 { notes.append("🛡 \(skipped) SIP-protected file(s) skipped — harmless.") }
                if !self.advisoryWarnings.isEmpty { notes.append("ℹ️ Check the advisory panel for manual steps.") }
                completion(true, "✅ \(app.name) completely removed" + (notes.isEmpty ? "" : "\n\n" + notes.joined(separator: "\n")))
            } else if !appGone {
                self.privacyHelpSuggested = true
                completion(false,
                    "❌ \(app.name).app could not be deleted.\n\n" +
                    "• It may still be running — quit it (or Force Kill it in Activity Monitor) and try again.\n" +
                    AppUninstaller.privacyHint)
            } else {
                self.privacyHelpSuggested = true
                let list = Array(Set(names)).sorted().prefix(6).joined(separator: "\n• ")
                completion(false, "⚠️ \(app.name) removed but \(names.count) file(s) could not be deleted:\n\n• \(list)\n\n" +
                                  AppUninstaller.privacyHint)
            }
        }
    }

    // MARK: — Uninstall helpers

    /// Launches the app's own uninstaller. A `.sh` script handed to `NSWorkspace.open` just opens in whatever
    /// editor is registered for shell scripts (Xcode, TextEdit …) — it was never actually run; Terminal does.
    static func runVendorUninstaller(_ url: URL) {
        if url.pathExtension.lowercased() == "sh" {
            let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            if FileManager.default.fileExists(atPath: terminal.path) {
                NSWorkspace.shared.open([url], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
                return
            }
        }
        NSWorkspace.shared.open(url)
    }

    enum PrivacyPane { case appManagement, fullDiskAccess }

    static func openPrivacySettings(_ pane: PrivacyPane) {
        let anchor = pane == .appManagement ? "Privacy_AppBundles" : "Privacy_AllFiles"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// The usual reason a delete is refused on macOS 13+ even with the right owner or a password: privacy
    /// protection of other apps' bundles and data. (Previously reported as "it may still be running".)
    nonisolated static let privacyHint =
        "• macOS may be blocking MacGuard from modifying other apps: allow it under System Settings ▸ " +
        "Privacy & Security ▸ App Management and Full Disk Access, then quit and reopen MacGuard."

    nonisolated private static func serviceLabel(of plist: URL) -> String {
        if let dict = NSDictionary(contentsOf: plist), let label = dict["Label"] as? String, !label.isEmpty {
            return label
        }
        return LeftoverPaths.serviceLabel(forPlistPath: plist.path)
    }

    /// Returns true once no instance is running any more (immediately if none was).
    private func quitRunningApp(_ app: AppBundle) async -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID)
        guard !running.isEmpty else { return true }
        for instance in running { instance.terminate() }
        for _ in 0..<25 {                                   // up to ~5 s of grace
            if running.allSatisfy({ $0.isTerminated }) { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return running.allSatisfy { $0.isTerminated }
    }

    /// Terminates *the user's own* processes whose executable lives inside the app bundle (helpers,
    /// updaters, login items). Far narrower than the old `lsof | kill -9` and `pgrep -f <bundle id>`,
    /// which could kill any process that merely had the folder open or mentioned the id on its command line.
    nonisolated private static func terminateProcesses(insideBundle bundlePath: String) async {
        let prefix = bundlePath.hasSuffix("/") ? bundlePath : bundlePath + "/"
        guard let snapshot = PSParser.snapshotSync() else { return }
        let mine = snapshot.rows.filter {
            $0.uid == getuid() && $0.command.hasPrefix(prefix) && KillGuard.canSignal(pid: $0.pid, ownPID: getpid())
        }
        guard !mine.isEmpty else { return }
        for p in mine { _ = Darwin.kill(p.pid, SIGTERM) }
        try? await Task.sleep(nanoseconds: 600_000_000)
        for p in mine where Darwin.kill(p.pid, 0) == 0 { _ = Darwin.kill(p.pid, SIGKILL) }
        try? await Task.sleep(nanoseconds: 200_000_000)
    }

    /// Runs the root deletion script for `paths` (each re-checked against the safety gate) and returns the
    /// paths that are still present. A cancelled/refused prompt means *everything* stays failed.
    nonisolated private static func runAdminDeletion(paths: [String], targets: [RelatedFile],
                                                     pkgIDs: [String], home: String) async -> [String] {
        let safe = paths.filter { UninstallSafety.isSafeDeletionTarget($0, home: home) }
        guard !safe.isEmpty else { return [] }
        let daemonLabels = targets
            .filter { $0.isLaunchService && safe.contains($0.url.path) && $0.url.path.contains("/LaunchDaemons/") }
            .map { serviceLabel(of: $0.url) }
        let script = UninstallScript.adminScript(paths: safe, daemonLabels: daemonLabels, pkgIDs: pkgIDs)
        let res = await ProcessRunner.shared.runAdminScript(script)
        return res.success ? UninstallScript.parseFailures(res.output) : safe
    }

    /// Tries a plain delete; on failure strips immutable flags / ACLs / xattrs and tries once more.
    /// Returns the paths that are still present.
    nonisolated private static func deleteDirectly(_ paths: [String]) async -> [String] {
        let fm = FileManager.default
        var failed: [String] = []
        for path in paths {
            guard FileProbe.lstatInfo(path).exists else { continue }
            do {
                try fm.removeItem(atPath: path)
            } catch {
                _ = await ProcessRunner.shared.run("/usr/bin/chflags", ["-R", "nouchg", path], timeout: 20)
                _ = await ProcessRunner.shared.run("/bin/chmod",       ["-RN",           path], timeout: 20)
                _ = await ProcessRunner.shared.run("/usr/bin/xattr",   ["-cr",           path], timeout: 20)
                do { try fm.removeItem(atPath: path) } catch { failed.append(path) }
            }
        }
        return failed
    }

    // MARK: — Helpers used by the view

    func totalSizeToFree(for app: AppBundle) -> String {
        RelatedFile.formatSize(includedFiles.reduce(app.appSize) { $0 + $1.spaceSaved })
    }
    func adminFileCount()  -> Int { includedFiles.filter { $0.requiresAdmin   }.count }
    func sipFileCount()    -> Int { relatedFiles.filter { $0.isSIPProtected   }.count }
    func launchSvcCount()  -> Int { includedFiles.filter { $0.isLaunchService }.count }
    func hardLinkedCount() -> Int { includedFiles.filter { $0.hardLinkCount > 1 }.count }
    func iCloudCount()     -> Int { relatedFiles.filter { $0.isICloudEvicted }.count }
}

private extension String {
    var nonEmptyLines: [String] {
        components(separatedBy: "\n")
            .map    { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
