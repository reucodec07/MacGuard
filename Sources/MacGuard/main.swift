import SwiftUI
import AppKit

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var menuBarController: MenuBarController?
    private var mainWindow: NSWindow?
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar utility: no Dock icon until a window is open.
        NSApp.setActivationPolicy(.accessory)
        // The packaged app ships AppIcon.icns; only draw an icon ourselves for a bare binary.
        if Bundle.main.url(forResource: "AppIcon", withExtension: "icns") == nil {
            NSApp.applicationIconImage = AppIcon.make()
        }
        buildMainMenu()

        menuBarController = MenuBarController()
        ProcessMonitor.shared.start()
        NotificationManager.shared.checkPermission()

        NotificationCenter.default.addObserver(forName: .openMacGuardWindow, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.menuBarController?.closePopover()
                self?.showMainWindow()
            }
        }

        NotificationCenter.default.addObserver(forName: .openSettingsWindow, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.menuBarController?.closePopover()
                self?.showSettingsWindow()
            }
        }

        // Show the window on a manual launch so the user can see the app is running — but not when
        // macOS started MacGuard for them at login (it would pop a window up on every boot).
        let settings = SettingsManager.shared
        let bootedRecently = ProcessInfo.processInfo.systemUptime < 180
        let startedAtLogin = bootedRecently && LoginItemManager.shared.status == .enabled
        if settings.openWindowAtLaunch && !startedAtLogin {
            showMainWindow()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        SettingsManager.shared.flushPendingKeySave()   // don't lose a just-pasted key to the debounce
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // MARK: - Windows

    func showMainWindow() {
        if let window = mainWindow {
            present(window)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        // Remember where the user put the window; centre only the first time.
        if !window.setFrameUsingName("MacGuardMainWindow") { window.center() }
        window.setFrameAutosaveName("MacGuardMainWindow")
        window.title = "MacGuard"
        window.contentView = NSHostingView(rootView: ContentView())
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main")
        window.delegate = self
        window.minSize = NSSize(width: 1000, height: 640)   // = ContentView's own minimum, or content gets clipped

        mainWindow = window
        present(window)
    }

    func showSettingsWindow() {
        if let window = settingsWindow {
            present(window)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 680),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.center()
        window.title = "MacGuard Settings"
        window.contentView = NSHostingView(rootView: SettingsView())
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 500, height: 600)

        settingsWindow = window
        present(window)
    }

    private func present(_ window: NSWindow) {
        NSApp.setActivationPolicy(.regular)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Once the last window closes, drop back to a pure menu-bar app (no Dock icon). Previously the
    /// activation policy stayed `.regular` forever after the first window was shown.
    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let anyVisible = [self.mainWindow, self.settingsWindow].contains { $0?.isVisible == true }
            if !anyVisible { NSApp.setActivationPolicy(.accessory) }
        }
    }

    // MARK: - Main menu
    //
    // A bare NSApplication has no menu at all, which meant no Cmd+Q, and — worse — no Edit menu,
    // so Cmd+C / Cmd+V / Cmd+A did nothing in any text field (search boxes, the API-key field,
    // the "type DELETE" confirmation).

    @objc private func openSettingsFromMenu() { showSettingsWindow() }
    @objc private func openMainFromMenu() { showMainWindow() }

    // Find / Refresh / jump-to-tab. These notification names existed but nothing ever posted them,
    // so ⌘F and ⌘R did nothing anywhere in the app.
    @objc private func findInCurrentSection() {
        showMainWindow()
        NotificationCenter.default.post(name: .focusSearchField, object: nil)
    }
    @objc private func refreshCurrentSectionFromMenu() {
        NotificationCenter.default.post(name: .refreshCurrentSection, object: nil)
    }
    @objc private func selectSectionFromMenu(_ sender: NSMenuItem) {
        showMainWindow()
        NotificationCenter.default.post(name: .selectSection, object: sender.tag)
    }

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "About MacGuard",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(withTitle: "Settings…",
                                           action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide MacGuard", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others",
                                         action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit MacGuard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // Edit menu
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        // View menu: Find, Refresh and the section switcher
        let viewItem = NSMenuItem()
        mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        viewItem.submenu = viewMenu
        let find = viewMenu.addItem(withTitle: "Find", action: #selector(findInCurrentSection), keyEquivalent: "f")
        find.target = self
        let refresh = viewMenu.addItem(withTitle: "Refresh", action: #selector(refreshCurrentSectionFromMenu), keyEquivalent: "r")
        refresh.target = self
        viewMenu.addItem(.separator())
        for (index, section) in AppSection.allCases.enumerated() {
            let item = viewMenu.addItem(withTitle: section.label, action: #selector(selectSectionFromMenu(_:)),
                                        keyEquivalent: "\(index + 1)")
            item.tag = index
            item.target = self
        }

        // Window menu
        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        let showMain = windowMenu.addItem(withTitle: "MacGuard", action: #selector(openMainFromMenu), keyEquivalent: "0")
        showMain.target = self
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }
}

extension Notification.Name {
    static let openMacGuardWindow = Notification.Name("openMacGuardWindow")
    static let openSettingsWindow = Notification.Name("openSettingsWindow")
    static let refreshCurrentSection = Notification.Name("refreshCurrentSection")
    static let focusSearchField = Notification.Name("focusSearchField")
    static let selectSection = Notification.Name("selectSection")     // object: Int index into AppSection.allCases
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
