import SwiftUI

struct SettingsView: View {
    @State private var confirmAutoKill = false
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var notifier = NotificationManager.shared
    @ObservedObject private var loginItem = LoginItemManager.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 16) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 40, height: 40)
                    Text("Settings")
                        .font(.system(size: 28, weight: .bold))
                }
                    .padding(.bottom, 8)

                SectionCard(title: "Alerts", icon: "bell.badge.fill") {
                    notificationsSection
                }
                
                SectionCard(title: "Auto-Kill", icon: "bolt.fill") {
                    autoKillSection
                }
                
                SectionCard(title: "Startup", icon: "power") {
                    launchAtLoginSection
                }
                
                SectionCard(title: "AI Insights", icon: "sparkles") {
                    aiInsightsSection
                }
            }
            .padding(24)
        }
        .background(Color(NSColor.windowBackgroundColor))
        .frame(minWidth: 500, maxWidth: .infinity, minHeight: 600, maxHeight: .infinity)
        // The Keychain is read lazily — only once the user can actually see / use the key.
        .onAppear {
            settings.loadAPIKeyIfNeeded()
            loginItem.checkStatus()
            notifier.checkPermission()
        }
        // Coming back from System Settings (where notification permission or the login item may have been
        // changed): re-read both, otherwise the switches keep showing the old state until the app restarts.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            notifier.checkPermission()
            loginItem.checkStatus()
        }
    }

    private var autoKillSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                Toggle("", isOn: Binding(
                    get: { settings.autoKillEnabled },
                    set: { wantsOn in
                        // Turning it OFF is immediate; turning it ON asks first (it ends processes by itself).
                        if wantsOn { confirmAutoKill = true } else { settings.autoKillEnabled = false }
                    }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("Automatically kill runaway processes")

                VStack(alignment: .leading, spacing: 4) {
                    Text("Automatically kill processes exceeding CPU threshold")
                        .font(.system(size: 13, weight: .medium))
                    Text("A process that stays above the threshold for 3 checks in a row is asked to quit (SIGTERM). Only if it keeps going is it force-killed. System and developer tools are never touched.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if settings.autoKillEnabled {
                VStack(spacing: 12) {
                    HStack {
                        Text("CPU threshold")
                            .font(.system(size: 12))
                        Spacer()
                        Text("\(Int(settings.autoKillThreshold))%")
                            .font(.system(size: 12, weight: .bold).monospacedDigit())
                            .foregroundColor(.red)
                    }
                    Slider(value: $settings.autoKillThreshold, in: 10...100, step: 5)
                        .tint(.red)
                }
                .padding(12)
                .background(Color.primary.opacity(0.04))
                .cornerRadius(8)

                BannerView(
                    title: "Force Termination",
                    subtitle: "This terminates processes without saving. Use with caution.",
                    style: .warning,
                    actionLabel: nil,
                    action: nil
                )
            }
        }
        .confirmationDialog("Turn on auto-kill?", isPresented: $confirmAutoKill, titleVisibility: .visible) {
            Button("Turn On", role: .destructive) { settings.autoKillEnabled = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("MacGuard will quit any of your processes that stay above \(Int(settings.autoKillThreshold))% CPU for three checks in a row. Unsaved work in them can be lost.")
        }
    }

    private var notificationsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !NotificationManager.shared.isAvailable {
                BannerView(
                    title: "Alerts need the packaged app",
                    subtitle: "Run MacGuard.app (built with scripts/build_app.sh). A bare binary has no bundle ID, so macOS can't deliver notifications.",
                    style: .info,
                    actionLabel: nil,
                    action: nil
                )
            }

            Toggle("Enable CPU and RAM alerts", isOn: Binding(
                get: { settings.notificationsEnabled },
                set: { enabled in
                    if enabled {
                        NotificationManager.shared.requestPermission()
                    } else {
                        settings.notificationsEnabled = false
                    }
                }
            ))
            .font(.system(size: 13, weight: .medium))

            if notifier.permissionDenied {
                BannerView(
                    title: "Notifications are blocked for MacGuard",
                    subtitle: "Allow MacGuard in System Settings ▸ Notifications, then switch alerts on again.",
                    style: .warning,
                    actionLabel: "Open Settings",
                    action: {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                    }
                )
            }

            if settings.notificationsEnabled {
                VStack(alignment: .leading, spacing: 16) {
                    Button {
                        NotificationManager.shared.sendTestNotification()
                    } label: {
                        Label("Send a test alert", systemImage: "bell.badge")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    sliderRow(
                        title: "CPU Alert Threshold",
                        valueText: "\(Int(settings.cpuAlertThreshold))%"
                    ) {
                        Slider(value: $settings.cpuAlertThreshold, in: 10...100, step: 5)
                    }

                    sliderRow(
                        title: "RAM Alert Threshold",
                        valueText: "\(Int(settings.ramAlertThreshold)) MB"
                    ) {
                        Slider(value: $settings.ramAlertThreshold, in: 100...2000, step: 100)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var launchAtLoginSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if loginItem.status == .requiresApproval {
                BannerView(
                    title: "Action Required",
                    subtitle: "Allow MacGuard to run at login in System Settings.",
                    style: .critical,
                    actionLabel: "Open Settings",
                    action: {
                        Task { await loginItem.toggle() }
                    }
                )
                .padding(.bottom, 4)
            }
            
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Launch MacGuard at Login")
                        .font(.system(size: 13, weight: .medium))
                    Text(loginItem.statusLabel)
                        .font(.caption)
                        .foregroundColor(loginItem.statusColor)
                }
                
                Spacer()
                
                if loginItem.isBusy {
                    ProgressView().controlSize(.small).padding(.trailing, 8)
                }
                
                Button(action: {
                    Task { await loginItem.toggle() }
                }) {
                    Text(loginItem.actionLabel)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(loginItem.buttonTintColor)
                .disabled(!loginItem.canToggle)
            }
            
            if !loginItem.statusHelp.isEmpty {
                Text(loginItem.statusHelp)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 4)
            }

            Toggle("Open the MacGuard window when it starts", isOn: $settings.openWindowAtLaunch)
                .font(.system(size: 13, weight: .medium))
            Text("Always skipped when MacGuard starts automatically at login — it just appears in the menu bar.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)
        }
    }

    private var aiInsightsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Anthropic API Key")
                    .font(.system(size: 13, weight: .medium))
                
                SecureField("sk-ant-...", text: $settings.anthropicApiKey)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)

                if let problem = settings.keychainMessage {
                    Text(problem)
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            
            Toggle("Remember API Key", isOn: $settings.saveApiKey)
                .font(.system(size: 13, weight: .medium))

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "info.circle")
                    .foregroundColor(.blue)
                if settings.saveApiKey {
                    Text("Your API key is stored securely in the encrypted macOS Keychain and used only for file analysis.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                } else {
                    Text("Your API key is only kept in temporary memory and will be erased when you close the app.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
            
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "paperplane")
                    .foregroundColor(.secondary)
                Text("When you run Smart Cleanup with a key set, the paths and sizes of the items it flags (never file contents, and with your home folder shown as ~) are sent to Anthropic for review. Leave the key empty to keep everything on this Mac.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            Link(destination: URL(string: "https://console.anthropic.com/")!) {
                Label("Get API Key", systemImage: "arrow.up.right.square")
                    .font(.system(size: 12, weight: .bold))
            }
        }
    }

    private func sliderRow<Content: View>(
        title: String,
        valueText: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.system(size: 12))
                Spacer()
                Text(valueText)
                    .font(.system(size: 12, weight: .bold).monospacedDigit())
                    .foregroundColor(.accentColor)
            }
            content()
        }
        .padding(12)
        .background(Color.primary.opacity(0.04))
        .cornerRadius(8)
    }
}

struct SectionCard<Content: View>: View {
    let title: String
    let icon: String
    let content: () -> Content
    
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundColor(.accentColor)
                Text(title)
                    .font(.headline)
            }
            
            content()
        }
        .padding(20)
        .background(.regularMaterial)
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
        )
    }
}
