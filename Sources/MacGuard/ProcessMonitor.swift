import Foundation
import Darwin

struct AppProcess: Identifiable, Equatable {
    let pid: Int32
    var id: Int32 { pid }
    let name: String
    let path: String
    let cpuPercent: Double      // smoothed, % of one core (can exceed 100 for multi-threaded work)
    let rawCPU: Double          // un-smoothed sample
    let memoryMB: Double
    let threads: Int
    let uid: UInt32
    let user: String

    /// MacGuard can only signal processes that belong to the current user.
    var isOwnedByCurrentUser: Bool { uid == getuid() }
}

enum SortMode: String, CaseIterable {
    case cpu     = "CPU"
    case memory  = "RAM"
    case threads = "Threads"
}

/// Polls `ps` + the kernel's host statistics.
///
/// Threading model (the previous version mutated shared dictionaries from a background queue while
/// the main thread read them, and could start overlapping polls — a data race that can crash):
///   • all mutable bookkeeping lives on `queue` and is only touched there
///   • `refresh()` runs on the main thread, flips `isFetching` synchronously (so a second call is
///     really rejected), hands the work to `queue`, and publishes the finished result on main
final class ProcessMonitor: ObservableObject {
    static let shared = ProcessMonitor()

    @Published var processes:    [AppProcess]      = []
    @Published var allProcesses: [AppProcess]      = []
    @Published var cpuSnapshots: [Int32: [Double]] = [:]
    @Published var ramSnapshots: [Int32: [Double]] = [:]
    @Published var isRunning     = false
    @Published var isFetching    = false   // true only while a poll is in flight

    /// Real, machine-wide figures (not a sum of per-process numbers).
    @Published var system = SystemSnapshot()
    @Published var systemCPUHistory:    [Double] = []
    @Published var systemMemoryHistory: [Double] = []

    /// Set after a Quit / Force Kill attempt so the UI can tell the user what happened.
    /// Result of the last Quit / Force Kill, for the view to toast. A typed value instead of a string the
    /// view had to sniff for "Couldn…" — "already exited" used to show up as a green success.
    struct ActionNotice: Equatable {
        enum Kind { case success, info, error }
        let kind: Kind
        let text: String
    }
    @Published var actionNotice: ActionNotice?

    /// Non-nil while the process list cannot be read (e.g. `ps` could not run), so the UI can say
    /// so instead of showing an empty monitor forever.
    @Published var pollError: String?

    // MARK: main-thread state

    private var timer: Timer?
    private var foregroundOwners = Set<String>()

    // MARK: `queue`-confined state

    private let queue = DispatchQueue(label: "com.macguard.processmonitor", qos: .utility)
    private var lastSamples:     [Int32: (time: Double, timestamp: Date)] = [:]
    private var lastSmoothedCPU: [Int32: Double] = [:]
    private var cpuHistory:      [Int32: [Double]] = [:]
    private var ramHistory:      [Int32: [Double]] = [:]
    private var userNames:       [UInt32: String] = [:]
    private var lastTicks:       CPUTicks?
    private var sysCPUHistory:   [Double] = []
    private var sysMemHistory:   [Double] = []
    private var psNeedsFallback = false     // learned once if this system's ps rejects `wq`
    private var autoKill = AutoKillTracker(protectedNames: ProcessMonitor.protectedProcesses)

    static let protectedProcesses: Set<String> = [
        "kernel_task", "WindowServer", "launchd", "Finder", "Dock",
        "SystemUIServer", "loginwindow", "coreaudiod", "mds",
        "MacGuard", "Terminal", "iTerm2", "Xcode", "Visual Studio Code",
        "Code", "docker", "rustc", "go", "ffmpeg", "xcodebuild",
        "swift-frontend", "node", "python3", "ruby"
    ]

    private let historyLength = 20

    var sortMode: SortMode {
        get { SettingsManager.shared.sortMode }
        set { SettingsManager.shared.sortMode = newValue }
    }

    private var isBackground: Bool { foregroundOwners.isEmpty }
    private var pollInterval: TimeInterval { isBackground ? 30.0 : 2.0 }
    private var processLimit:  Int         { isBackground ? 15   : 150  }

    // MARK: - Foreground / background
    //
    // Several screens (menu-bar popover, Activity tab, Startup tab) want fast polling at the same
    // time. A simple on/off flag meant that closing the popover switched the visible Activity tab
    // back to the slow 30 s poll. Each screen now registers under its own name instead.

    func beginForeground(_ owner: String) {
        onMain {
            let wasBackground = self.foregroundOwners.isEmpty
            self.foregroundOwners.insert(owner)
            if wasBackground { self.restart() }
        }
    }

    func endForeground(_ owner: String) {
        onMain {
            guard self.foregroundOwners.remove(owner) != nil else { return }
            if self.foregroundOwners.isEmpty { self.restart() }
        }
    }

    // MARK: - Lifecycle

    func start() {
        onMain {
            guard !self.isRunning else { return }
            self.isRunning = true
            self.refresh()
            self.scheduleTimer()
        }
    }

    func stop() {
        onMain {
            self.timer?.invalidate()
            self.timer = nil
            self.isRunning = false
            // NOTE: intentionally do NOT clear `processes` — the last snapshot
            // stays visible so the list doesn't go blank when the user pauses.
        }
    }

    private func restart() {
        timer?.invalidate(); timer = nil
        if isRunning { refresh(); scheduleTimer() }
    }

    private func scheduleTimer() {
        let t = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in self?.refresh() }
        // .common so polling keeps going while a menu is open or a slider is being dragged.
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    // MARK: - Polling

    private struct PollResult {
        var all: [AppProcess]
        var display: [AppProcess]
        var cpu: [Int32: [Double]]
        var ram: [Int32: [Double]]
        var system: SystemSnapshot
        var sysCPU: [Double]
        var sysMem: [Double]
        var autoKilled: [AutoKillAction]
    }

    func refresh() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refresh() }
            return
        }
        guard !isFetching else { return }   // a poll is already running
        isFetching = true

        let sort      = sortMode
        let limit     = processLimit
        let settings  = SettingsManager.shared
        let killOn    = settings.autoKillEnabled
        let killLimit = settings.autoKillThreshold

        queue.async { [weak self] in
            guard let self = self else { return }
            let result = self.poll(sort: sort, limit: limit, autoKillEnabled: killOn, autoKillThreshold: killLimit)
            DispatchQueue.main.async { self.publish(result) }
        }
    }

    private func publish(_ result: PollResult?) {
        isFetching = false
        guard let r = result else {
            pollError = "MacGuard could not read the process list (/bin/ps failed to run or returned nothing)."
            return
        }
        pollError = nil

        allProcesses       = r.all
        processes          = r.display
        cpuSnapshots       = r.cpu
        ramSnapshots       = r.ram
        system             = r.system
        systemCPUHistory   = r.sysCPU
        systemMemoryHistory = r.sysMem

        let s = SettingsManager.shared
        if s.notificationsEnabled {
            for p in r.all where p.cpuPercent > s.cpuAlertThreshold || p.memoryMB > s.ramAlertThreshold {
                NotificationManager.shared.checkProcess(p)
            }
        }
        for action in r.autoKilled {
            NotificationManager.shared.notifyAutoKill(processName: action.name, cpu: action.cpu)
        }
    }

    /// Runs on `queue`.
    private func poll(sort: SortMode, limit: Int, autoKillEnabled: Bool, autoKillThreshold: Double) -> PollResult? {
        guard let psResult = PSParser.snapshotSync(preferFallback: psNeedsFallback) else { return nil }
        if psResult.usedFallback { psNeedsFallback = true }
        let now = Date()
        let rows = psResult.rows
        let myUID = getuid()

        var all: [AppProcess] = []
        all.reserveCapacity(rows.count)

        for row in rows {
            var rawCPU = 0.0
            var smoothed = 0.0
            if let prev = lastSamples[row.pid] {
                let wall = now.timeIntervalSince(prev.timestamp)
                let delta = row.cpuSeconds - prev.time
                // delta < 0 means the PID was recycled by a different process — start over.
                if wall > 0 && delta >= 0 {
                    rawCPU = delta / wall * 100.0
                    if !rawCPU.isFinite { rawCPU = 0 }          // a pathological sample must never become NaN/∞ downstream
                    let previousSmooth = lastSmoothedCPU[row.pid] ?? rawCPU
                    smoothed = 0.3 * rawCPU + 0.7 * previousSmooth
                    lastSmoothedCPU[row.pid] = smoothed
                } else {
                    lastSmoothedCPU.removeValue(forKey: row.pid)
                }
            }
            lastSamples[row.pid] = (time: row.cpuSeconds, timestamp: now)

            // Real thread count via libproc (own processes only); `wq` is a poor fallback.
            var threads = row.workqueueThreads
            if row.uid == myUID, let real = ProcessMonitor.threadCount(pid: row.pid) { threads = real }

            all.append(AppProcess(
                pid:        row.pid,
                name:       row.name,
                path:       row.command,
                cpuPercent: smoothed,
                rawCPU:     rawCPU,
                memoryMB:   ProcessMonitor.footprintMB(pid: row.pid) ?? row.rssKB / 1024.0,
                threads:    threads,
                uid:        row.uid,
                user:       userName(for: row.uid)
            ))
        }

        let sorted: [AppProcess]
        switch sort {
        case .cpu:     sorted = all.sorted { $0.cpuPercent > $1.cpuPercent }
        case .memory:  sorted = all.sorted { $0.memoryMB   > $1.memoryMB   }
        case .threads: sorted = all.sorted { $0.threads    > $1.threads    }
        }
        let display = Array(sorted.prefix(limit))

        // Forget bookkeeping for processes that are gone.
        let alive = Set(all.map { $0.pid })
        lastSamples     = lastSamples.filter     { alive.contains($0.key) }
        lastSmoothedCPU = lastSmoothedCPU.filter { alive.contains($0.key) }

        // Sparkline history is kept for the visible rows only.
        let shown = Set(display.map { $0.pid })
        cpuHistory = cpuHistory.filter { shown.contains($0.key) }
        ramHistory = ramHistory.filter { shown.contains($0.key) }
        for p in display {
            var c = cpuHistory[p.pid] ?? []
            c.append(p.cpuPercent)
            if c.count > historyLength { c.removeFirst(c.count - historyLength) }
            cpuHistory[p.pid] = c

            var r = ramHistory[p.pid] ?? []
            r.append(p.memoryMB)
            if r.count > historyLength { r.removeFirst(r.count - historyLength) }
            ramHistory[p.pid] = r
        }

        // Machine-wide stats.
        let snapshot = readSystem()
        sysCPUHistory.append(snapshot.cpuPercent)
        sysMemHistory.append(snapshot.memoryFraction * 100)
        if sysCPUHistory.count > 60 { sysCPUHistory.removeFirst(sysCPUHistory.count - 60) }
        if sysMemHistory.count > 60 { sysMemHistory.removeFirst(sysMemHistory.count - 60) }

        // Auto-kill policy (pure logic in AutoKillTracker).
        var performed: [AutoKillAction] = []
        if autoKillEnabled {
            let candidates = all.map { AutoKillCandidate(pid: $0.pid, name: $0.name, uid: $0.uid, cpu: $0.rawCPU) }
            let actions = autoKill.evaluate(candidates, threshold: autoKillThreshold,
                                            currentUID: UInt32(myUID), ownPID: getpid())
            for action in actions where KillGuard.canSignal(pid: action.pid, ownPID: getpid()) {
                let rc = Darwin.kill(action.pid, action.signal == .kill ? SIGKILL : SIGTERM)
                if rc == 0 { performed.append(action) }
            }
        } else {
            autoKill.reset()
        }

        return PollResult(all: sorted, display: display,
                          cpu: cpuHistory, ram: ramHistory,
                          system: snapshot, sysCPU: sysCPUHistory, sysMem: sysMemHistory,
                          autoKilled: performed)
    }

    private func userName(for uid: UInt32) -> String {
        if let cached = userNames[uid] { return cached }
        var name = String(uid)
        if let pw = getpwuid(uid_t(uid)), let cName = pw.pointee.pw_name {
            name = String(cString: cName)
        }
        userNames[uid] = name
        return name
    }

    // MARK: - Kernel statistics

    private func readSystem() -> SystemSnapshot {
        var snap = SystemSnapshot()
        snap.memoryTotalBytes = ProcessInfo.processInfo.physicalMemory
        if let ticks = ProcessMonitor.readCPUTicks() {
            if let previous = lastTicks {
                snap.cpuPercent = SystemMath.cpuUsagePercent(previous: previous, current: ticks)
            }
            lastTicks = ticks
        }
        snap.memoryUsedBytes = ProcessMonitor.readUsedMemory() ?? 0
        var load = [Double](repeating: 0, count: 3)
        if getloadavg(&load, 3) == 3 { snap.load1 = load[0]; snap.load5 = load[1]; snap.load15 = load[2] }
        return snap
    }

    private static func readCPUTicks() -> CPUTicks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { infoPtr -> kern_return_t in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        // cpu_ticks is a C array imported as a tuple: (user, system, idle, nice)
        return CPUTicks(user:   UInt64(info.cpu_ticks.0),
                        system: UInt64(info.cpu_ticks.1),
                        idle:   UInt64(info.cpu_ticks.2),
                        nice:   UInt64(info.cpu_ticks.3))
    }

    private static func readUsedMemory() -> UInt64? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) { statsPtr -> kern_return_t in
            statsPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return SystemMath.usedMemoryBytes(
            internalPages:   UInt64(stats.internal_page_count),
            purgeablePages:  UInt64(stats.purgeable_count),
            wiredPages:      UInt64(stats.wire_count),
            compressedPages: UInt64(stats.compressor_page_count),
            pageSize:        UInt64(getpagesize()))
    }

    /// The executable currently running as `pid` (nil if it is gone or not inspectable).
    private static func currentExecutablePath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(cString: buffer) : nil
    }

    /// A process's memory the way Activity Monitor's "Memory" column counts it (physical footprint: resident
    /// pages + compressed + swapped-out private memory). `ps`'s RSS ignores compression and double-counts
    /// shared pages, so the two columns disagreed wildly. Only available for the user's own processes;
    /// others fall back to RSS.
    private static func footprintMB(pid: Int32) -> Double? {
        var usage = rusage_info_current()
        let ok = withUnsafeMutablePointer(to: &usage) { ptr -> Bool in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0) == 0 }
        }
        guard ok, usage.ri_phys_footprint > 0 else { return nil }
        return Double(usage.ri_phys_footprint) / 1_048_576.0
    }

    private static func threadCount(pid: Int32) -> Int? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        let written = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        return written == size ? Int(info.pti_threadnum) : nil
    }

    // MARK: - Queries used by the views

    func cpuTrend(for process: AppProcess) -> [Double] { cpuSnapshots[process.pid] ?? [] }
    func ramTrend(for process: AppProcess) -> [Double] { ramSnapshots[process.pid] ?? [] }
    func history(for process: AppProcess)  -> [Double] { cpuTrend(for: process) }

    /// Latest data for a PID (the inspector holds only a PID so its numbers stay live).
    func process(withPID pid: Int32) -> AppProcess? {
        allProcesses.first { $0.pid == pid }
    }

    // MARK: - Manual actions

    @discardableResult
    func quitProcess(_ p: AppProcess) -> Bool { send(SIGTERM, to: p, done: "Asked \(p.name) to quit") }

    @discardableResult
    func forceKillProcess(_ p: AppProcess) -> Bool { send(SIGKILL, to: p, done: "Force-killed \(p.name)") }

    private func send(_ signal: Int32, to p: AppProcess, done: String) -> Bool {
        guard KillGuard.canSignal(pid: p.pid, ownPID: getpid()) else {
            actionNotice = .init(kind: .error, text: "MacGuard won't signal \(p.name) (PID \(p.pid)).")
            return false
        }
        // The list may be seconds old. If the process exited and macOS reused its PID for something
        // else of yours, signalling it would hit the wrong process — verify it is still the same program.
        if let current = ProcessMonitor.currentExecutablePath(pid: p.pid),
           (current as NSString).lastPathComponent != p.name {
            actionNotice = .init(kind: .info, text: "\(p.name) has already exited — PID \(p.pid) now belongs to another process, so nothing was signalled.")
            refresh()
            return false
        }
        if Darwin.kill(p.pid, 0) != 0 && errno == ESRCH {
            actionNotice = .init(kind: .info, text: "\(p.name) has already exited.")
            refresh()
            return false
        }
        if Darwin.kill(p.pid, signal) == 0 {
            actionNotice = .init(kind: .success, text: done)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.refresh() }
            return true
        }
        let reason = errno == EPERM
            ? "it belongs to \(p.user) — only your own processes can be signalled"
            : String(cString: strerror(errno))
        actionNotice = .init(kind: .error, text: "Couldn't stop \(p.name): \(reason).")
        return false
    }
}
