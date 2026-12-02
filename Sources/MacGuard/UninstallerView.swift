import SwiftUI

struct UninstallerView: View {
    @State private var searchText = ""
    // Shared: the selected app and its scan survive switching tabs.
    @ObservedObject private var uninstaller = AppUninstaller.shared
    @State private var showConfirm       = false
    @State private var selectedID: String?
    @State private var resultMessage     = ""
    @State private var showResult        = false
    @State private var resultSuccess     = true
    @FocusState private var searchFocused: Bool
    @State private var showNotes = false

    private var blockerIssues: [PreflightIssue] { uninstaller.preflightIssues.filter { $0.severity == .blocker } }
    private var otherIssues:   [PreflightIssue] { uninstaller.preflightIssues.filter { $0.severity != .blocker } }
    private var noteCount: Int {
        otherIssues.count
            + (uninstaller.launchSvcCount() > 0 ? 1 : 0)
            + (uninstaller.adminFileCount() > 0 ? 1 : 0)
            + (uninstaller.sipFileCount() > 0 ? 1 : 0)
            + uninstaller.advisoryWarnings.count
    }

    var filteredApps: [AppBundle] {
        searchText.isEmpty ? uninstaller.installedApps :
            uninstaller.installedApps.filter {
                $0.name.lowercased().contains(searchText.lowercased()) ||
                $0.bundleID.lowercased().contains(searchText.lowercased())
            }
    }

    var body: some View {
        HSplitView {
            // ── Left: App List ───────────────────────────────
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Installed Apps").font(.title2).bold()
                    Spacer()
                    if uninstaller.isScanning { ProgressView().scaleEffect(0.7) }
                    Button("↻ Scan") { uninstaller.scanApps() }.buttonStyle(.bordered)
                }
                
                TextField("Search Apps...", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                if !uninstaller.listStatus.isEmpty && !uninstaller.isScanning {
                    Text(searchText.isEmpty
                         ? uninstaller.listStatus
                         : "\(filteredApps.count) of \(uninstaller.installedApps.count) apps")
                        .font(.caption).foregroundColor(.secondary)
                }
                List(filteredApps, id: \.id, selection: $selectedID) { app in
                    HStack(spacing: 10) {
                        Image(nsImage: AppIconCache.icon(forFile: app.path.path))
                            .resizable()
                            .scaledToFit()
                            .frame(width: 32, height: 32)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(app.name).fontWeight(.medium).lineLimit(1)
                            Text(app.bundleID).font(.caption).foregroundColor(.secondary).lineLimit(1)
                            Text(app.appSize > 0 ? RelatedFile.formatSize(app.appSize)
                                 : (uninstaller.isSizingApps ? "Calculating size…" : "Size unknown"))
                                .font(.caption2).foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 3)
                    .tag(app.id)
                }
                .listStyle(.bordered)
                // Picking another app mid-uninstall would swap the scan results out from under the removal.
                .disabled(uninstaller.isUninstalling)
                .overlay {
                    if filteredApps.isEmpty && !uninstaller.isScanning {
                        Text(searchText.isEmpty ? "No apps found." : "No apps match “\(searchText)”.")
                            .font(.callout)
                            .foregroundColor(.secondary)
                    }
                }
                .onChange(of: selectedID) { id in
                    guard let id = id,
                          uninstaller.selectedApp?.id != id,            // re-selecting the shown app: no rescan
                          let app = filteredApps.first(where: { $0.id == id })
                    else { return }
                    uninstaller.selectedApp = app
                    uninstaller.findRelatedFiles(for: app)
                }
            }
            .padding()
            .frame(minWidth: 240, idealWidth: 270, maxWidth: 300)

            // ── Right: Detail ────────────────────────────────
            VStack(alignment: .leading, spacing: 0) {
                if uninstaller.lacksFullDiskAccess {
                    // Without it macOS hides other apps' containers/data from the scan and refuses some deletions.
                    BannerView(
                        title: "Full Disk Access is off",
                        subtitle: "MacGuard may miss data inside other apps' containers, and macOS can refuse to delete some of it. Allow MacGuard in Privacy & Security ▸ Full Disk Access, then reopen it.",
                        style: .warning,
                        actionLabel: "Open Settings",
                        action: { AppUninstaller.openPrivacySettings(.fullDiskAccess) })
                        .padding([.horizontal, .top])
                }
                if let app = uninstaller.selectedApp { detailView(for: app) }
                else { emptyState }
            }
            .frame(minWidth: 480)
        }
        .onAppear {
            selectedID = uninstaller.selectedApp?.id
            uninstaller.refreshPrivacyStatus()
            if uninstaller.installedApps.isEmpty { uninstaller.scanApps() }
        }
        // The selection can be cleared by the model (app uninstalled / vanished after a rescan): keep the list in step.
        .onChange(of: uninstaller.selectedApp?.id) { id in
            if selectedID != id { selectedID = id }
        }
        // Back from System Settings after granting access: re-check, so the banner goes away.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            uninstaller.refreshPrivacyStatus()
        }
        .sectionShortcuts(searchFocus: $searchFocused) { uninstaller.scanApps() }
        .alert(resultSuccess ? "Uninstall Complete" : "Uninstall Issue",
               isPresented: $showResult) {
            Button("OK", role: .cancel) {}
            if !resultSuccess && uninstaller.privacyHelpSuggested {
                Button("Open App Management Settings") { AppUninstaller.openPrivacySettings(.appManagement) }
            }
            if !resultSuccess { Button("Rescan") { uninstaller.scanApps() } }
        } message: { Text(resultMessage) }
    }

    // MARK: — Detail Panel
    @ViewBuilder
    func detailView(for app: AppBundle) -> some View {
        VStack(alignment: .leading, spacing: 10) {

            // App header
            HStack(spacing: 12) {
                Image(nsImage: AppIconCache.icon(forFile: app.path.path))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.name).font(.title2).bold()
                    Text(app.bundleID).font(.caption).foregroundColor(.secondary)
                    Text(app.path.path).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("App Size").font(.caption).foregroundColor(.secondary)
                    Text(RelatedFile.formatSize(app.appSize))
                        .font(.title3).fontWeight(.semibold).foregroundColor(.blue)
                }
            }
            .padding()
            .background(Color.blue.opacity(0.04))
            .cornerRadius(10)
            .padding(.horizontal).padding(.top)

            // ── Vendor uninstaller banner ─────────────────
            if let vendorURL = uninstaller.vendorUninstallerURL {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill").foregroundColor(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Official uninstaller found").fontWeight(.medium)
                            .font(.system(size: 12))
                        Text("Use the vendor's own script for cleanest removal")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("Run Official Uninstaller") {
                        AppUninstaller.runVendorUninstaller(vendorURL)
                    }
                    .help(vendorURL.pathExtension.lowercased() == "sh" ? "Opens the script in Terminal" : "Opens the uninstaller")
                    .buttonStyle(.borderedProminent).tint(.green).controlSize(.small)
                }
                .padding(10)
                .background(Color.green.opacity(0.08))
                .cornerRadius(8)
                .padding(.horizontal)
            }

            // ── Blockers stay visible; everything else lives in ONE collapsed group ─────
            // Up to a dozen stacked banners and a multi-line advisory panel used to sit above the file
            // list; in a 640 pt window that squeezed the list — the thing you must review — to almost
            // nothing.
            if !uninstaller.isFindingFiles {
                ForEach(Array(blockerIssues.enumerated()), id: \.offset) { _, issue in
                    BannerView(title: issue.title, subtitle: issue.detail, style: .critical,
                               actionLabel: nil, action: nil)
                        .padding(.horizontal)
                }

                if noteCount > 0 {
                    DisclosureGroup(isExpanded: $showNotes) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(otherIssues.enumerated()), id: \.offset) { _, issue in
                                BannerView(title: issue.title, subtitle: issue.detail,
                                           style: issue.severity == .warning ? .warning : .info,
                                           actionLabel: nil, action: nil)
                            }
                            if uninstaller.launchSvcCount() > 0 {
                                BannerView(
                                    title: "\(uninstaller.launchSvcCount()) background service(s) will be unloaded first",
                                    subtitle: "MacGuard runs launchctl to stop them before deleting their plist files — this prevents re-spawning",
                                    style: .info, actionLabel: nil, action: nil)
                            }
                            if uninstaller.adminFileCount() > 0 {
                                BannerView(
                                    title: "\(uninstaller.adminFileCount()) system file(s) require your admin password",
                                    subtitle: "One password prompt will handle all of them at once",
                                    style: .warning, actionLabel: nil, action: nil)
                            }
                            if uninstaller.sipFileCount() > 0 {
                                // Harmless, so not red: macOS protects these and no app can remove them.
                                BannerView(
                                    title: "\(uninstaller.sipFileCount()) SIP-protected file(s) will be skipped",
                                    subtitle: "macOS owns these; they take no storage worth reclaiming.",
                                    style: .info, actionLabel: nil, action: nil)
                            }
                            ForEach(uninstaller.advisoryWarnings, id: \.self) { warning in
                                Text(warning)
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                    .padding(.leading, 4)
                            }
                        }
                        .padding(.top, 8)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.bubble").foregroundColor(.orange)
                            Text("Notes before you uninstall (\(noteCount))")
                                .font(.system(size: 12, weight: .semibold))
                        }
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.04))
                    .cornerRadius(8)
                    .padding(.horizontal)
                }
            }

            Divider().padding(.horizontal)

            // Files header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Leftover Files").font(.headline)
                    if uninstaller.isFindingFiles {
                        Text("Deep scanning: Spotlight + pkgutil + Library…")
                            .font(.caption).foregroundColor(.secondary)
                    } else {
                        Text(uninstaller.statusMessage)
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                Spacer()
                if uninstaller.isFindingFiles { ProgressView().scaleEffect(0.8) }
                else {
                    if !uninstaller.relatedFiles.isEmpty {
                        Button("All") { uninstaller.includeAll() }
                            .buttonStyle(.borderless).controlSize(.small)
                        Button("None") { uninstaller.excludeAll() }
                            .buttonStyle(.borderless).controlSize(.small)
                    }
                    Button("↻ Rescan") { uninstaller.findRelatedFiles(for: app) }
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(uninstaller.isUninstalling)
                }
            }
            .padding(.horizontal)

            // File list
            if uninstaller.isFindingFiles {
                Spacer()
                HStack { Spacer()
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Scanning system & ~/Library…")
                            .foregroundColor(.secondary).font(.callout)
                    }
                    Spacer() }
                Spacer()
            } else if uninstaller.relatedFiles.isEmpty {
                Spacer()
                HStack { Spacer()
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 44)).foregroundColor(.green)
                        Text("No leftover files found")
                            .font(.title3).foregroundColor(.secondary)
                        Text("Only the .app bundle will be deleted")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Spacer() }
                Spacer()
            } else {
                List(uninstaller.relatedFiles) { file in
                    HStack(spacing: 10) {
                        // Tick = delete it. Weak (name-only) matches start unticked so nothing is removed on a guess.
                        Toggle("", isOn: Binding(
                            get: { uninstaller.isIncluded(file) },
                            set: { uninstaller.setIncluded(file, $0) }))
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            .disabled(!file.canBeDeleted)

                        // File type icon
                        Image(systemName: file.isDirectory ? "folder.fill" : "doc.fill")
                            .foregroundColor(
                                file.isSIPProtected  ? .red.opacity(0.4) :
                                file.isLaunchService ? .blue :
                                file.requiresAdmin   ? .orange : .gray)
                            .frame(width: 18)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(file.label).fontWeight(.medium).lineLimit(1)
                                    .foregroundColor(file.isSIPProtected ? .secondary : .primary)
                                // Badges
                                if file.isSIPProtected {
                                    badge("SIP", .red)
                                } else if file.isLaunchService {
                                    badge("SERVICE", .blue)
                                } else if file.requiresAdmin {
                                    badge("ADMIN", .orange)
                                }
                                if file.strength == .namePrefix {
                                    badge("WEAK MATCH", .gray)
                                }
                            }
                            Text(file.url.deletingLastPathComponent().path)
                                .font(.caption).foregroundColor(.secondary).lineLimit(1)
                            Text("via \(file.source)")
                                .font(.caption2).foregroundColor(.secondary.opacity(0.7))
                        }
                        Spacer()
                        Text(file.sizeLabel)
                            .font(.caption)
                            .foregroundColor(
                                file.isSIPProtected ? .secondary.opacity(0.5) :
                                file.size > 50_000_000 ? .orange : .secondary)
                            .frame(width: 70, alignment: .trailing)
                    }
                    .padding(.vertical, 2)
                    .opacity(file.isSIPProtected || !uninstaller.isIncluded(file) ? 0.5 : 1.0)
                    // This list is what gets permanently deleted — let people check what each entry really is.
                    .help(file.url.path)
                    .contextMenu {
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([file.url])
                        }
                        Button("Copy Path") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(file.url.path, forType: .string)
                        }
                    }
                }
                .listStyle(.bordered)
                .frame(minHeight: 160)
                .padding(.horizontal)
            }

            Divider().padding(.horizontal)

            // Total + Uninstall button
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Space to be freed").font(.caption).foregroundColor(.secondary)
                    Text(uninstaller.totalSizeToFree(for: app))
                        .font(.title3).fontWeight(.bold).foregroundColor(.red)
                    if uninstaller.sipFileCount() > 0 {
                        Text("(\(uninstaller.sipFileCount()) SIP-protected files excluded)")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                }
                Spacer()
                Button(role: .destructive) { showConfirm = true } label: {
                    if uninstaller.isUninstalling {
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.6)
                            Text("Uninstalling…")
                        }.padding(.horizontal, 8)
                    } else {
                        Label("Uninstall \(app.name)", systemImage: "trash.fill")
                            .padding(.horizontal, 8)
                    }
                }
                .buttonStyle(.borderedProminent).tint(.red)
                .disabled(uninstaller.isFindingFiles || uninstaller.isUninstalling || uninstaller.hasBlocker)
                .confirmationDialog(
                    "Completely uninstall \(app.name)?",
                    isPresented: $showConfirm, titleVisibility: .visible
                ) {
                    Button("Uninstall", role: .destructive) {
                        // No up-front password prompt any more: administrator rights are requested
                        // (once) only if some of the ticked items genuinely cannot be deleted without them.
                        uninstaller.uninstall(app: app) { success, message in
                            resultSuccess = success
                            resultMessage = message
                            showResult    = true
                            if success { selectedID = nil }
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    // ViewBuilder only accepts View expressions — compute string inline
                    Text([
                        "Deletes \(app.name) and \(uninstaller.includedFiles.count) ticked leftover file(s) (\(uninstaller.totalSizeToFree(for: app))). Cannot be undone.",
                        uninstaller.launchSvcCount() > 0 ? "⚙️ \(uninstaller.launchSvcCount()) background service(s) will be stopped first." : nil,
                        uninstaller.adminFileCount() > 0 ? "🔐 Admin password required for \(uninstaller.adminFileCount()) system file(s)." : nil,
                        uninstaller.sipFileCount()   > 0 ? "🛡 \(uninstaller.sipFileCount()) SIP-protected file(s) will be skipped — cannot be deleted by any app." : nil,
                    ].compactMap { $0 }.joined(separator: "\n\n"))
                }
            }
            .padding()
            .background(Color.red.opacity(0.04))
            .cornerRadius(10)
            .padding([.horizontal, .bottom])
        }
    }

    func badge(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 8, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(color)
            .cornerRadius(3)
    }

    var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "trash.slash")
                .font(.system(size: 56)).foregroundColor(.secondary.opacity(0.35))
            Text("Select an app to uninstall")
                .font(.title3).foregroundColor(.secondary)
            Text("Looks in ~/Library, /Library, Spotlight and installer receipts")
                .font(.caption).foregroundColor(.secondary).multilineTextAlignment(.center)
            if uninstaller.isScanning {
                ProgressView("Scanning apps…").padding(.top, 8)
            } else if uninstaller.installedApps.isEmpty {
                Button("↻ Scan for Apps") { uninstaller.scanApps() }
                    .buttonStyle(.borderedProminent).padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
