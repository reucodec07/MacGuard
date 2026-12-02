# MacGuard — first-run checklist for a real Mac

MacGuard has been built and tested only on Linux (the portable logic: 167 tests) and type-checked against
stand-in Apple frameworks. **Nobody has run it on macOS yet.** This list goes from "can't hurt anything" to
"deletes things", so you find problems cheaply. Do it top to bottom and stop at the first thing that looks wrong.

**Stop rule:** if anything is removed, unloaded or killed that was *not* shown and ticked beforehand, stop,
restore it (Trash ▸ *Put Back*, or Time Machine), and report it. That is the most serious kind of bug.

---

## 0 · Before you start

- [ ] **Backup.** A current Time Machine backup (or at least your important folders copied elsewhere).
- [ ] **Where to test.** Best: a spare Mac, a VM, or a second macOS user account. Acceptable: your main account,
      but then do *only* sections 1–2 until you trust it.
- [ ] **Tools.** macOS 13 or later; `xcode-select --install` (Command Line Tools, Swift 5.9+).
- [ ] **Build.** `git clone https://github.com/reucodec07/MacGuard && cd MacGuard && scripts/build_app.sh`
      — expected: ends with a `build/MacGuard.app`. **If it fails to compile, stop** and send me the first
      ~20 error lines: the SwiftUI code has never been compiled.
- [ ] **Unit tests.** `swift test` — expected: all pass. (A few macOS tests create throw-away files under
      `~/Library/Caches` and `/tmp` and delete them again.)
- [ ] **First launch.** The app is ad-hoc signed, not notarized: right-click `build/MacGuard.app` ▸ *Open* ▸ *Open*
      (or *System Settings ▸ Privacy & Security ▸ Open Anyway*). Expected: a shield icon in the menu bar,
      **no Dock icon** until you open a window.

## 1 · Looking only (nothing can change)

### Menu bar
- [ ] Left-click the icon → popover with CPU, RAM, a network row (↓ ↑ rates, packets/s), top 5 processes.
- [ ] Right-click the icon → *Open MacGuard*, *Settings…*, *Quit MacGuard* all work.
- [ ] Hover a process row: a ✕ Quit button replaces its numbers (don't click). Right-click a row: *Quit …* is in the menu.

### Activity tab (⌘1)
- [ ] **CPU:** the "System CPU" gauge is within a few points of Apple's Activity Monitor; the "Load" line matches `uptime`.
- [ ] **Burn some CPU:** `scripts/cpu_hog.sh` in Terminal. A `bash` process climbs to ~100 % within a few seconds
      and drops back after Ctrl-C. (Don't enable Auto-Kill yet.)
- [ ] **Memory:** pick an app of yours (Safari/Chrome/Terminal) — its MB is roughly the "Memory" column in Apple's
      Activity Monitor (±10 %). Root-owned processes may show a different (RSS) figure; that is expected.
- [ ] **Network card:** start a download or speed test → ↓ rate rises, packets/s non-zero; stop it → falls to ~0.
      With a VPN on, the numbers are **not doubled** compared with Activity Monitor's Network tab.
- [ ] **Per-process network:** select the downloading app → inspector shows *Network ↓ / ↑* within ~10 s.
      *If it never appears, note it* (`nettop -P -d -L 2 -s 1 -x -J bytes_in,bytes_out` in Terminal — send me the output).
- [ ] Sort (CPU / RAM / Threads), search (⌘F), refresh (⌘R), pause/resume, "Show N" menu, ⌘1…⌘6 switch tabs.
- [ ] Close the Activity tab and the popover, then in Terminal: `pgrep -fl "nettop|netstat"` → **nothing** should be running.

### Startup tab, Disk tab
- [ ] Startup: items listed with scores; selecting one opens details. Don't press *Disable*.
- [ ] Disk: scan `~/Downloads` → sizes match Finder's *Get Info* roughly; *Cancel* stops a scan in progress;
      breadcrumb / back arrow navigate; the volume gauge matches Finder. Don't open Clean Junk / Smart Cleanup yet.

### Login Items tab
- [ ] First open: macOS asks whether MacGuard may control **System Events** → click *Allow*.
      Expected: the apps under *System Settings ▸ General ▸ Login Items ▸ Open at Login* appear (type "Login Item").
- [ ] Compare the list with System Settings: nothing important missing. (Apple's own launchd services under
      `/System/Library` are deliberately hidden.)
- [ ] Switch states match launchd: `launchctl print-disabled gui/$(id -u)` — anything shown "off" appears there.
- [ ] (Optional) System Settings ▸ Privacy & Security ▸ Automation ▸ turn MacGuard off, press ⌘R → an info banner
      explains the "Open at Login" list is unavailable. Turn it back on.

### Uninstaller tab (list only)
- [ ] The app list fills in; sizes appear within a minute; search works; the count line says "N apps found".
- [ ] Select an app you know well. Within a few seconds a leftover list appears. For **every ticked row**: hover for the full
      path / right-click ▸ *Reveal in Finder* and confirm it really belongs to that app.
      Rows marked **WEAK MATCH** must start **unticked**. Nothing ticked should be a shared folder
      (`~/Library/Application Support` itself, a vendor folder like `…/Google`, `/Library`, your home).
- [ ] Select **MacGuard** itself → a red "cannot uninstall itself" banner and a disabled Uninstall button.
- [ ] *Do not press Uninstall yet.*

### Settings
- [ ] Opens (⌘,). Leave everything off for now.

## 2 · Reversible changes (low risk)

- [ ] **Launch at login:** *Settings ▸ Startup* → switch on → it appears in System Settings ▸ Login Items; switch off → gone.
- [ ] **Alerts:** switch on → macOS asks for notification permission → *Send a test alert* shows a banner.
      Denying shows an explanatory banner instead of a switch that silently flips back.
- [ ] **Quit / Force Kill (use a throw-away app, e.g. TextEdit):**
  - [ ] Inspector ▸ *Quit Process* → toast "Asked TextEdit to quit"; the app quits (or asks to save).
  - [ ] *Force Kill* → a confirmation dialog first. *Cancel* does nothing; *Force Kill* ends it.
  - [ ] A root-owned process (e.g. `launchd` is protected; pick any `root` row) → both buttons disabled with an explanation.
- [ ] **Auto-Kill (last, and only with the CPU hog):** Settings ▸ Auto-Kill ▸ on (a confirmation appears) ▸ threshold 50 %.
      `scripts/cpu_hog.sh` → after ~3 polls (~6 s) it is asked to quit. Then **switch Auto-Kill off again.**

### A harmless LaunchAgent to test Login Items changes
Create a dummy agent that just runs `/usr/bin/true`:

```bash
cat > ~/Library/LaunchAgents/com.macguard.test.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.macguard.test</string>
  <key>ProgramArguments</key><array><string>/usr/bin/true</string></array>
  <key>RunAtLoad</key><true/>
</dict></plist>
EOF
```

- [ ] Login Items ▸ (⌘R) → `com.macguard.test` appears (Launch Agent, on).
- [ ] Toggle it **off** → confirmation → *Disable*. Expect a ✅ toast, and `launchctl print-disabled gui/$(id -u) | grep macguard` shows `disabled`.
- [ ] Toggle it **on** → ✅; the grep now shows `enabled` (or no line).
- [ ] Right-click ▸ *Remove…* → confirm → the file `~/Library/LaunchAgents/com.macguard.test.plist` is gone.
- [ ] **System-wide variant (tests the password prompt):**
      `sudo cp` the same file to `/Library/LaunchAgents/com.macguard.test2.plist` (edit the Label to `com.macguard.test2`),
      then in MacGuard *Remove…* → **one** administrator password prompt → the file is gone. Cancel the prompt once to confirm a
      refusal is reported as a failure, not success.
- [ ] **"Open at Login" removal (throw-away app):** add TextEdit under System Settings ▸ Open at Login → it appears in MacGuard →
      switch it off → confirmation "Remove from Login Items?" → it disappears from System Settings; the app itself is untouched.

## 3 · Things that delete (use throw-away data)

### Clean Junk (Disk tab)
- [ ] Click **Clean Junk** (works without scanning a folder). A sheet lists items by category.
- [ ] **Ticked by default: only "Safe" items** (caches, logs, Xcode build products …). **Cookies, Backups, Old installers,
      Xcode archives are unticked.** If a cookie or backup item is ticked → stop and report.
- [ ] With Chrome/Safari/Slack open, a blue note says to quit them to include their cookies/caches (and they're not listed).
- [ ] In the "Staged for removal" panel click *Clear All*, then tick **one small cache folder** only → *Move Items to Trash*.
      Expected: it lands in the Trash (open the Trash to confirm); the owning app still starts normally;
      *Put Back* restores it. The message says to **empty the Trash to free the space** (it is not "freed" yet).
- [ ] With the browser **quit**, tick its cookie item → Trash → reopen the browser: you are signed out of sites (expected).
      *Put Back* restores it.
- [ ] Do **not** use *Permanent Delete* during this pass.

### Smart Cleanup (after scanning a folder)
- [ ] Scan `~/Downloads` or a test folder → *Smart Cleanup*. Large downloads/media appear as *Review first* and are unticked.

### Uninstaller on a throw-away app
Pick a small free app you don't use. Launch it once so it creates preferences/caches, then quit it. Note its bundle id
(`mdls -name kMDItemCFBundleIdentifier /Applications/Thing.app`).

- [ ] Select it → review every ticked row (as in section 1). Untick anything you're unsure about.
- [ ] *Uninstall* → a confirmation lists counts → confirm.
- [ ] Expected: the app is gone from `/Applications`; leftover folders gone;
      `find ~/Library -iname '*<bundle-id>*' 2>/dev/null` finds nothing you ticked; the app disappears from the list.
- [ ] A **password prompt appears only if** something needs administrator rights (e.g. an app installed by a package).
- [ ] **If it fails with "Operation not permitted":** the message should mention *App Management / Full Disk Access* and the
      *Open App Management Settings* button should open the right pane. Allow MacGuard, quit and reopen it, retry.
- [ ] **Running app:** start the app again, make it show "unsaved changes" (e.g. a TextEdit document), press Uninstall →
      MacGuard asks it to quit and, if it doesn't, **stops with "still running — nothing was deleted"**. It must never force-quit it.
- [ ] While an uninstall is running the app list and *Rescan* are disabled.

## 4 · Permissions

- [ ] **Full Disk Access off** → the Uninstaller shows an orange "Full Disk Access is off" banner; Clean Junk mentions it too.
      Grant it, **quit and reopen MacGuard** (macOS only applies it to new launches) → banner gone.
- [ ] **Automation denied** → Login Items banner (section 1). **Notifications denied** → explanatory banner in Settings.
- [ ] **API key** (optional — skip if you don't want anything sent anywhere): with *no* key, nothing is sent. With a key,
      Smart Cleanup sends only paths and sizes (home shown as `~`), never file contents.

## 5 · Soak (leave it running for an hour)

- [ ] MacGuard's own CPU stays low (a couple of percent at most with the window closed) and its memory doesn't keep growing.
- [ ] `pgrep -fl "nettop|osascript"` shows nothing while the Activity/Login Items tabs are closed.
- [ ] Sleep and wake the Mac; the Activity tab resumes and the CPU gauge doesn't spike or freeze.
- [ ] Quit MacGuard (menu bar ▸ *Quit*) — the menu-bar icon disappears and no `MacGuard` process remains.

## When something is wrong, send me

1. macOS version and chip (Apple menu ▸ About This Mac), and which step number.
2. What you expected vs. what happened — the exact on-screen text, ideally a screenshot.
3. For crashes or hangs: Console.app ▸ filter `MacGuard`, or the crash report from `~/Library/Logs/DiagnosticReports`.
4. For a wrong deletion: the path, and whether it was ticked.

## Removing MacGuard again

Quit it, turn off *Launch at login* in its Settings first, drag `MacGuard.app` to the Trash, and (if you saved an API key)
delete the "MacGuard" item in Keychain Access.
