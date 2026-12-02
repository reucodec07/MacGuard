import Foundation

/// Live network throughput and packet rates for the Activity tab and the menu-bar popover.
///
/// System-wide numbers come from `netstat -ib` every 2 s; per-process numbers from `nettop` (one
/// two-second run every ~6 s, because it is the heavy part). Nothing runs unless something on screen
/// asked for it (`beginForeground`), and everything fails soft: if a tool is missing or prints something
/// unexpected the corresponding figure is simply reported as unavailable.
@MainActor
final class NetworkMonitor: ObservableObject {
    static let shared = NetworkMonitor()

    @Published private(set) var rates = NetworkRates()
    @Published private(set) var downHistory: [Double] = []
    @Published private(set) var upHistory:   [Double] = []
    @Published private(set) var processRates: [Int32: ProcessNetRate] = [:]
    /// False when `netstat -ib` could not be read / understood.
    @Published private(set) var systemAvailable = true
    /// True once `nettop` has produced per-process figures.
    @Published private(set) var processDataAvailable = false

    private var owners = Set<String>()
    private var timer: Timer?
    private var last: (counters: [String: NetworkCounters], at: Date)?
    private var systemBusy = false
    private var processBusy = false
    private var tick = 0
    private var processFailures = 0
    private let historyLength = 60

    // MARK: Lifecycle — runs only while something is looking

    func beginForeground(_ owner: String) {
        owners.insert(owner)
        guard timer == nil else { return }
        sample()
        let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func endForeground(_ owner: String) {
        owners.remove(owner)
        guard owners.isEmpty else { return }
        timer?.invalidate()
        timer = nil
        last = nil                  // the next start must not compute a rate over the whole gap
        rates = NetworkRates()
    }

    func rate(for pid: Int32) -> ProcessNetRate? { processRates[pid] }

    // MARK: Sampling

    private func sample() {
        tick += 1
        sampleSystem()
        if tick % 3 == 1 { sampleProcesses() }
    }

    private func sampleSystem() {
        guard !systemBusy else { return }
        systemBusy = true
        Task { [weak self] in
            let out = await ProcessRunner.shared.run("/usr/sbin/netstat", ["-ib"], timeout: 4).stdout
            guard let self = self else { return }
            self.systemBusy = false
            let now = Date()
            guard let counters = NetworkStats.parseNetstat(out) else {
                self.systemAvailable = false
                return
            }
            self.systemAvailable = true
            if let previous = self.last {
                let r = NetworkStats.rates(previous: previous.counters, current: counters,
                                           seconds: now.timeIntervalSince(previous.at))
                self.rates = r
                self.downHistory = Array((self.downHistory + [r.inBytesPerSec]).suffix(self.historyLength))
                self.upHistory   = Array((self.upHistory   + [r.outBytesPerSec]).suffix(self.historyLength))
            }
            self.last = (counters, now)
        }
    }

    private func sampleProcesses() {
        guard !processBusy, processFailures < 3 else { return }      // give up quietly if nettop never works
        processBusy = true
        Task { [weak self] in
            let out = await ProcessRunner.shared.run("/usr/bin/nettop", NettopParser.arguments, timeout: 10).stdout
            guard let self = self else { return }
            self.processBusy = false
            let parsed = NettopParser.parse(out)
            if parsed.isEmpty {
                self.processFailures += 1
                if self.processFailures >= 3 { self.processDataAvailable = false; self.processRates = [:] }
                return
            }
            self.processFailures = 0
            self.processDataAvailable = true
            self.processRates = NettopParser.rates(fromDeltas: parsed, seconds: NettopParser.sampleSeconds)
        }
    }
}
