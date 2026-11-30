import AppKit
import SwiftUI

@MainActor
class MenuBarController: NSObject, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!

    let monitor = ProcessMonitor.shared

    override init() {
        super.init()
        setupStatusItem()
        setupPopover()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        if let image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "MacGuard") {
            image.isTemplate = true   // adapts to light/dark menu bars
            button.image = image
        } else {
            button.title = "MG"
        }
        button.toolTip = "MacGuard — click for live stats, right-click for the menu"
        button.target = self
        button.action = #selector(statusItemClicked(_:))
        // Receive right-clicks too so we can offer Open / Settings / Quit.
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    private func setupPopover() {
        popover = NSPopover()
        popover.contentSize = NSSize(width: 320, height: 480)
        popover.behavior = .transient
        popover.animates = true
        // The delegate was never assigned before, so the popover's open/close hooks never fired.
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: MenuBarView(monitor: monitor))
    }

    // MARK: - Actions

    @objc private func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let wantsMenu = event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) ?? false)
        if wantsMenu { showContextMenu() } else { togglePopover(sender) }
    }

    @objc func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else if let button = statusItem.button {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    func closePopover() {
        if popover.isShown { popover.performClose(nil) }
    }

    private func showContextMenu() {
        closePopover()
        let menu = NSMenu()
        let open = menu.addItem(withTitle: "Open MacGuard", action: #selector(openMain), keyEquivalent: "")
        open.target = self
        let settings = menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit MacGuard", action: #selector(quitApp), keyEquivalent: "")
        quit.target = self

        // Attach the menu only for this click so left-clicks keep opening the popover.
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openMain()     { NotificationCenter.default.post(name: .openMacGuardWindow, object: nil) }
    @objc private func openSettings() { NotificationCenter.default.post(name: .openSettingsWindow, object: nil) }
    @objc private func quitApp()      { NSApp.terminate(nil) }

    // MARK: - NSPopoverDelegate
    //
    // Fast polling only while the popover is actually visible. The SwiftUI onAppear/onDisappear
    // hooks inside an NSPopover are not reliable, so this is driven from the popover itself.

    func popoverWillShow(_ notification: Notification) {
        monitor.beginForeground("popover")
        NetworkMonitor.shared.beginForeground("popover")
    }

    func popoverDidClose(_ notification: Notification) {
        monitor.endForeground("popover")
        NetworkMonitor.shared.endForeground("popover")
    }
}
