import SwiftUI
import AppKit

// MARK: — Filter

enum LoginItemFilter: String, CaseIterable {
    case all        = "All"
    case daemons    = "Daemons"
    case agents     = "Agents"
    case loginItems = "Login Items"
    case disabled   = "Disabled"

    var icon: String {
        switch self {
        case .all:        return "list.bullet"
        case .daemons:    return "gearshape.2.fill"
        case .agents:     return "gearshape.fill"
        case .loginItems: return "person.badge.clock.fill"
        case .disabled:   return "xmark.circle.fill"
        }
    }
    var color: Color {
        switch self {
        case .all:        return .primary
        case .daemons:    return .red
        case .agents:     return .orange
        case .loginItems: return .blue
        case .disabled:   return .gray
        }
    }
}

// MARK: — Main View

struct LoginItemsView: View {
    @State private var searchText = ""
    @ObservedObject private var manager = LoginItemsManager.shared
    @State private var filter: LoginItemFilter = .all
    @State private var multiSelection = Set<LoginItem>()
    @State private var selectedItem: LoginItem? = nil
    @State private var isInspectorPresented = false
    
    // Toast & Banner states
    @State private var toastMessage = ""
    @State private var toastStyle: ToastStyle = .success
    @State private var showToast = false
    
    @State private var pendingToggle: LoginItem?
    @State private var pendingRemove: LoginItem?
    @State private var pendingBulkDisable = false
    @FocusState private var searchFocused: Bool

    /// The rows currently ticked in the list, resolved against live data.
    private var selectedItems: [LoginItem] {
        manager.items.filter { multiSelection.contains($0) }
    }

    var filtered: [LoginItem] {
        let base: [LoginItem]
        switch filter {
        case .all:        base = manager.items
        case .daemons:    base = manager.items.filter { $0.type == .launchDaemon }
        case .agents:     base = manager.items.filter { $0.type == .launchAgent  }
        case .loginItems: base = manager.items.filter { [.loginItem, .backgroundItem].contains($0.type) }
        case .disabled:   base = manager.items.filter { !$0.isEnabled }
        }
        guard !searchText.isEmpty else { return base }
        let q = searchText.lowercased()
        return base.filter {
            $0.displayName.lowercased().contains(q)  ||
            $0.identifier.lowercased().contains(q)   ||
            $0.developerName.lowercased().contains(q)
        }
    }

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                sidebar
                
                VStack(spacing: 0) {
                    toolbar
                    
                    if manager.needsFDA && !manager.isLoading {
                        fdaBanner.padding(12)
                    }
                    if manager.classicUnavailable && !manager.isLoading {
                        automationBanner.padding(.horizontal, 12).padding(.bottom, 12)
                    }
                    
                    mainList
                    
                    if !multiSelection.isEmpty {
                        batchActionsBar
                    }
                }
                .background(Color(NSColor.windowBackgroundColor))
                
                InspectorPane(title: "Item Details", isPresented: $isInspectorPresented) {
                    Group {
                        if let item = selectedItem {
                            // Live copy: the inspector used to keep showing the state from when it was opened,
                            // even after the item had been switched off in the list.
                            LoginItemInspector(item: manager.items.first { $0.id == item.id } ?? item)
                        } else {
                            Color.clear
                        }
                    }
                }
            }
            
            ToastView(message: toastMessage, style: toastStyle, isPresented: $showToast)
        }
        .onAppear {
            if !manager.hasLoadedOnce && !manager.isLoading { manager.refresh() }
        }
        .sectionShortcuts(searchFocus: $searchFocused) { manager.refresh() }
        // Ticked rows that are no longer visible (other filter, search text, item gone after a refresh) must not
        // stay selected: "Disable Selected" would act on rows the user can't see.
        .onChange(of: filter)       { _ in pruneSelection() }
        .onChange(of: searchText)   { _ in pruneSelection() }
        .onChange(of: manager.items) { _ in pruneSelection() }
        // Disable confirmation — previously `pendingToggle` was set but nothing ever presented it,
        // so switching an item off silently did nothing.
        .confirmationDialog(
            "Disable this startup item?",
            isPresented: Binding(get: { pendingToggle != nil }, set: { if !$0 { pendingToggle = nil } }),
            titleVisibility: .visible,
            presenting: pendingToggle
        ) { item in
            Button("Disable \(item.displayName)", role: .destructive) {
                manager.toggle(item) { ok, msg in showFeedback(msg, success: ok) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text(item.type.requiresAdmin
                 ? "\(item.displayName) runs as root. You will be asked for your administrator password."
                 : "\(item.displayName) will no longer start automatically. You can turn it back on at any time.")
        }
        // Remove confirmation — likewise never presented before.
        .confirmationDialog(
            pendingRemove?.isClassicLoginItem == true ? "Remove from Login Items?" : "Remove this startup item?",
            isPresented: Binding(get: { pendingRemove != nil }, set: { if !$0 { pendingRemove = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemove
        ) { item in
            Button(item.isClassicLoginItem ? "Remove \(item.displayName) from Login Items" : "Delete \(item.plistFileName)",
                   role: .destructive) {
                manager.remove(item) { ok, msg in showFeedback(msg, success: ok) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            if item.isClassicLoginItem {
                Text("\(item.displayName) will no longer open when you log in. The app itself is not deleted, and you can add it back in System Settings ▸ General ▸ Login Items.")
            } else {
                Text("This unloads \(item.displayName) and permanently deletes its launchd plist. \(item.type.requiresAdmin || !(item.plistURL.map { FileManager.default.isDeletableFile(atPath: $0.path) } ?? true) ? "Administrator password required." : "")")
            }
        }
        .confirmationDialog(
            "Disable \(multiSelection.count) selected items?",
            isPresented: $pendingBulkDisable,
            titleVisibility: .visible
        ) {
            Button("Disable Selected", role: .destructive) {
                let targets = selectedItems
                manager.disableMany(targets) { ok, bad in
                    showFeedback(bad == 0 ? "Disabled \(ok) item(s)" : "Disabled \(ok), \(bad) could not be changed",
                                 success: bad == 0)
                    multiSelection.removeAll()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Root-level daemons in the selection are handled with a single password prompt."
                 + (selectedItems.contains { $0.isClassicLoginItem }
                    ? " Apps that open at login are taken off that list (the apps stay installed)." : ""))
        }
    }

    private func pruneSelection() {
        let visible = Set(filtered.map(\.id))
        let kept = multiSelection.filter { visible.contains($0.id) }
        if kept.count != multiSelection.count { multiSelection = kept }
    }

    private func showFeedback(_ msg: String, success: Bool) {
        toastMessage = msg
        toastStyle = success ? .success : .error
        withAnimation { showToast = true }
    }

    // MARK: - Components

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("TYPES")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 20)
                .padding(.bottom, 4)

            ForEach(LoginItemFilter.allCases, id: \.self) { f in
                SidebarRow(filter: f, current: filter, count: manager.count(f)) {
                    filter = f
                }
            }

            Spacer()
            
            if manager.isLoading {
                ProgressView().controlSize(.small).padding(16)
            }
        }
        .frame(width: 200)
        .background(.thinMaterial)
        .overlay(Rectangle().fill(Color.primary.opacity(0.1)).frame(width: 1), alignment: .trailing)
    }

    private var toolbar: some View {
        HStack {
            // (The segmented filter that used to sit here duplicated the sidebar and, with the inspector
            // open, did not fit.)
            TextField("Search Login Items...", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 120, idealWidth: 220, maxWidth: 280)
                .focused($searchFocused)
            
            Spacer()
            
            Button { manager.refresh() } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(manager.isLoading)
            .help("Refresh (⌘R)")
            .accessibilityLabel("Refresh login items")
        }
        .padding(12)
        .background(.regularMaterial)
    }

    @ViewBuilder
    private var mainList: some View {
        if !manager.hasLoadedOnce {
            // First load: the list used to sit there blank, with only a tiny spinner in the sidebar corner.
            VStack(spacing: 12) {
                ProgressView()
                Text("Reading startup items…")
                    .font(.callout)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filtered.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: searchText.isEmpty ? "checkmark.circle" : "magnifyingglass")
                    .font(.system(size: 40))
                    .foregroundColor(.secondary.opacity(0.4))
                Text(searchText.isEmpty ? "Nothing in this category" : "No items match “\(searchText)”")
                    .font(.headline)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(filtered, selection: $multiSelection) { item in
                LoginItemRow(item: item) {
                    selectedItem = item
                    isInspectorPresented = true
                } onToggle: {
                    // "Open at Login" apps have no off switch: turning one off removes it from the list — confirm that.
                    // Other items registered by their own app (no plist) cannot be switched by MacGuard — skip
                    // the "are you sure?" dialog and go straight to the explanation / System Settings.
                    if item.isClassicLoginItem { pendingRemove = item }
                    else if item.isEnabled && item.plistURL != nil { pendingToggle = item }
                    else {
                        manager.toggle(item) { ok, msg in showFeedback(msg, success: ok) }
                    }
                }
                .contextMenu {
                    contextMenu(for: item)
                }
                .tag(item)
            }
            .listStyle(.inset)
        }
    }

    private var batchActionsBar: some View {
        HStack {
            Text("\(multiSelection.count) items selected")
                .font(.system(size: 12, weight: .medium))
            Spacer()
            Button("Disable Selected") {
                pendingBulkDisable = true
            }
            .buttonStyle(.bordered)
            Button("Export Selected") {
                manager.exportItems(selectedItems)
            }
            .buttonStyle(.bordered)
            Button("Clear Selection") {
                multiSelection.removeAll()
            }
            .buttonStyle(.plain)
            .foregroundColor(.accentColor)
        }
        .padding(12)
        .background(.ultraThinMaterial)
        .overlay(Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1), alignment: .top)
    }

    private var automationBanner: some View {
        BannerView(
            title: "Apps that open at login aren't shown",
            subtitle: "MacGuard reads that list through System Events. If macOS asked, choose Allow — or enable MacGuard under Privacy & Security ▸ Automation, then refresh.",
            style: .info,
            actionLabel: "Open Settings",
            action: {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
            }
        )
    }

    private var fdaBanner: some View {
        BannerView(
            title: "Limited login-item details",
            subtitle: "MacGuard could not read macOS's Background Task Management list (it may need Full Disk Access or administrator rights). Everything in the launchd folders and your “Open at Login” apps is still listed.",
            style: .warning,
            actionLabel: "Open Settings",
            action: {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
            }
        )
    }

    private func contextMenu(for item: LoginItem) -> some View {
        Group {
            Button("Inspect Details") {
                selectedItem = item
                withAnimation { isInspectorPresented = true }
            }
            Divider()
            if item.plistURL != nil {
                Button("Reveal in Finder") { manager.revealInFinder(item) }
            }
            if item.associatedApp != nil {
                Button("Reveal App in Finder") { manager.revealAppInFinder(item) }
            }
            Divider()
            // Items an app registered itself (no plist, not an "Open at Login" entry) cannot be removed from here.
            Button(item.isClassicLoginItem ? "Remove from Login Items…" : "Remove…") { pendingRemove = item }
                .disabled(item.plistURL == nil && !item.isClassicLoginItem)
        }
    }
}

// MARK: - Subviews

struct SidebarRow: View {
    let filter: LoginItemFilter
    let current: LoginItemFilter
    let count: Int
    let action: () -> Void
    
    var isSelected: Bool { filter == current }
    
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: filter.icon)
                .foregroundColor(isSelected ? .accentColor : filter.color)
                .frame(width: 16)
            Text(filter.rawValue)
                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
            Spacer()
            if count > 0 {
                Text("\(count)")
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.05))
                    .cornerRadius(10)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
        .cornerRadius(8)
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

struct LoginItemRow: View {
    let item: LoginItem
    let onSelect: () -> Void
    let onToggle: () -> Void
    @State private var hovered = false
    
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(item.type.color.opacity(0.1))
                    .frame(width: 40, height: 40)
                if let appURL = item.associatedApp {
                    Image(nsImage: AppIconCache.icon(forFile: appURL.path))
                        .resizable().scaledToFit().frame(width: 30, height: 30)
                } else {
                    Image(systemName: item.type.icon).foregroundColor(item.type.color)
                }
            }
            
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(item.displayName).fontWeight(.medium).lineLimit(1)
                    if item.type.requiresAdmin {
                        Image(systemName: "lock.fill").font(.system(size: 9)).foregroundColor(.secondary)
                    }
                }
                Text(item.displayIdentifier).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
            
            Spacer()
            
            // Always in the view tree (just invisible until hover) so keyboard and VoiceOver users can reach it —
            // a button that only exists while the mouse is over the row is unreachable for them.
            Button(action: onSelect) {
                Image(systemName: "info.circle")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .opacity(hovered ? 1 : 0)
            .help("Show details")
            .accessibilityLabel("Show details for \(item.displayName)")
            
            Toggle("", isOn: Binding(get: { item.isEnabled }, set: { _ in onToggle() }))
                .toggleStyle(.switch).controlSize(.small)
                .labelsHidden()
                .help(item.isClassicLoginItem ? "Remove from Login Items"
                      : (item.isEnabled ? "Turn off at startup" : "Turn on at startup"))
                .accessibilityLabel("\(item.displayName) starts automatically")
        }
        .padding(.vertical, 4)
        .onHover { hovered = $0 }
    }
}

struct LoginItemInspector: View {
    let item: LoginItem
    
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            
            VStack(alignment: .leading, spacing: 10) {
                Text("Details").font(.caption.bold())
                InfoRow(label: "Identifier", value: item.displayIdentifier)
                InfoRow(label: "Type", value: item.type.displayName)
                InfoRow(label: "Scope", value: item.startupScope)
            }
            
            if !item.developerName.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Developer").font(.caption.bold())
                    InfoRow(label: "Name", value: item.developerName)
                    InfoRow(label: "Team ID", value: item.developerID)
                }
            }
            
            if let plist = item.plistURL {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Location").font(.caption.bold())
                    Text(plist.path)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .padding(8)
                        .background(Color.primary.opacity(0.05))
                        .cornerRadius(6)

                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([plist])
                    } label: {
                        Label("Reveal in Finder", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let app = item.associatedApp {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([app])
                } label: {
                    Label("Reveal \(app.deletingPathExtension().lastPathComponent) in Finder", systemImage: "app")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            
            Spacer()
        }
    }
    
    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(item.type.color.opacity(0.1))
                    .frame(width: 56, height: 56)
                if let appURL = item.associatedApp {
                    Image(nsImage: AppIconCache.icon(forFile: appURL.path))
                        .resizable().scaledToFit().frame(width: 40, height: 40)
                } else {
                    Image(systemName: item.type.icon).font(.system(size: 24)).foregroundColor(item.type.color)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayName).font(.headline)
                Text(item.isEnabled ? "Enabled" : "Disabled")
                    .font(.caption.bold())
                    .foregroundColor(item.isEnabled ? item.type.color : .secondary)
            }
        }
    }
}

struct InfoRow: View {
    let label: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 9, weight: .bold)).foregroundColor(.secondary)
            Text(value).font(.system(size: 11)).foregroundColor(.primary).textSelection(.enabled)
        }
    }
}

extension LoginItemsManager {
    func count(_ f: LoginItemFilter) -> Int {
        switch f {
        case .all:        return items.count
        case .daemons:    return items.filter { $0.type == .launchDaemon }.count
        case .agents:     return items.filter { $0.type == .launchAgent  }.count
        case .loginItems: return items.filter { [.loginItem, .backgroundItem].contains($0.type) }.count
        case .disabled:   return items.filter { !$0.isEnabled }.count
        }
    }
}

#Preview {
    LoginItemsView()
        .frame(width: 800, height: 600)
}


