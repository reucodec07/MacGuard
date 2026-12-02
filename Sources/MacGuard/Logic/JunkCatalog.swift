import Foundation

// MARK: — Where macOS junk lives
//
// A data-driven list of places that routinely fill up with things nobody needs — app caches, logs,
// browser cookies, build products, old installers — and the rules for turning each place into
// individual, separately-deletable candidates. Pure functions over "what is in this folder", so the
// whole catalog is tested against a real directory tree on any platform. The macOS engine adds
// sizes, running-app checks and the Trash.
//
// Safety model (unchanged): only `.safe` candidates are ticked for the user. Cookies, backups, build
// archives and anything that belongs to a system service are offered but never pre-ticked, and every
// path still has to pass `UninstallSafety.isSafeDeletionTarget` before it is even listed.

struct JunkTarget: Equatable {
    enum Mode: Equatable {
        case children                                   // every direct child of `path` is one candidate
        case itself                                     // `path` (a file or folder) is one candidate
        case profileFiles([String])                     // for each sub-folder of `path`: these relative files
        case oldFiles(extensions: [String], minAgeDays: Int)   // direct child files of `path`, untouched for N days
    }

    let id: String
    let title: String
    let path: String                // absolute, or starting with "~/"
    let mode: Mode
    let category: CleanupCategory
    let safety: SafetyLevel
    let reason: String
    /// Apps that must be closed first (deleting a live app's cache / cookie database is asking for trouble).
    let appBundleIDs: [String]
    let appName: String?
    /// Candidates smaller than this are not worth listing.
    let minSize: Int64

    init(id: String, title: String, path: String, mode: Mode, category: CleanupCategory, safety: SafetyLevel,
         reason: String, appBundleIDs: [String] = [], appName: String? = nil, minSize: Int64 = 1_048_576) {
        self.id = id; self.title = title; self.path = path; self.mode = mode; self.category = category
        self.safety = safety; self.reason = reason; self.appBundleIDs = appBundleIDs; self.appName = appName
        self.minSize = minSize
    }
}

struct JunkCandidate: Equatable {
    let path: String
    let title: String
    let target: JunkTarget
    let safety: SafetyLevel
    let reason: String
}

enum JunkCatalog {

    // MARK: The list

    static func targets(home: String) -> [JunkTarget] {
        let lib = "~/Library"
        var t: [JunkTarget] = [
            JunkTarget(id: "user-caches", title: "App caches", path: "\(lib)/Caches", mode: .children,
                       category: .cache, safety: .safe,
                       reason: "App cache — rebuilt automatically the next time the app needs it"),
            JunkTarget(id: "user-logs", title: "Logs", path: "\(lib)/Logs", mode: .children,
                       category: .log, safety: .safe,
                       reason: "Application logs — apps create new ones as needed"),
            JunkTarget(id: "crash-reports", title: "Crash reports", path: "\(lib)/Application Support/CrashReporter",
                       mode: .children, category: .log, safety: .safe,
                       reason: "Old crash reports — only useful if you are chasing a crash"),
            JunkTarget(id: "saved-state", title: "Saved window state", path: "\(lib)/Saved Application State",
                       mode: .children, category: .temp, safety: .caution,
                       reason: "Windows and documents apps reopen at launch — harmless to clear, but they will start fresh",
                       minSize: 262_144),

            // ── Developer ──
            JunkTarget(id: "xcode-derived", title: "Xcode build products", path: "\(lib)/Developer/Xcode/DerivedData",
                       mode: .children, category: .developer, safety: .safe,
                       reason: "Xcode build products and indexes — rebuilt on the next build (which will be slower)",
                       appBundleIDs: ["com.apple.dt.Xcode"], appName: "Xcode"),
            JunkTarget(id: "simulator-caches", title: "Simulator caches", path: "\(lib)/Developer/CoreSimulator/Caches",
                       mode: .children, category: .developer, safety: .safe,
                       reason: "iOS Simulator caches — rebuilt on demand"),
            JunkTarget(id: "xcode-devicesupport", title: "iOS device support", path: "\(lib)/Developer/Xcode/iOS DeviceSupport",
                       mode: .children, category: .developer, safety: .caution,
                       reason: "Debug symbols for iOS versions — downloaded again the next time you connect such a device"),
            JunkTarget(id: "xcode-archives", title: "Xcode archives", path: "\(lib)/Developer/Xcode/Archives",
                       mode: .children, category: .developer, safety: .review,
                       reason: "App archives — you may need them to symbolicate crashes or re-submit a build"),
            JunkTarget(id: "npm-cache", title: "npm cache", path: "~/.npm/_cacache", mode: .itself,
                       category: .developer, safety: .safe, reason: "npm download cache — fetched again when needed"),
            JunkTarget(id: "gradle-cache", title: "Gradle cache", path: "~/.gradle/caches", mode: .itself,
                       category: .developer, safety: .caution,
                       reason: "Gradle dependencies — downloaded again, which makes the next build slow"),
            JunkTarget(id: "cargo-cache", title: "Cargo registry cache", path: "~/.cargo/registry/cache", mode: .itself,
                       category: .developer, safety: .caution, reason: "Crate archives — downloaded again on the next build"),
            JunkTarget(id: "dot-cache", title: "~/.cache", path: "~/.cache", mode: .children,
                       category: .developer, safety: .caution,
                       reason: "Command-line tool cache (pip, model downloads …) — re-downloaded when needed, which can be large"),

            // ── Chat / editor caches inside Application Support ──
            JunkTarget(id: "slack-cache", title: "Slack cache", path: "\(lib)/Application Support/Slack/Cache", mode: .itself,
                       category: .cache, safety: .safe, reason: "Slack's web cache — rebuilt automatically",
                       appBundleIDs: ["com.tinyspeck.slackmacgap"], appName: "Slack"),
            JunkTarget(id: "slack-code-cache", title: "Slack code cache", path: "\(lib)/Application Support/Slack/Code Cache", mode: .itself,
                       category: .cache, safety: .safe, reason: "Slack's compiled-code cache — rebuilt automatically",
                       appBundleIDs: ["com.tinyspeck.slackmacgap"], appName: "Slack"),
            JunkTarget(id: "slack-sw-cache", title: "Slack service-worker cache", path: "\(lib)/Application Support/Slack/Service Worker/CacheStorage",
                       mode: .itself, category: .cache, safety: .safe, reason: "Slack's offline cache — rebuilt automatically",
                       appBundleIDs: ["com.tinyspeck.slackmacgap"], appName: "Slack"),
            JunkTarget(id: "vscode-cache", title: "VS Code cache", path: "\(lib)/Application Support/Code/Cache", mode: .itself,
                       category: .cache, safety: .safe, reason: "VS Code's web cache — rebuilt automatically",
                       appBundleIDs: ["com.microsoft.VSCode"], appName: "VS Code"),
            JunkTarget(id: "vscode-cached-data", title: "VS Code cached data", path: "\(lib)/Application Support/Code/CachedData", mode: .itself,
                       category: .cache, safety: .safe, reason: "VS Code's compiled-code cache — rebuilt automatically",
                       appBundleIDs: ["com.microsoft.VSCode"], appName: "VS Code"),
            JunkTarget(id: "vscode-code-cache", title: "VS Code code cache", path: "\(lib)/Application Support/Code/Code Cache", mode: .itself,
                       category: .cache, safety: .safe, reason: "VS Code's compiled-code cache — rebuilt automatically",
                       appBundleIDs: ["com.microsoft.VSCode"], appName: "VS Code"),
            JunkTarget(id: "discord-cache", title: "Discord cache", path: "\(lib)/Application Support/discord/Cache", mode: .itself,
                       category: .cache, safety: .safe, reason: "Discord's media cache — downloaded again when needed",
                       appBundleIDs: ["com.hnc.Discord"], appName: "Discord"),
            JunkTarget(id: "discord-code-cache", title: "Discord code cache", path: "\(lib)/Application Support/discord/Code Cache", mode: .itself,
                       category: .cache, safety: .safe, reason: "Discord's compiled-code cache — rebuilt automatically",
                       appBundleIDs: ["com.hnc.Discord"], appName: "Discord"),

            // ── Cookies (never pre-ticked: clearing them signs you out of every site) ──
            JunkTarget(id: "cookies-safari", title: "Safari cookies", path: "\(lib)/Cookies/Cookies.binarycookies", mode: .itself,
                       category: .cookies, safety: .caution,
                       reason: "Cookies — deleting them signs you out of websites and resets site preferences",
                       appBundleIDs: ["com.apple.Safari"], appName: "Safari", minSize: 1),
            JunkTarget(id: "cookies-safari-container", title: "Safari cookies",
                       path: "\(lib)/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies", mode: .itself,
                       category: .cookies, safety: .caution,
                       reason: "Cookies — deleting them signs you out of websites and resets site preferences",
                       appBundleIDs: ["com.apple.Safari"], appName: "Safari", minSize: 1),
            JunkTarget(id: "cookies-firefox", title: "Firefox cookies", path: "\(lib)/Application Support/Firefox/Profiles",
                       mode: .profileFiles(["cookies.sqlite"]), category: .cookies, safety: .caution,
                       reason: "Cookies — deleting them signs you out of websites",
                       appBundleIDs: ["org.mozilla.firefox"], appName: "Firefox", minSize: 1),
        ]
        for browser in chromiumBrowsers {
            t.append(JunkTarget(id: "cookies-" + browser.id, title: "\(browser.name) cookies",
                                path: "\(lib)/Application Support/\(browser.dataFolder)",
                                mode: .profileFiles(["Network/Cookies", "Cookies"]), category: .cookies, safety: .caution,
                                reason: "Cookies — deleting them signs you out of websites",
                                appBundleIDs: [browser.bundleID], appName: browser.name, minSize: 1))
        }

        // ── Other things that pile up ──
        t += [
            JunkTarget(id: "old-installers", title: "Old installers", path: "~/Downloads",
                       mode: .oldFiles(extensions: ["dmg", "pkg", "iso"], minAgeDays: 30), category: .download, safety: .caution,
                       reason: "Installer older than 30 days — the app it installed is already on your Mac (check you don't need it again)",
                       minSize: 1_048_576),
            JunkTarget(id: "mail-downloads", title: "Mail downloads", path: "\(lib)/Containers/com.apple.mail/Data/Library/Mail Downloads",
                       mode: .children, category: .download, safety: .caution,
                       reason: "Attachments Mail opened — the originals stay in the message",
                       appBundleIDs: ["com.apple.mail"], appName: "Mail"),
            JunkTarget(id: "ios-backups", title: "iPhone / iPad backups", path: "\(lib)/Application Support/MobileSync/Backup",
                       mode: .children, category: .backup, safety: .review,
                       reason: "Device backup — may be the only copy of that device's data. Delete only backups you are sure you don't need"),
        ]
        return t.map { resolved($0, home: home) }
    }

    private static let chromiumBrowsers: [(id: String, name: String, dataFolder: String, bundleID: String)] = [
        ("chrome",   "Chrome",   "Google/Chrome",             "com.google.Chrome"),
        ("brave",    "Brave",    "BraveSoftware/Brave-Browser", "com.brave.Browser"),
        ("edge",     "Edge",     "Microsoft Edge",            "com.microsoft.edgemac"),
        ("vivaldi",  "Vivaldi",  "Vivaldi",                   "com.vivaldi.Vivaldi"),
        ("chromium", "Chromium", "Chromium",                  "org.chromium.Chromium"),
    ]

    /// `~/…` → absolute.
    static func resolved(_ target: JunkTarget, home: String) -> JunkTarget {
        guard target.path.hasPrefix("~/") else { return target }
        return JunkTarget(id: target.id, title: target.title, path: home + String(target.path.dropFirst(1)),
                          mode: target.mode, category: target.category, safety: target.safety, reason: target.reason,
                          appBundleIDs: target.appBundleIDs, appName: target.appName, minSize: target.minSize)
    }

    // MARK: Per-child rules

    /// Apple's own caches that are plain caches. Everything else under `com.apple.*` belongs to a system
    /// service (iCloud sync, Mail, Photos analysis, downloads in progress …) and is offered but not ticked.
    static let appleCachesSafeToClear: Set<String> = [
        "com.apple.safari", "com.apple.quicklook.thumbnailcache", "com.apple.iconservices", "com.apple.helpd",
        "com.apple.dt.xcode", "com.apple.python", "com.apple.parsecd",
    ]

    private static func childVerdict(for target: JunkTarget, childName: String) -> (safety: SafetyLevel, reason: String) {
        if target.id == "user-caches" {
            let lower = childName.lowercased()
            if lower == "cloudkit" || (lower.hasPrefix("com.apple.") && !appleCachesSafeToClear.contains(lower)) {
                return (.caution, "Cache of a macOS service — usually fine to clear, but it can mean a re-sync, so review it first")
            }
        }
        return (target.safety, target.reason)
    }

    // MARK: Enumeration

    /// Turns one target into candidates. Every closure is a plain read of the file system, so tests can
    /// feed a real temporary tree. Paths that fail the deletion safety gate never appear.
    static func candidates(for target: JunkTarget, home: String,
                           list: (String) -> [String]?,
                           exists: (String) -> Bool,
                           isDirectory: (String) -> Bool,
                           ageDays: (String) -> Int?) -> [JunkCandidate] {
        func join(_ a: String, _ b: String) -> String { a.hasSuffix("/") ? a + b : a + "/" + b }
        func make(_ path: String, _ title: String, _ verdict: (safety: SafetyLevel, reason: String)) -> JunkCandidate? {
            guard UninstallSafety.isSafeDeletionTarget(path, home: home) else { return nil }
            return JunkCandidate(path: path, title: title, target: target, safety: verdict.safety, reason: verdict.reason)
        }
        let base = (target.safety, target.reason)
        var out: [JunkCandidate] = []

        switch target.mode {
        case .itself:
            if exists(target.path), let c = make(target.path, target.title, base) { out.append(c) }

        case .children:
            for name in (list(target.path) ?? []).sorted() where !name.hasPrefix(".") {
                if let c = make(join(target.path, name), name, childVerdict(for: target, childName: name)) { out.append(c) }
            }

        case .profileFiles(let files):
            for profile in (list(target.path) ?? []).sorted() where !profile.hasPrefix(".") {
                let profilePath = join(target.path, profile)
                guard isDirectory(profilePath) else { continue }
                for file in files {
                    let path = join(profilePath, file)
                    if exists(path), let c = make(path, "\(target.title) — \(profile)", base) {
                        out.append(c)
                        break           // "Network/Cookies" supersedes the pre-2022 "Cookies": one per profile
                    }
                }
            }

        case .oldFiles(let extensions, let minAge):
            let wanted = Set(extensions.map { $0.lowercased() })
            for name in (list(target.path) ?? []).sorted() where !name.hasPrefix(".") {
                let path = join(target.path, name)
                guard !isDirectory(path),
                      wanted.contains((name as NSString).pathExtension.lowercased()),
                      (ageDays(path) ?? 0) >= minAge,
                      let c = make(path, name, base) else { continue }
                out.append(c)
            }
        }
        return out
    }
}
