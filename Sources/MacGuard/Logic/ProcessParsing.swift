import Foundation

// MARK: — `ps` output parsing
//
// Foundation-only so it can be unit-tested anywhere.

struct PSRow: Equatable {
    let pid: Int32
    let cpuSeconds: Double      // cumulative CPU time
    let rssKB: Double
    let workqueueThreads: Int   // `wq` — only a fallback for the real thread count
    let uid: UInt32
    let command: String         // full executable path (may contain spaces)

    var name: String {
        let last = (command as NSString).lastPathComponent
        return last.isEmpty ? command : last
    }
}

enum PSParser {
    /// Arguments for `/bin/ps`. `uid=` (numeric) is used rather than `user=` because macOS truncates
    /// user names to 8 characters, which silently broke every "is this my process?" comparison for
    /// longer account names.
    static let arguments = ["-axo", "pid=,time=,rss=,wq=,uid=,comm="]

    /// Same columns without `wq` — used when the system's `ps` rejects that keyword. (If it did, `ps`
    /// would exit with an error and the whole monitor would silently show nothing.)
    static let fallbackArguments = ["-axo", "pid=,time=,rss=,uid=,comm="]

    static func parse(_ output: String, hasWorkqueue: Bool = true) -> [PSRow] {
        var rows: [PSRow] = []
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            if let row = parseLine(rawLine, hasWorkqueue: hasWorkqueue) { rows.append(row) }
        }
        return rows
    }

    /// Fields: pid, time, rss, [wq], uid, comm. Only `comm` may contain spaces.
    static func parseLine(_ line: Substring, hasWorkqueue: Bool = true) -> PSRow? {
        let leading = hasWorkqueue ? 5 : 4
        var fields: [Substring] = []
        var rest = line[...]
        // Peel off the leading whitespace-delimited fields; whatever remains is the command.
        while fields.count < leading {
            rest = rest.drop(while: { $0 == " " || $0 == "\t" })
            guard !rest.isEmpty else { return nil }
            let end = rest.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? rest.endIndex
            fields.append(rest[rest.startIndex..<end])
            rest = rest[end...]
        }
        let command = rest.trimmingCharacters(in: .whitespaces)
        let uidField = hasWorkqueue ? fields[4] : fields[3]
        guard !command.isEmpty,
              let pid = Int32(fields[0]),
              let uid = UInt32(uidField) else { return nil }

        return PSRow(pid: pid,
                     cpuSeconds: parseCPUTime(String(fields[1])),
                     rssKB: Double(fields[2]) ?? 0,
                     workqueueThreads: hasWorkqueue ? (Int(fields[3]) ?? 0) : 0,
                     uid: uid,
                     command: command)
    }

    // MARK: running ps

    /// Runs `ps` synchronously with stderr discarded (an unread stderr pipe is a classic deadlock) and
    /// stdin closed. Returns nil if `ps` could not be launched at all.
    static func runSync(arguments: [String], executable: String = "/bin/ps") -> (output: String, status: Int32)? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (String(decoding: data, as: UTF8.self), task.terminationStatus)
    }

    /// One process snapshot. Tries the full column set first and falls back to the reduced one if
    /// the first attempt fails or yields nothing; `preferFallback` skips straight to the reduced set
    /// once we have learned the system needs it.
    static func snapshotSync(preferFallback: Bool = false) -> (rows: [PSRow], usedFallback: Bool)? {
        if !preferFallback,
           let full = runSync(arguments: arguments), full.status == 0 {
            let rows = parse(full.output, hasWorkqueue: true)
            if !rows.isEmpty { return (rows, false) }
        }
        guard let reduced = runSync(arguments: fallbackArguments), reduced.status == 0 else { return nil }
        let rows = parse(reduced.output, hasWorkqueue: false)
        return rows.isEmpty ? nil : (rows, true)
    }

    /// Accepts `ss.ss`, `mm:ss.ss` (minutes may exceed 59), `hh:mm:ss` and `dd-hh:mm:ss`.
    static func parseCPUTime(_ text: String) -> Double {
        var days = 0.0
        var body = text.trimmingCharacters(in: .whitespaces)
        if let dash = body.firstIndex(of: "-") {
            days = Double(body[body.startIndex..<dash]) ?? 0
            body = String(body[body.index(after: dash)...])
        }
        let parts = body.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) ?? 0 }
        var seconds = 0.0
        switch parts.count {
        case 3: seconds = parts[0] * 3600 + parts[1] * 60 + parts[2]
        case 2: seconds = parts[0] * 60 + parts[1]
        case 1: seconds = parts[0]
        default: seconds = 0
        }
        return days * 86_400 + seconds
    }
}

// MARK: — System-wide CPU / memory math
//
// The old gauges summed per-process numbers against hard-coded "8 cores" / "16 GB" ceilings.
// These helpers turn the raw host counters into the real figures Activity Monitor shows.

struct CPUTicks: Equatable {
    var user: UInt64
    var system: UInt64
    var idle: UInt64
    var nice: UInt64

    var total: UInt64 { user &+ system &+ idle &+ nice }
}

enum SystemMath {
    /// How far a 32-bit kernel tick counter moved. `host_statistics` hands back `natural_t` (32-bit)
    /// counters that are summed over every core, so each wraps after roughly 50 days of uptime on a
    /// 10-core Mac. A wrap is a small forward step (…, 4294967290, 4294967295, 0, 3); anything that
    /// would need an implausibly large step means the counters were reset, which is `nil`.
    static func tickDelta(_ current: UInt64, _ previous: UInt64) -> UInt64? {
        if current >= previous { return current - previous }
        let wrapped = (UInt64(1) << 32) - previous + current
        return wrapped < (UInt64(1) << 31) ? wrapped : nil
    }

    /// Busy percentage (0…100) between two tick samples; 0 if nothing elapsed or counters reset.
    /// (A wrapped counter used to read as "reset" and show a single 0 % sample.)
    static func cpuUsagePercent(previous: CPUTicks, current: CPUTicks) -> Double {
        guard let user = tickDelta(current.user, previous.user),
              let system = tickDelta(current.system, previous.system),
              let idle = tickDelta(current.idle, previous.idle),
              let nice = tickDelta(current.nice, previous.nice) else { return 0 }
        let totalDelta = Double(user &+ system &+ idle &+ nice)
        guard totalDelta > 0 else { return 0 }
        return min(100, max(0, (1.0 - Double(idle) / totalDelta) * 100.0))
    }

    /// "Memory Used" as Activity Monitor reports it: App Memory (internal − purgeable) + Wired + Compressed.
    static func usedMemoryBytes(internalPages: UInt64, purgeablePages: UInt64,
                                wiredPages: UInt64, compressedPages: UInt64,
                                pageSize: UInt64) -> UInt64 {
        let app = internalPages > purgeablePages ? internalPages - purgeablePages : 0
        return (app &+ wiredPages &+ compressedPages) &* pageSize
    }
}

struct SystemSnapshot: Equatable {
    var cpuPercent: Double = 0          // 0…100 across all cores
    /// 1 / 5 / 15-minute load averages (runnable tasks — above `coreCount` means the machine is oversubscribed).
    var load1: Double = 0
    var load5: Double = 0
    var load15: Double = 0
    var memoryUsedBytes: UInt64 = 0
    var memoryTotalBytes: UInt64 = 0
    var coreCount: Int = max(1, ProcessInfo.processInfo.activeProcessorCount)

    var memoryUsedGB: Double  { Double(memoryUsedBytes) / 1_073_741_824 }
    var memoryTotalGB: Double { Double(memoryTotalBytes) / 1_073_741_824 }
    var memoryFraction: Double {
        memoryTotalBytes == 0 ? 0 : min(1, Double(memoryUsedBytes) / Double(memoryTotalBytes))
    }
}

// MARK: — Auto-kill policy
//
// Pure state machine so the policy is testable. Behaviour:
//   • a process must exceed the threshold for `requiredHits` consecutive polls
//   • the first action is a polite SIGTERM (what the Settings screen has always promised —
//     the old code sent SIGKILL straight away)
//   • only if it keeps misbehaving for another `requiredHits` polls do we escalate to SIGKILL
//   • protected / foreign / low-PID processes are never touched

struct AutoKillAction: Equatable {
    enum Signal: Equatable { case terminate, kill }
    let pid: Int32
    let name: String
    let signal: Signal
    let cpu: Double
}

struct AutoKillCandidate {
    let pid: Int32
    let name: String
    let uid: UInt32
    let cpu: Double
}

struct AutoKillTracker {
    private var hits: [Int32: Int] = [:]
    private var terminated: Set<Int32> = []

    let requiredHits: Int
    let protectedNames: Set<String>

    init(requiredHits: Int = 3, protectedNames: Set<String>) {
        self.requiredHits = requiredHits
        self.protectedNames = protectedNames
    }

    mutating func reset() {
        hits.removeAll()
        terminated.removeAll()
    }

    mutating func evaluate(_ candidates: [AutoKillCandidate],
                           threshold: Double,
                           currentUID: UInt32,
                           ownPID: Int32) -> [AutoKillAction] {
        let alive = Set(candidates.map { $0.pid })
        hits = hits.filter { alive.contains($0.key) }
        terminated = terminated.filter { alive.contains($0) }

        var actions: [AutoKillAction] = []
        for c in candidates {
            guard c.cpu > threshold else {
                hits.removeValue(forKey: c.pid)
                terminated.remove(c.pid)
                continue
            }
            let count = (hits[c.pid] ?? 0) + 1
            guard count >= requiredHits else { hits[c.pid] = count; continue }
            hits[c.pid] = 0

            let eligible = c.pid > 100 && c.pid != ownPID && c.uid == currentUID
                && !protectedNames.contains(c.name)
            guard eligible else { continue }

            if terminated.contains(c.pid) {
                actions.append(AutoKillAction(pid: c.pid, name: c.name, signal: .kill, cpu: c.cpu))
                terminated.remove(c.pid)
            } else {
                actions.append(AutoKillAction(pid: c.pid, name: c.name, signal: .terminate, cpu: c.cpu))
                terminated.insert(c.pid)
            }
        }
        return actions
    }
}

// MARK: — Kill safety

enum KillGuard {
    /// Refuse to signal pid 0/1 (kernel/launchd), ourselves, or negative pids (process groups!).
    static func canSignal(pid: Int32, ownPID: Int32) -> Bool {
        pid > 1 && pid != ownPID
    }
}
