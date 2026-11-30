import SwiftUI
import Foundation

struct MenuBarView: View {
    @ObservedObject var monitor: ProcessMonitor
    @ObservedObject private var network = NetworkMonitor.shared
    @State private var hoveredProcess: AppProcess?
    
    init(monitor: ProcessMonitor) {
        self.monitor = monitor
    }
    
    var body: some View {
        VStack(spacing: 0) {
            header
            
            ScrollView {
                VStack(spacing: 16) {
                    statsGrid

                    networkRow
                    
                    processSection
                }
                .padding(16)
            }
            
            footer
        }
        .frame(width: 320, height: 480)
        .background(.ultraThinMaterial)
        // Fast polling is switched on by MenuBarController while the popover is visible.
        .onAppear { monitor.refresh() }
    }

    // MARK: - Components

    private var header: some View {
        HStack {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 22, height: 22)
            
            Text("MacGuard")
                .font(.system(size: 14, weight: .bold))
            
            Spacer()
            
            Button {
                NotificationCenter.default.post(name: .openMacGuardWindow, object: nil, userInfo: nil)
            } label: {
                Image(systemName: "macwindow")
                    .font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .help("Open Main Window")
            .accessibilityLabel("Open main window")
            
            Button {
                NotificationCenter.default.post(name: .openSettingsWindow, object: nil, userInfo: nil)
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .help("Settings")
            .accessibilityLabel("Open settings")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial)
        .overlay(Divider(), alignment: .bottom)
    }

    private var statsGrid: some View {
        HStack(spacing: 12) {
            StatCard(
                title: "CPU",
                value: String(format: "%.0f%%", monitor.system.cpuPercent),
                icon: "cpu",
                color: .blue,
                history: monitor.systemCPUHistory
            )
            
            StatCard(
                title: "RAM",
                value: String(format: "%.1f GB", monitor.system.memoryUsedGB),
                icon: "memorychip",
                color: .purple,
                history: monitor.systemMemoryHistory
            )
        }
    }

    private var networkRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "network")
                .font(.system(size: 12))
                .foregroundColor(.teal)
            if network.systemAvailable {
                Label(NetworkStats.rateLabel(network.rates.inBytesPerSec), systemImage: "arrow.down")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                Label(NetworkStats.rateLabel(network.rates.outBytesPerSec), systemImage: "arrow.up")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                Spacer()
                Text(NetworkStats.packetLabel(network.rates.inPacketsPerSec + network.rates.outPacketsPerSec))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
            } else {
                Text("Network unavailable").font(.system(size: 11)).foregroundColor(.secondary)
                Spacer()
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(10)
        .background(.regularMaterial)
        .cornerRadius(12)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.1), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    private var processSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("TOP PROCESSES")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
                Spacer()
                Menu {
                    Button("Sort by CPU") { monitor.sortMode = .cpu; monitor.refresh() }
                    Button("Sort by RAM") { monitor.sortMode = .memory; monitor.refresh() }
                    Button("Sort by Threads") { monitor.sortMode = .threads; monitor.refresh() }
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .menuStyle(.borderlessButton)
                .help("Sort the list")
                .accessibilityLabel("Sort processes")
            }
            
            VStack(spacing: 8) {
                ForEach(monitor.processes.prefix(5)) { proc in
                    ProcessRow(proc: proc, isHovered: hoveredProcess == proc)
                        .onHover { hoveredProcess = $0 ? proc : nil }
                }
            }
            .animation(.spring(), value: monitor.processes)
        }
    }

    private var footer: some View {
        HStack {
            if !monitor.isRunning {
                Label("Paused", systemImage: "pause.circle")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            } else {
                StatusDot()
                Text("Live Monitoring")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            Button("Quit") {
                NSApp.terminate(nil)
            }
            .font(.system(size: 10, weight: .medium))
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial)
        .overlay(Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1), alignment: .top)
    }
}

// MARK: - Subviews

struct StatCard: View {
    let title: String
    let value: String
    let icon: String
    let color: Color
    let history: [Double]
    
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundColor(color)
                Text(title)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.secondary)
                Spacer()
            }
            
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .monospaced))

            if history.count >= 2 {
                SparklineView(data: history, color: color, lineWidth: 1, showFill: false)
                    .frame(height: 16)
                    .opacity(0.6)
            }
        }
        .padding(12)
        .background(.regularMaterial)
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
        )
    }
}

struct ProcessRow: View {
    let proc: AppProcess
    let isHovered: Bool
    
    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                if let icon = AppIconCache.icon(forProcessPath: proc.path) {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 24, height: 24)
                } else {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(0.05))
                        .frame(width: 28, height: 28)
                    Text(String(proc.name.prefix(1)).uppercased())
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: 28, height: 28)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(proc.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(String(format: "PID: %d", proc.pid))
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            if isHovered && proc.isOwnedByCurrentUser {
                Button {
                    ProcessMonitor.shared.quitProcess(proc)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.red.opacity(0.7))
                        .font(.system(size: 14))
                }
                .buttonStyle(.plain)
                .help("Quit \(proc.name)")
                .accessibilityLabel("Quit \(proc.name)")
            } else {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(String(format: "%.1f%%", proc.cpuPercent))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                    Text(proc.memoryMB >= 1024 ? String(format: "%.1fG", proc.memoryMB/1024) : String(format: "%.0fM", proc.memoryMB))
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(8)
        .background(isHovered ? Color.primary.opacity(0.05) : Color.clear)
        .cornerRadius(8)
        // The Quit button above only shows on hover, so give keyboard / VoiceOver / right-click users a way in too.
        .contextMenu {
            if proc.isOwnedByCurrentUser {
                Button("Quit \(proc.name)") { ProcessMonitor.shared.quitProcess(proc) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(proc.name), \(String(format: "%.1f", proc.cpuPercent)) percent CPU, \(Int(proc.memoryMB)) megabytes")
        .accessibilityActions {
            if proc.isOwnedByCurrentUser {
                Button("Quit \(proc.name)") { ProcessMonitor.shared.quitProcess(proc) }
            }
        }
    }
}

struct StatusDot: View {
    @State private var isPulsing = false
    
    var body: some View {
        ZStack {
            Circle()
                .fill(Color.green.opacity(0.3))
                .frame(width: 12, height: 12)
                .scaleEffect(isPulsing ? 1.4 : 1.0)
                .opacity(isPulsing ? 0 : 1)
            
            Circle()
                .fill(Color.green)
                .frame(width: 6, height: 6)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: false)) {
                isPulsing = true
            }
        }
    }
}
