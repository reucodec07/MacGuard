import SwiftUI
import Combine

// MARK: — Filter

enum ScoreFilter: String, CaseIterable {
    case all       = "All"
    case attention = "Needs Attention"
    case live      = "Running Now"

    var icon: String {
        switch self {
        case .all:       return "list.bullet"
        case .attention: return "exclamationmark.triangle.fill"
        case .live:      return "waveform"
        }
    }
}

// MARK: — Main View

struct StartupImpactView: View {
    @State private var searchText = ""
    @StateObject private var scorer = StartupScorer()
    // Shared instances: this view used to create its *own* LoginItemsManager and ProcessMonitor, so
    // every visit re-scanned everything and ran a second `ps` poller next to the real one.
    @ObservedObject private var manager = LoginItemsManager.shared
    @ObservedObject private var monitor = ProcessMonitor.shared

    @State private var filter: ScoreFilter = .all
    @State private var selectedItem: ScoredLoginItem?
    @State private var showInspector = false
    @State private var toast: Toast?
    /// Switching an item off from the inspector used to happen with one click and no question (the Login
    /// Items tab always asked).
    @State private var pendingDisable: LoginItem?
    @FocusState private var searchFocused: Bool
    @State private var cancellables = Set<AnyCancellable>()

    var filtered: [ScoredLoginItem] {
        let base: [ScoredLoginItem]
        switch filter {
        case .all:       base = scorer.scoredItems
        case .attention: base = scorer.scoredItems.filter { $0.score.level >= .high }
        case .live:      base = scorer.scoredItems.filter { $0.score.isRunning }
        }
        
        guard !searchText.isEmpty else { return base }
        let q = searchText.lowercased()
        return base.filter {
            $0.item.displayName.lowercased().contains(q) ||
            $0.item.identifier.lowercased().contains(q)
        }
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                toolbar
                
                ScrollView {
                    VStack(spacing: 24) {
                        impactSummaryHero
                        
                        filterBar
                        
                        if manager.needsFDA {
                            BannerView(
                                title: "Limited startup-item details",
                                subtitle: "Items registered through macOS's Background Task Management need Full Disk Access to appear. Everything in the launchd folders is still scored.",
                                style: .info,
                                actionLabel: "Open Privacy Settings",
                                action: {
                                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                                }
                            )
                        }
                        
                        if (manager.isLoading || !manager.hasLoadedOnce) && scorer.scoredItems.isEmpty {
                            loadingState
                        } else if filtered.isEmpty {
                            emptyState
                        } else {
                            itemsList
                        }
                    }
                    .padding(24)
                }
            }
            
            InspectorPane(title: "Impact Analysis", isPresented: $showInspector) {
                Group {
                    if let picked = selectedItem {
                        // Always show the latest score / live CPU for the selected item, not a snapshot.
                        let scored = scorer.scoredItems.first { $0.id == picked.id } ?? picked
                        StartupImpactInspector(scored: scored) {
                            let item = scored.item
                            if item.isEnabled && (item.plistURL != nil || item.isClassicLoginItem) { pendingDisable = item }
                            else { performToggle(item) }
                        }
                    } else {
                        Color.clear
                    }
                }
            }
            
            if let t = toast {
                ToastView(toast: t) { toast = nil }
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear { startMonitoring() }
        .onDisappear { stopMonitoring() }
        .sectionShortcuts(searchFocus: $searchFocused) {
            scorer.resetCache()
            manager.refresh()
        }
        .confirmationDialog(
            pendingDisable?.isClassicLoginItem == true ? "Remove from Login Items?" : "Disable at startup?",
            isPresented: Binding(get: { pendingDisable != nil }, set: { if !$0 { pendingDisable = nil } }),
            titleVisibility: .visible,
            presenting: pendingDisable
        ) { item in
            Button(item.isClassicLoginItem ? "Remove \(item.displayName) from Login Items" : "Disable \(item.displayName)",
                   role: .destructive) { performToggle(item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            if item.isClassicLoginItem {
                Text("\(item.displayName) will no longer open when you log in. The app itself is not deleted.")
            } else {
                Text(item.type.requiresAdmin
                     ? "\(item.displayName) runs as root. You will be asked for your administrator password."
                     : "\(item.displayName) will no longer start automatically. You can turn it back on at any time.")
            }
        }
    }

    private func performToggle(_ item: LoginItem) {
        manager.toggle(item) { ok, msg in
            toast = ok ? .success(msg.isEmpty ? "Updated startup status" : msg) : .error(msg)   // say what actually happened
            if ok { showInspector = false }
        }
    }

    // MARK: - Components

    private var toolbar: some View {
        HStack(spacing: 16) {
            Text("Startup Impact")
                .font(.system(size: 20, weight: .bold))
            
            Spacer()
            
            Button {
                scorer.resetCache()
                manager.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(manager.isLoading)
            .help("Rescan startup items")
            .accessibilityLabel("Rescan startup items")
            
            TextField("Search Startup Items...", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 200)
                .focused($searchFocused)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(.regularMaterial)
    }

    private var impactSummaryHero: some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Estimated Login Delay")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.secondary)
                
                Text(scorer.estimatedLoginDelay)
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                    Text("Calculated from active startup items")
                }
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            }
            
            Spacer()
            
            VStack(alignment: .trailing, spacing: 10) {
                ForEach(StartupScore.Level.allCases.reversed(), id: \.self) { lvl in
                    let count = scorer.impactDistribution[lvl] ?? 0
                    if count > 0 {
                        HStack(spacing: 8) {
                            Text("\(count)")
                                .font(.system(size: 11, weight: .bold))
                                .padding(.horizontal, 6)
                                .background(lvl.color.opacity(0.2))
                                .cornerRadius(6)
                            Text(lvl.rawValue)
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundColor(lvl.color)
                    }
                }
            }
        }
        .padding(24)
        .background(.regularMaterial)
        .cornerRadius(20)
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
        )
    }

    private var filterBar: some View {
        HStack {
            Picker("Filter", selection: $filter) {
                ForEach(ScoreFilter.allCases, id: \.self) { f in
                    Label(f.rawValue, systemImage: f.icon).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 340)
            
            Spacer(minLength: 8)
            
            if scorer.liveCount > 0 {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)
                        .shadow(color: .green.opacity(0.5), radius: 3)
                    Text("\(scorer.liveCount) Running")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.green)
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Color.green.opacity(0.1))
                .cornerRadius(20)
            }
        }
    }

    private var itemsList: some View {
        VStack(spacing: 0) {
            ForEach(filtered) { scored in
                Button(action: {
                    selectedItem = scored
                    showInspector = true
                }) {
                    HStack(spacing: 16) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(scored.score.level.color.opacity(0.1))
                                .frame(width: 44, height: 44)
                            if let appURL = scored.item.associatedApp {
                                Image(nsImage: AppIconCache.icon(forFile: appURL.path))
                                    .resizable().scaledToFit()
                                    .frame(width: 32, height: 32).cornerRadius(6)
                            } else {
                                Image(systemName: scored.item.type.icon)
                                    .font(.system(size: 18))
                                    .foregroundColor(scored.item.type.color)
                            }
                        }
                        
                        VStack(alignment: .leading, spacing: 2) {
                            Text(scored.item.displayName)
                                .font(.system(size: 14, weight: .bold))
                            Text(scored.item.displayIdentifier)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        
                        Spacer()
                        
                        if scored.score.isRunning {
                           Circle().fill(Color.green).frame(width: 6, height: 6)
                               .help("Running right now")
                               .accessibilityLabel("Running")
                        }
                        
                        VStack(alignment: .trailing, spacing: 4) {
                            Text("\(scored.score.numeric)")
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                .foregroundColor(scored.score.level.color)
                            
                            RoundedRectangle(cornerRadius: 2)
                                .fill(scored.score.level.color.opacity(0.2))
                                .frame(width: 40, height: 4)
                                .overlay(
                                    GeometryReader { g in
                                        RoundedRectangle(cornerRadius: 2)
                                            .fill(scored.score.level.color)
                                            .frame(width: g.size.width * CGFloat(scored.score.numeric) / 100)
                                    }
                                )
                        }
                        
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.secondary)
                    }
                    .padding(16)
                    // Which row the open inspector belongs to (nothing marked it before).
                    .background(showInspector && selectedItem?.id == scored.id
                                ? Color.accentColor.opacity(0.12) : Color.clear)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(scored.item.displayName), startup impact \(scored.score.numeric) of 100, \(scored.score.level.rawValue)")
                .accessibilityAddTraits(showInspector && selectedItem?.id == scored.id ? .isSelected : [])
                
                if scored.id != filtered.last?.id {
                    Divider().padding(.leading, 76)
                }
            }
        }
        .background(.regularMaterial)
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
        )
    }

    private var loadingState: some View {
        VStack(spacing: 20) {
            ProgressView()
            Text("Analyzing startup impact...")
                .font(.headline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 400)
    }

    private var emptyStateText: String {
        if !searchText.isEmpty { return "No startup items match “\(searchText)”" }
        switch filter {
        case .all:       return "No startup items found"
        case .attention: return "No heavy startup items found"
        case .live:      return "None of your startup items are running right now"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 20) {
            Image(systemName: searchText.isEmpty ? "checkmark.seal.fill" : "magnifyingglass")
                .font(.system(size: 64))
                .foregroundStyle(.secondary.opacity(0.2))
            Text(emptyStateText)
                .font(.headline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 400)
    }

    // MARK: - Logic

    private func startMonitoring() {
        monitor.beginForeground("startup")
        monitor.start()
        if !manager.hasLoadedOnce && !manager.isLoading { manager.refresh() }
        cancellables.removeAll()   // never stack subscriptions across repeated onAppear

        manager.$isLoading
            .filter { !$0 }
            .combineLatest(monitor.$allProcesses)
            .receive(on: DispatchQueue.main)
            .sink { [weak scorer, weak manager] _, processes in
                guard let s = scorer, let m = manager, !m.isLoading else { return }
                s.scoreAll(m.items, liveProcesses: processes)
            }
            .store(in: &cancellables)
    }

    private func stopMonitoring() {
        // The monitor is shared with the rest of the app — release our claim, never stop it.
        monitor.endForeground("startup")
        cancellables.removeAll()
    }
}

// MARK: — Score Row


// MARK: — Supporting views

struct LivePill: View {
    let label: String
    let icon:  String
    let color: Color
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 9))
            Text(label).font(.system(size: 10, weight: .medium, design: .monospaced))
        }
        .foregroundColor(color)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(color.opacity(0.1))
        .cornerRadius(5)
    }
}

struct LevelBadge: View {
    let level: StartupScore.Level
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: level.icon).font(.system(size: 8))
            Text(level.rawValue).font(.system(size: 8, weight: .bold))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(level.color)
        .cornerRadius(4)
    }
}

struct SourceBadge: View {
    let source: StartupScore.Source
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: source.icon).font(.system(size: 8))
            Text(source.label).font(.system(size: 8))
        }
        .foregroundColor(source == .live ? .green : .secondary)
        .padding(.horizontal, 4).padding(.vertical, 2)
        .background(source == .live
                    ? Color.green.opacity(0.12)
                    : Color.secondary.opacity(0.1))
        .cornerRadius(4)
    }
}

struct ScoreBar: View {
    let value: Int
    let color: Color
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(color.opacity(0.2))
                RoundedRectangle(cornerRadius: 3).fill(color)
                    .frame(width: geo.size.width * CGFloat(max(0, min(100, value))) / 100.0)
                    .animation(.easeInOut(duration: 0.3), value: value)
            }
        }
    }
}


