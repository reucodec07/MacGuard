import SwiftUI
import Combine

struct ProcessMonitorView: View {
    @State private var searchText = ""
    @ObservedObject private var monitor = ProcessMonitor.shared
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var network = NetworkMonitor.shared
    @State private var hoveredPID: Int32?
    @State private var selectedPID: Int32?
    @State private var showInspector = false
    @State private var toast: Toast?
    @FocusState private var searchFocused: Bool
    /// How many rows the list shows (20 was hard-coded with no way to see more).
    @AppStorage("activityRowLimit") private var rowLimit = 20

    /// With no search text: the top of the current sort. With a search: look through *every*
    /// process (the old code only searched the 150 rows that happened to be on screen).
    private var displayed: [AppProcess] {
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return Array(monitor.processes.prefix(rowLimit)) }
        return Array(searchHits(q).prefix(50))
    }

    private func searchHits(_ q: String) -> [AppProcess] {
        monitor.allProcesses.filter {
            $0.name.lowercased().contains(q) ||
            "\($0.pid)".contains(q) ||
            $0.user.lowercased().contains(q)
        }
    }

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    toolbar

                    ScrollView {
                        VStack(spacing: 24) {
                            systemHealthGauges

                            processListSection
                        }
                        .padding(24)
                    }
                }

                InspectorPane(title: "Process Details", isPresented: $showInspector) {
                    inspectorContent
                }
            }

            if let t = toast {
                ToastView(toast: t) { toast = nil }
                    .id(t.id)
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear {
            monitor.beginForeground("activity")
            monitor.start()
            network.beginForeground("activity")
        }
        .onDisappear {
            monitor.endForeground("activity")
            network.endForeground("activity")
        }
        .onChange(of: settings.sortMode) { _ in monitor.refresh() }
        .sectionShortcuts(searchFocus: $searchFocused) { monitor.refresh() }
        .onReceive(monitor.$actionNotice.compactMap { $0 }) { notice in
            switch notice.kind {
            case .success: toast = .success(notice.text)
            case .info:    toast = .info(notice.text)
            case .error:   toast = .error(notice.text)
            }
            monitor.actionNotice = nil
        }
    }

    // MARK: - Components

    @ViewBuilder
    private var inspectorContent: some View {
        if let pid = selectedPID, let process = monitor.process(withPID: pid) {
            ProcessInspector(
                process: process,
                cpuHistory: monitor.cpuTrend(for: process),
                ramHistory: monitor.ramTrend(for: process),
                netRate: network.rate(for: process.pid),
                netAvailable: network.processDataAvailable
            )
        } else if selectedPID != nil {
            VStack(spacing: 10) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 32))
                    .foregroundColor(.secondary)
                Text("This process has exited.")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
        } else {
            Color.clear
        }
    }

    private var toolbar: some View {
        HStack(spacing: 16) {
            Text("Activity Monitor")
                .font(.system(size: 20, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            if monitor.isRunning {
                Circle()
                    .fill(Color.green)
                    .frame(width: 8, height: 8)
                    .shadow(color: .green.opacity(0.5), radius: 3)
                    .accessibilityLabel("Live")
            } else {
                Label("Paused", systemImage: "pause.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.orange)
            }

            Spacer()

            Picker("Sort", selection: $settings.sortMode) {
                ForEach(SortMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 150)

            TextField("Search Processes...", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 100, idealWidth: 200, maxWidth: 220)
                .focused($searchFocused)

            HStack(spacing: 8) {
                Button {
                    monitor.isRunning ? monitor.stop() : monitor.start()
                } label: {
                    Image(systemName: monitor.isRunning ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.bordered)
                .help(monitor.isRunning ? "Pause live updates" : "Resume live updates")
                .accessibilityLabel(monitor.isRunning ? "Pause live updates" : "Resume live updates")

                Button {
                    monitor.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .help("Refresh now (⌘R)")
                .accessibilityLabel("Refresh")
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(.regularMaterial)
    }

    private var systemHealthGauges: some View {
        let sys = monitor.system
        return HStack(spacing: 20) {
            GaugeCard(
                title: "System CPU",
                progress: sys.cpuPercent / 100.0,
                valueText: String(format: "%.0f", sys.cpuPercent),
                unit: "% of \(sys.coreCount) cores",
                color: .blue,
                history: monitor.systemCPUHistory,
                footnote: String(format: "Load %.2f · %.2f · %.2f", sys.load1, sys.load5, sys.load15)
            )

            GaugeCard(
                title: "Memory Used",
                progress: sys.memoryFraction,
                valueText: String(format: "%.1f", sys.memoryUsedGB),
                unit: String(format: "of %.0f GB", sys.memoryTotalGB),
                color: .purple,
                history: monitor.systemMemoryHistory
            )

            NetworkCard(network: network)
        }
    }

    private var processListSection: some View {
        let rows = displayed
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(searchText.isEmpty ? "Top Processes" : "Matching Processes")
                    .font(.headline)
                    .foregroundColor(.secondary)
                if !monitor.allProcesses.isEmpty {
                    Text("· \(monitor.allProcesses.count) running")
                        .font(.subheadline)
                        .foregroundColor(.secondary.opacity(0.8))
                }
                Spacer()
                if searchText.isEmpty {
                    Menu("Show \(rowLimit)") {
                        ForEach([20, 50, 100, 150], id: \.self) { count in
                            Button("Top \(count)") { rowLimit = count }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("How many processes to list")
                }
            }

            if let problem = monitor.pollError, monitor.allProcesses.isEmpty {
                BannerView(title: "Can't read the process list", subtitle: problem,
                           style: .critical, actionLabel: "Retry", action: { monitor.refresh() })
            } else if rows.isEmpty {
                Text(monitor.allProcesses.isEmpty ? "Collecting process data…" : "No processes match your search.")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                VStack(spacing: 0) {
                    ForEach(rows) { process in
                        ProcessMonitorRow(
                            process: process,
                            cpuHistory: monitor.cpuTrend(for: process),
                            ramHistory: monitor.ramTrend(for: process),
                            isHovered: hoveredPID == process.pid,
                            isSelected: showInspector && selectedPID == process.pid,
                            onSelect: {
                                selectedPID = process.pid
                                withAnimation { showInspector = true }
                            }
                        )
                        .onHover { hovered in
                            hoveredPID = hovered ? process.pid : nil
                        }
                        .contextMenu {
                            Button("Show Details") {
                                selectedPID = process.pid
                                withAnimation { showInspector = true }
                            }
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.selectFile(process.path, inFileViewerRootedAtPath: "")
                            }
                            Button("Copy PID") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString("\(process.pid)", forType: .string)
                            }
                            Button("Copy Path") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(process.path, forType: .string)
                            }
                            Divider()
                            Button("Quit \(process.name)") { monitor.quitProcess(process) }
                                .disabled(!process.isOwnedByCurrentUser)
                        }

                        if process.id != rows.last?.id {
                            Divider().padding(.leading, 48)
                        }
                    }
                }
                .background(.regularMaterial)
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                )

                if !searchText.isEmpty {
                    let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
                    let total = searchHits(q).count
                    if total > rows.count {
                        Text("Showing the first \(rows.count) of \(total) matches — type more to narrow it down.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }
}

private struct GaugeCard: View {
    let title: String
    let progress: Double      // 0…1
    let valueText: String
    let unit: String
    let color: Color
    let history: [Double]
    var footnote: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.secondary)

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(valueText)
                    .font(.system(size: 24, weight: .bold, design: .monospaced))
                Text(unit)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }

            ProgressView(value: min(1.0, max(0.0, progress)), total: 1.0)
                .tint(color)
                .scaleEffect(x: 1, y: 0.5, anchor: .center)

            if let footnote = footnote {
                Text(footnote)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }

            if history.count >= 2 {
                SparklineView(data: history, color: color, lineWidth: 1, showFill: false)
                    .frame(height: 20)
                    .opacity(0.4)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
        )
    }
}

private struct NetworkCard: View {
    @ObservedObject var network: NetworkMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Network")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.secondary)

            if network.systemAvailable {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down").font(.system(size: 11, weight: .bold)).foregroundColor(.teal)
                        Text(NetworkStats.rateLabel(network.rates.inBytesPerSec))
                            .font(.system(size: 15, weight: .bold, design: .monospaced))
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold)).foregroundColor(.orange)
                        Text(NetworkStats.rateLabel(network.rates.outBytesPerSec))
                            .font(.system(size: 15, weight: .bold, design: .monospaced))
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                }
                Text("\(NetworkStats.packetLabel(network.rates.inPacketsPerSec)) in · \(NetworkStats.packetLabel(network.rates.outPacketsPerSec)) out")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if network.downHistory.count >= 2 {
                    ZStack {
                        SparklineView(data: network.downHistory, color: .teal, lineWidth: 1, showFill: false)
                        SparklineView(data: network.upHistory, color: .orange, lineWidth: 1, showFill: false)
                    }
                    .frame(height: 20)
                    .opacity(0.5)
                }
            } else {
                Text("Unavailable")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.secondary)
                Text("MacGuard could not read the interface counters (netstat).")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial)
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }
}

private struct ProcessMonitorRow: View {
    let process: AppProcess
    let cpuHistory: [Double]
    let ramHistory: [Double]
    let isHovered: Bool
    let isSelected: Bool        // the row whose details are open in the inspector
    let onSelect: () -> Void
    
    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 16) {
                // Icon
                ZStack {
                    if let icon = AppIconCache.icon(forProcessPath: process.path) {
                        Image(nsImage: icon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 30, height: 30)
                    } else {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.primary.opacity(0.05))
                            .frame(width: 32, height: 32)
                        Text(String(process.name.prefix(1)).uppercased())
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.secondary)
                    }
                }
                .frame(width: 32, height: 32)
                
                VStack(alignment: .leading, spacing: 2) {
                    Text(process.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text("PID: \(process.pid)")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                
                Spacer()
                
                // Mini Sparks
                HStack(spacing: 12) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(String(format: "%.1f%%", process.cpuPercent))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(.blue)
                        SparklineView(data: cpuHistory, color: .blue, lineWidth: 1, showFill: false)
                            .frame(width: 40, height: 12)
                            .opacity(0.5)
                    }
                    .frame(width: 60)
                    
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(process.memoryMB >= 1024 ? String(format: "%.1fG", process.memoryMB/1024) : String(format: "%.0fM", process.memoryMB))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(.purple)
                        SparklineView(data: ramHistory, color: .purple, lineWidth: 1, showFill: false)
                            .frame(width: 40, height: 12)
                            .opacity(0.5)
                    }
                    .frame(width: 60)
                }
                
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
                    .opacity(isHovered ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(isSelected ? Color.accentColor.opacity(0.12)
                                   : (isHovered ? Color.primary.opacity(0.04) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
