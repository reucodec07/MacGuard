# MacGuard

A production-quality macOS system utility that combines Activity Monitor, App Uninstaller, Login Items Manager, Startup Impact Scorer, and AI-powered Disk Analyzer into a single menu bar app.

Built entirely in Swift using SwiftUI, targeting macOS 13+. Direct distribution (no App Store), no Dock icon, lives in the menu bar.

---

## Screenshots

> Add screenshots here after building

---

## Features

### 🖥 Activity Monitor
Real-time process monitoring using two-sample delta CPU measurement — the same method macOS Activity Monitor uses internally.

- CPU% calculated from cumulative `ps time=` ticks delta between polls (not lifetime average)
- Memory per process is the **physical footprint** (what Activity Monitor's Memory column shows; `proc_pid_rusage`)
  for your own processes, falling back to RSS for others; real thread counts via `libproc`
- **Network**: system-wide download/upload rate and packets/s (from `netstat -ib`, real interfaces only — VPN
  tunnels and bridges would double-count), per-process download/upload rate in the inspector (from `nettop`).
  Sampling runs only while the Activity tab or the menu-bar popover is open; if a tool is missing the card says so
- Load averages under the CPU gauge
- Sparkline history charts (30 samples)
- Sort by CPU, RAM, or Threads
- Hover-reveal Quit button (SIGTERM); Quit / Force Kill in the inspector — only for your own processes
- Auto-kill threshold — a process above the threshold for 3 polls in a row is asked to quit (SIGTERM);
  only if it keeps going is it force-killed. System and developer tools are protected
- 2s foreground polling / 30s background polling (several screens can ask for fast polling at once)
- Real machine-wide CPU % and memory used (from the kernel's host statistics, as Activity Monitor does). The
  kernel's 32-bit tick counters wrap after ~50 days of uptime on a many-core Mac; that is handled instead of
  showing a one-sample 0 %

### 🗑 App Uninstaller
Deep app removal that handles every macOS edge case.

**What it finds:**
- App bundle + all related files via Spotlight (`mdfind`), `pkgutil` receipts, and directory scan
- LaunchAgents and LaunchDaemons
- Privileged helper tools (`/Library/PrivilegedHelperTools`)
- App containers, caches, logs, preferences, saved state
- Crash and diagnostic reports
- App-installed fonts
- Temp caches in `/private/var/folders`

**How it picks leftovers (conservatively):**
- Names are matched against the app's **bundle identifier** (strong), its **exact name** (strong) or
  `Name-…` / `Name …` prefixes (weak — shown, but **unticked by default**). Short generic words never match,
  Apple's own `com.apple.*` files are never claimed for a third-party app, and sibling apps are respected
  (uninstalling Chrome will not take Chrome Canary's data).
- Data kept under a *different* name is found too, but only as a weak (unticked) match: the app's
  `CFBundleName` / executable name (VS Code's data lives in `Code`), a sub-folder of the vendor's shared
  folder (`Application Support/Google/Chrome`; the vendor folder itself is never offered), and anything
  Spotlight turns up in an unusual place. Generic names (`Electron`, `Helper`, `Java` …) are ignored.
- Every row has a checkbox; only ticked rows are deleted. Every path also passes a central safety gate
  (no `/`, `/Library`, `~`, `~/Library`, `/Applications`, SIP paths, `..` tricks …) before anything is removed.

**How it deletes safely:**
- Ask the app to quit and wait (it is **never** force-quit — it may be asking to save your work); its own leftover
  helper processes are then stopped (SIGTERM, then SIGKILL)
- `lsregister -u` (user-level Launch Services deregistration) before the bundle is deleted
- Every LaunchAgent (also those in `/Library/LaunchAgents`) is `launchctl bootout`-ed as **you** before its plist
  goes (prevents launchd re-spawn)
- Everything you are allowed to delete is deleted directly — **no password prompt**
- Only what that could not remove is passed to **one** administrator script (daemons are stopped first,
  `chflags nouchg` / `chmod -RN` / `xattr -cr`, then `rm`); the script reports exactly which paths failed
- `tccutil reset All <bundle id>`; `pkgutil --forget <package id>` for the app's own receipts

**Edge cases handled:**

| Scenario | Fix |
|---|---|
| File handle open | the app and its own helpers are quit first |
| launchd re-spawns daemon | `launchctl bootout/unload/remove` before plist deletion |
| Immutable flag (`uchg`) | `chflags -R nouchg` |
| Quarantine xattr | `xattr -cr` |
| ACL entries | `chmod -RN` |
| App still running | asked to quit and waited for; if it is still open (e.g. "save changes?") nothing is deleted |
| macOS refuses the delete (App Management / Full Disk Access) | detected after the fact; the error says so and offers a button to the right Settings pane. A banner shows when Full Disk Access is off |
| SIP-protected paths | Detected, shown with 🛡 badge, excluded |
| Vendor uninstaller exists | Banner with "Run Official Uninstaller" |
| Gatekeeper App Translocation | Resolved via `realpath()` syscall |
| Read-only volume (DMG) | Detected via `statfs(MNT_RDONLY)` |
| iCloud evicted files | Detected via `ubiquitousItemDownloadingStatusKey` |
| Hard-linked files | `nlink` check — `spaceSaved = 0` for multi-linked *files* (folders are exempt: their link count is not a hard-link count) |
| Shared libraries | `pkgutil --file-info` cross-reference (cached) |
| TCC privacy permissions | `tccutil reset All <bundleID>` |
| Symlinks | `lstat` detection → `rm -f` (not `-rf`) |

### 🔐 Login Items Manager
Full visibility and control over everything that runs at login.

- Parses `sfltool dumpbtm` (real `Type: app (0x2)` / `legacy agent (0x10004)` layout; may need Full Disk Access)
- Always also scans `/Library/LaunchDaemons`, `/Library/LaunchAgents`, `~/Library/LaunchAgents`
- Lists the apps under System Settings ▸ Login Items ▸ **Open at Login** (read through System Events, which asks
  once for Automation permission — a banner explains it if you decline). Switching one off removes it from that
  list; the app itself is untouched
- Shows type (LaunchDaemon / LaunchAgent / Login Item / Background Item) and the owning app
- Enable/disable via `launchctl enable/disable` + `bootstrap/bootout`; results are reported honestly, and the
  on/off state comes from launchd's own override database (`launchctl print-disabled`, plus a plist's own
  `Disabled` key), so it is right immediately — not guessed from "is it loaded right now?"
- Confirmation dialogs for disable / remove / bulk-disable; bulk actions act on the **selected** rows
- LaunchDaemons (root) are handled through one administrator prompt per batch; so is deleting a plist from
  `/Library/LaunchAgents` (unloading it needs no password, deleting it does)
- Items registered by an app through `SMAppService` can't be toggled by other apps — MacGuard sends you to
  System Settings ▸ Login Items instead of pretending
- A banner explains when macOS's Background Task Management list could not be read (it may need Full Disk Access
  or administrator rights); everything in the launchd folders is still listed
- Loads only once per session — guarded against SwiftUI's `onAppear` firing on every tab switch

### ⚡ Startup Impact Scorer
Scores every login item by how much it slows your Mac at login.

**Two-phase scoring:**

*Heuristic (instant, from plist keys):*
- `KeepAlive: true` → +25 pts (always-running, biggest factor)
- `RunAtLoad` → +10 pts
- `StartInterval < 60s` → +15 pts (frequent wakeups)
- `Sockets` → +12 pts (network listener)
- `MachServices` → +8 pts (IPC endpoint)
- Binary size → up to +12 pts (disk I/O at launch)
- Type: LaunchDaemon → +35 pts base

*Live (when process is running):*
- Real-time CPU and RAM from `ProcessMonitor`
- Blended with heuristic score: 60% structural + 40% live behaviour
- Live CPU/RAM pills shown on running processes

**Score levels:** 🟢 Low (0–25) · 🟡 Medium (26–50) · 🟠 High (51–74) · 🔴 Critical (75–100)

### 💽 Disk Analyzer
Two-pass folder scanner with live results.

- **Pass 1:** Directory listing publishes all items immediately — files with real sizes, folders as pending placeholders
- **Pass 2:** `du -skx` runs concurrently (4 threads) per folder, sizes fill in live
- Animated shimmer on pending items, progress bar fills as folders complete
- Horizontal bar chart (top 12 items + "Other" overflow bar)
- Right-click → Reveal in Finder
- Drill-down into folders with breadcrumb navigation (back button, truncation for deep paths, folder icons)
- Volume usage bar showing this folder vs total disk
- Quick-scan shortcuts: Home, Downloads, Documents, Desktop, /Applications, ~/Library

### 🧹 Smart Cleanup (AI-powered)
Two-phase cleanup engine: rule-based classification + optional Claude Haiku review.

**Junk locations (no folder scan needed — the Disk tab's "Clean Junk" button):**
A data-driven catalog (`Logic/JunkCatalog.swift`) looks in the usual places and offers each entry separately:

| What | Where | Pre-ticked? |
|---|---|---|
| App caches | `~/Library/Caches/*` | ✅ yes (system-service caches `com.apple.*` / CloudKit: no) |
| Logs, crash reports | `~/Library/Logs`, `…/CrashReporter` | ✅ yes |
| Xcode build products, simulator caches | `~/Library/Developer/…` | ✅ yes |
| npm cache; Slack / VS Code / Discord caches | `~/.npm/_cacache`, `…/Application Support/<app>/Cache` | ✅ yes (only while that app is closed) |
| **Cookies** — Safari, Chrome, Brave, Edge, Vivaldi, Chromium, Firefox (per profile) | browser data folders | ❌ never — clearing them signs you out of every site; skipped while the browser is open |
| Gradle / Cargo / `~/.cache`, iOS DeviceSupport, saved window state, Mail downloads | various | ❌ no (review first) |
| Old installers (`.dmg/.pkg/.iso` in Downloads, >30 days) | `~/Downloads` | ❌ no |
| Xcode archives, iPhone/iPad backups | `~/Library/…` | ❌ no — may be the only copy |

Only ticked items are touched, items go to the Trash (nothing is permanent unless you separately confirm it), and every
path passes the same deletion gate as the uninstaller. Items of an app that is running are skipped, with a note.

**Phase 1 — Rule engine (instant):**

Classifies items by path convention, extension, size, and last-accessed date:

| Path pattern | Category | Safety |
|---|---|---|
| `/Library/Caches/` | Cache | ✅ Safe |
| `/Library/Logs/` | Log | ✅ Safe |
| `node_modules/`, `.gradle/caches/` | Cache | ✅ Safe |
| `/tmp/`, `*.tmp` | Temporary | ✅ Safe |
| `~/Downloads/` >10MB | Download | ⚠️ Caution |
| Large `.mov/.mp4/.dmg` >100MB | Large Media | ⚠️ Caution |
| `/Application Support/` >50MB | App Data | 🔴 Review |

**Confidence scoring (0–100)** per item from three signals:
- Path certainty: `/Library/Caches/` = 50 pts, App Support = 10 pts
- Last-accessed recency: 2+ years = +30 pts, this week = +0 pts
- Filename risk: "backup", "passport", "invoice" → −20 pts

**Phase 2 — Claude Haiku review (optional, ~1–2s):**

Up to 30 of the top suggestions are reviewed (the manifest sent is capped at 15). Paths are sent with your home
folder collapsed to `~`; file contents are never sent.

The AI is an *advisor*, not an authority — enforced in code and unit-tested:
- it can **drop** a suggestion or make it **more cautious**, never less
- it can never raise a confidence score (so it cannot unlock *Permanent Delete*)
- extra paths it proposes must exist, pass the same deletion safety gate, are never "safe" and are never pre-staged
- model text is sanitised before it is shown; a truncated reply still yields all complete elements

AI-enhanced items are marked ✦.

**Staging board UX:**
- Safe items auto-staged on open
- Active-process containers confidence-capped at 45 (never auto-stage)
- Move to Trash button (always recoverable)
- Permanent delete button — only for items with confidence ≥ 90% (in practice: caches untouched for 2+ years),
  requires typing "DELETE"
- Retry logic: strips `chflags nouchg` + `xattr -cr` before second attempt
- App containers are classified "be careful", never auto-staged, and never force-closed — if an app is using
  one you are told to quit it

---

## Architecture

```
MacGuard/
├── Package.swift
├── Resources/Info.plist           # bundle identity (LSUIElement menu-bar app)
├── scripts/
│   ├── build_app.sh               # builds MacGuard.app (bundle + ad-hoc codesign)
│   ├── portable_check.sh          # compiles + tests the Foundation-only logic (works on Linux too)
│   └── ci.sh
├── Sources/MacGuard/
│   ├── main.swift                 # AppDelegate, main menu, windows, activation policy
│   ├── MenuBarController.swift    # NSStatusItem, NSPopover (+ right-click menu)
│   ├── Logic/                     # Foundation-only, unit-tested anywhere:
│   │   ├── ProcessParsing.swift   #   ps parsing, system CPU/memory math, auto-kill policy
│   │   ├── BTMParsing.swift       #   `sfltool dumpbtm` parser
│   │   ├── AppIndex.swift         #   bundle-id → .app index
│   │   ├── LeftoverMatching.swift #   which files belong to an uninstalled app
│   │   ├── UninstallScript.swift  #   deletion safety gate + root deletion script
│   │   ├── LaunchctlScripts.swift #   root scripts for LaunchDaemons
│   │   ├── CleanupModel/Rules/AIMerge.swift   # Smart Cleanup rules + AI safety clamps
│   │   └── AppLog.swift
│   ├── ProcessRunner.swift        # subprocess runner (timeouts, cancellation, admin scripts)
│   ├── ProcessMonitor.swift / ProcessMonitorView.swift / ProcessInspector.swift
│   ├── AppUninstaller.swift / UninstallerView.swift
│   ├── LoginItemsManager.swift / LoginItemsView.swift / LoginItemManager.swift (launch-at-login)
│   ├── StartupScorer.swift / StartupImpactView.swift / StartupImpactInspector.swift
│   ├── Diskanalyzer.swift / Diskanalyzerview.swift / DiskItemInspector.swift
│   ├── CleanupEngine.swift / CleanupAI.swift / Cleanupview.swift
│   └── SettingsManager / SettingsView / NotificationManager / KeychainItem / DesignSystem …
└── Tests/MacGuardTests/
    ├── Portable/…                 # run by scripts/portable_check.sh (Linux or macOS)
    └── …                          # need macOS (SMAppService, AppKit)
```

---

## Technical Decisions

### CPU Measurement
`ps -axo pcpu=` gives a **lifetime average** since process start — useless for real-time monitoring. MacGuard uses `ps -axo pid=,time=,rss=,wq=,uid=,comm=` to get cumulative CPU seconds, stores them per PID, then computes:

```
cpu% = (delta_cpu_seconds / elapsed_wall_seconds) × 100      # % of one core, like Activity Monitor
```

(`uid=` rather than `user=` because macOS truncates user names to 8 characters; `nlwp` is a Linux keyword and does not exist on macOS.)
First poll always shows 0% (no previous sample) — accurate values appear from the second poll. Machine-wide CPU comes
from `host_statistics(HOST_CPU_LOAD_INFO)` deltas and memory from `host_statistics64` (App + Wired + Compressed).

### Privilege Escalation
A private (0700) temp script is run through `/usr/bin/osascript` with `do shell script … with administrator privileges`
(`mkstemps`, not `mkstemp` — a template ending in `.sh` makes `mkstemp` fail, which silently broke every admin action
in earlier versions). The wrapper is `bash script; rc=$?; rm -f script; exit $rc`, so a failing script is a failing
action. A child process is used instead of `NSAppleScript` because it can be awaited, timed out and cancelled and
is not tied to a thread. Admin rights are requested only when something genuinely cannot be done as the user.
**Not** migrated to `SMJobBless` (deprecated) or `SMAppService` (requires System Settings approval UX). Migrate only when:
- Adding App Sandbox entitlement
- Submitting to App Store
- Wanting a persistent root helper (avoids re-prompting per uninstall)

### Popover Anchoring
`NSPopover.behavior = .transient`, with `popover.delegate` assigned so fast polling follows the popover's real visibility. After `popover.show(relativeTo:of:preferredEdge:)`, **never call `makeKey()`** on the popover's window — it detaches the popover from its anchor and floats it to screen centre.

### Translocation Resolution
`SecTranslocateCreateOriginalPathForURL` is explicitly unsupported for third-party use. MacGuard uses `realpath()` syscall which resolves the bind-mount macOS uses for Gatekeeper App Translocation.

### Keychain Checking
Every approach — `dump-keychain`, `find-generic-password`, `SecItemCopyMatching` — can trigger macOS auth prompts. No CLI or framework path reads keychain entries without risking a prompt. The keychain advisory was removed entirely.

### Login Items `onAppear` Guard
SwiftUI's `onAppear` fires on every sidebar selection change, and the sidebar re-creates the detail view each
time. The Login Items / Startup / Uninstaller / Disk / Cleanup models are therefore shared singletons and the
views only load when nothing has been loaded yet:
```swift
.onAppear {
    if !manager.hasLoadedOnce && !manager.isLoading { manager.refresh() }
}
```

### sfltool + Full Disk Access
`sfltool dumpbtm` may return nothing without Full Disk Access (or root). MacGuard does not depend on it: the launchd folders are always scanned and the "Open at Login" apps come from System Events. Granting Full Disk Access only takes effect after MacGuard is quit and reopened.

### DiskAnalyzer Cancellation
Uses `private var scanGeneration: Int` incremented on each new scan. Every async operation checks `scanGeneration == gen` before publishing. `DispatchWorkItem` cancellation was abandoned — inverted guard logic caused scans to exit immediately.

---

## Requirements

- macOS 13.0+
- Xcode 15+ (or just the Command Line Tools: `xcode-select --install`)
- Swift 5.9+
- Anthropic API key (optional — required only for Smart Cleanup AI enhancement)

---

## Building

```bash
git clone https://github.com/reucodec07/MacGuard.git
cd MacGuard

scripts/build_app.sh --run          # builds build/MacGuard.app (release, ad-hoc signed) and launches it
scripts/build_app.sh --install      # …and copies it to /Applications
UNIVERSAL=1 scripts/build_app.sh    # arm64 + x86_64
```

**Run the app bundle, not the bare binary.** `swift run` / `.build/release/MacGuard` has no `Info.plist` and no
bundle identifier, so macOS notifications, "Launch at login" (`SMAppService`) and Keychain access control cannot
work from it. `build_app.sh` wraps the binary in a proper `.app` (`Resources/Info.plist`) and signs it ad hoc.

Because the signature is ad hoc it changes on every build, so macOS may ask again whether MacGuard may use its
Keychain item after you rebuild. Sign with a stable identity (`SIGN_IDENTITY="Developer ID Application: …"`) to avoid that.

### Permissions you may be asked for
- **Full Disk Access** (System Settings ▸ Privacy & Security) — complete Login Items (BTM) data, and scanning
  folders such as `~/Library/Mail`. Everything still works without it, with less detail.
- **Automation (System Events)** — to list and remove your "Open at Login" apps. Declining only hides those.
- **App Management** — macOS 13+ may require it before MacGuard can delete another app.
- **Administrator password** — only when something truly needs root (LaunchDaemons, files in `/Library`).
- **Notifications** — only if you enable CPU/RAM alerts.

### Where things are stored
- Settings: `UserDefaults` (`com.macguard.MacGuard`).
- Anthropic key: macOS Keychain (service `MacGuard`), read lazily the first time it is needed — not at launch.
- Nothing is written anywhere else; MacGuard keeps no logs or caches of its own.

### Smart Cleanup AI key
Open **Settings ▸ AI Insights**, paste your Anthropic API key, and leave *Remember API Key* on to store it in the
macOS Keychain (turn it off to keep it in memory only). No source edits are needed. Leave the key empty to use
only the on-device rule engine.

### Trying the auto-kill

`scripts/cpu_hog.sh` burns CPU on purpose: enable **Settings ▸ Auto-Kill** (threshold ~50 %), run the script, and
MacGuard asks the busy `bash` process to quit after ~3 polls (SIGTERM first, SIGKILL only if it persists).

### Tests

```bash
swift test                      # full suite (macOS)
scripts/portable_check.sh       # Foundation-only logic: parsers, safety gates, process runner — runs on Linux too
```

---

## Known Limitations

| Area | Limitation |
|---|---|
| Keychain entries | No CLI/API path reads keychain without triggering auth prompts — advisory removed |
| SMLoginItem deregistration | Cannot unregister another app's `SMAppService` entries without `sfltool resetbtm` (clears all apps) |
| System Extensions | Require SIP disabled + Recovery Mode — flagged, not automated |
| Kernel Extensions | `kextunload` attempted but full removal requires reboot |
| Network Extensions | Require manual removal in System Settings |
| APFS snapshots | Deleted files remain recoverable until snapshot expires — user warned |
| Local Items keychain | Not accessible via any API without user-facing auth prompt |
| Administrator scripts | `osascript` escalation is not App Sandbox-safe — see Technical Decisions above |
| App icon | `Resources/AppIcon.png` is the master (regenerate with `scripts/make_icon_master.py`); `build_app.sh` turns it into the `.icns` |
| Window at startup | Opens when you launch MacGuard; skipped automatically when macOS starts it at login (Settings ▸ Startup also has a switch) |
| `sfltool dumpbtm` | May need Full Disk Access / root for the complete Background Task Management list; the launchd folders are always scanned |

---

## Contributing

### Project Structure Notes for Contributors

**Adding a new Uninstaller scan layer:**
`LeftoverScanner.scan(app:installedBundleIDs:)` (in `AppUninstaller.swift`) runs three layers: the usual Library folders (plus the per-user temp/cache dirs), a Spotlight name search, and installer receipts. Add another by producing candidate paths and passing each through `consider(_:source:strength:…)` — it applies the strict `LeftoverMatcher`, the deletion safety gate (`UninstallSafety`) and de-duplication for you. New matching rules belong in `Logic/LeftoverMatching.swift` with a test in `Tests/MacGuardTests/Portable/`.

**Adding a new Startup Impact heuristic:**
`StartupScorer.heuristicScore()` is a simple additive scoring function. Add new plist key checks in the `guard let plistURL` block. Score contributions should sum to ≤ 100 across all signals.

**Adding a new Cleanup category:**
1. Add the case to `CleanupCategory` in `Logic/CleanupModel.swift`
2. Add the detection rule in `CleanupRules.classify()` (`Logic/CleanupRules.swift`) and a confidence entry in `CleanupRules.confidence()`
3. Add a colour in `CleanupView.colorFor()`
4. Add tests in `Tests/MacGuardTests/Portable/CleanupSafetyTests.swift`

**Changing what the AI may do:**
`CleanupAIMerge.merge()` (`Logic/CleanupAIMerge.swift`) is the single place where AI feedback is applied. It is deliberately advisory-only — it can drop a suggestion or make it more cautious, never raise safety or confidence — and `AIMergeInvariantTests` enforces that over randomized hostile responses. Keep those invariants when changing it.

**Replacing the `osascript` admin escalation with a privileged helper:**
All root work goes through `ProcessRunner.runAdminScript(_:)`, and the scripts are built in `Logic/UninstallScript.swift` and `Logic/LaunchctlScripts.swift` (pure, tested). A helper (SMAppService + XPC) would replace `runAdminScript`'s transport only; the script builders and the safety gate stay as they are.

### Pull Request Guidelines

- Read the file you're changing completely before editing
- Surgical patches over full rewrites
- Every edge case listed in the Uninstaller table should remain covered
- Test on both Intel and Apple Silicon if possible
- `swift build -c release` must pass with zero warnings
- Put new parsing / policy / safety logic in `Sources/MacGuard/Logic/` (Foundation only) with a test in
  `Tests/MacGuardTests/Portable/`, and keep `scripts/portable_check.sh` green

---

## License

MIT License — see LICENSE file.

---

## Acknowledgements

Built with Swift, SwiftUI, and AppKit. AI cleanup enhancement powered by Claude (Anthropic). No third-party dependencies.
