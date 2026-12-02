import Foundation

// MARK: — Network throughput and packets
//
// System-wide numbers come from `netstat -ib` (64-bit counters per interface); per-process numbers from
// `nettop`. Both parsers are Foundation-only so they can be tested anywhere, and both are written to
// fail soft: an unrecognised layout yields "no data", never a wrong number.

struct NetworkCounters: Equatable {
    var inBytes: UInt64 = 0
    var outBytes: UInt64 = 0
    var inPackets: UInt64 = 0
    var outPackets: UInt64 = 0
}

struct NetworkRates: Equatable {
    var inBytesPerSec: Double = 0
    var outBytesPerSec: Double = 0
    var inPacketsPerSec: Double = 0
    var outPacketsPerSec: Double = 0
}

enum NetworkStats {

    /// Interfaces whose traffic is real traffic. VPN tunnels (utun), bridges, AWDL and the loopback
    /// carry the same bytes a second time (or never leave the machine), so counting them would double
    /// the numbers while a VPN is up.
    static func isCountedInterface(_ rawName: String) -> Bool {
        let name = rawName.lowercased()
        if name.hasPrefix("en") && name.dropFirst(2).allSatisfy({ $0.isNumber }) && name.count > 2 { return true }
        if name.hasPrefix("pdp_ip") { return true }       // cellular
        return false
    }

    /// Per-interface totals from `netstat -ib`. `nil` when no counted interface appears (so the UI can say
    /// "unavailable" rather than show zeros).
    ///
    ///     Name  Mtu   Network       Address            Ipkts Ierrs     Ibytes    Opkts Oerrs     Obytes  Coll
    ///     en0   1500  <Link#6>      aa:bb:cc:dd:ee:ff 555555     0 6666666666   444444     0 5555555555     0
    ///     en0   1500  192.168.1     192.168.1.5       555555     -  6666666666   444444     -  5555555555     -
    ///
    /// Only the `<Link#n>` row carries the interface's totals. The Address column can be empty, so the
    /// numbers are read from the right-hand end of the line.
    static func parseNetstat(_ output: String) -> [String: NetworkCounters]? {
        var result: [String: NetworkCounters] = [:]
        for rawLine in output.components(separatedBy: CharacterSet.newlines) {
            let tokens = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard tokens.count >= 10, tokens[2].hasPrefix("<Link#") else { continue }
            let name = tokens[0].trimmingCharacters(in: CharacterSet(charactersIn: "*"))
            guard isCountedInterface(name) else { continue }

            let n = tokens.count
            guard let ipkts = UInt64(tokens[n - 7]), let ibytes = UInt64(tokens[n - 5]),
                  let opkts = UInt64(tokens[n - 4]), let obytes = UInt64(tokens[n - 2]) else { continue }
            result[name] = NetworkCounters(inBytes: ibytes, outBytes: obytes, inPackets: ipkts, outPackets: opkts)
        }
        return result.isEmpty ? nil : result
    }

    /// Rates between two samples. Only interfaces present in both count (one that just appeared would
    /// otherwise contribute its whole lifetime total as a one-second burst), and a counter that went
    /// backwards contributes nothing.
    static func rates(previous: [String: NetworkCounters], current: [String: NetworkCounters],
                      seconds: Double) -> NetworkRates {
        guard seconds > 0 else { return NetworkRates() }
        func delta(_ c: UInt64, _ p: UInt64) -> Double { c >= p ? Double(c - p) : 0 }
        var inB = 0.0, outB = 0.0, inP = 0.0, outP = 0.0
        for (name, cur) in current {
            guard let prev = previous[name] else { continue }
            inB  += delta(cur.inBytes, prev.inBytes)
            outB += delta(cur.outBytes, prev.outBytes)
            inP  += delta(cur.inPackets, prev.inPackets)
            outP += delta(cur.outPackets, prev.outPackets)
        }
        return NetworkRates(inBytesPerSec: inB / seconds, outBytesPerSec: outB / seconds,
                            inPacketsPerSec: inP / seconds, outPacketsPerSec: outP / seconds)
    }

    /// "1.2 MB/s", "340 KB/s", "0 B/s".
    static func rateLabel(_ bytesPerSec: Double) -> String {
        let v = max(0, bytesPerSec)
        if v < 1_000          { return String(format: "%.0f B/s", v) }
        if v < 1_000_000      { return String(format: "%.0f KB/s", v / 1_000) }
        if v < 1_000_000_000  { return String(format: "%.1f MB/s", v / 1_000_000) }
        return String(format: "%.2f GB/s", v / 1_000_000_000)
    }

    static func packetLabel(_ perSec: Double) -> String {
        let v = max(0, perSec)
        return v < 10_000 ? String(format: "%.0f pkt/s", v) : String(format: "%.1fk pkt/s", v / 1_000)
    }
}

// MARK: — Per-process traffic (`nettop`)

struct ProcessNetCounters: Equatable {
    var name: String
    var bytesIn: UInt64
    var bytesOut: UInt64
}

struct ProcessNetRate: Equatable {
    var inBytesPerSec: Double = 0
    var outBytesPerSec: Double = 0
}

enum NettopParser {

    /// `nettop -P -L 1 -x -J bytes_in,bytes_out` prints CSV, one row per process named `name.pid`:
    ///
    ///     time,,bytes_in,bytes_out,
    ///     12:00:00.000000,Safari.4242,123456,7890,
    ///
    /// Columns are located by header name, not position. If several samples are present the last row
    /// of a process wins. Anything that does not parse is skipped.
    static func parse(_ output: String) -> [Int32: ProcessNetCounters] {
        var result: [Int32: ProcessNetCounters] = [:]
        var inIndex: Int?, outIndex: Int?
        for rawLine in output.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let fields = line.components(separatedBy: ",")

            if fields.contains(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "bytes_in" }) {
                inIndex  = fields.firstIndex { $0.trimmingCharacters(in: .whitespaces).lowercased() == "bytes_in" }
                outIndex = fields.firstIndex { $0.trimmingCharacters(in: .whitespaces).lowercased() == "bytes_out" }
                continue
            }
            guard let iIdx = inIndex, let oIdx = outIndex, fields.count > max(iIdx, oIdx), fields.count > 1 else { continue }

            let label = fields[1].trimmingCharacters(in: .whitespaces)
            guard let dot = label.lastIndex(of: "."),
                  let pid = Int32(label[label.index(after: dot)...]), pid > 0,
                  let bytesIn = byteCount(fields[iIdx]), let bytesOut = byteCount(fields[oIdx]) else { continue }
            let name = String(label[..<dot])
            result[pid] = ProcessNetCounters(name: name, bytesIn: bytesIn, bytesOut: bytesOut)
        }
        return result
    }

    /// Raw digits, or a value with a unit ("1.5 KiB") in case a build of `nettop` ignores `-x`.
    static func byteCount(_ text: String) -> UInt64? {
        let t = text.trimmingCharacters(in: .whitespaces)
        if let raw = UInt64(t) { return raw }
        let parts = t.split(separator: " ")
        guard parts.count == 2, let value = Double(parts[0]), value >= 0, value.isFinite else { return nil }
        let factor: Double
        switch parts[1].lowercased() {
        case "b":           factor = 1
        case "kib", "kb":   factor = 1_024
        case "mib", "mb":   factor = 1_048_576
        case "gib", "gb":   factor = 1_073_741_824
        default:            return nil
        }
        return UInt64(value * factor)
    }

    /// The arguments MacGuard runs: delta mode (`-d`) with two samples one second apart, so the LAST sample
    /// is exactly "bytes moved during the last second" — no need to subtract running totals, which drop
    /// whenever a connection closes.
    static let arguments = ["-P", "-d", "-L", "2", "-s", "1", "-x", "-J", "bytes_in,bytes_out"]
    static let sampleSeconds = 1.0

    /// Turns one delta sample (bytes during `seconds`) into per-second rates.
    static func rates(fromDeltas deltas: [Int32: ProcessNetCounters], seconds: Double) -> [Int32: ProcessNetRate] {
        guard seconds > 0 else { return [:] }
        return deltas.mapValues {
            ProcessNetRate(inBytesPerSec: Double($0.bytesIn) / seconds, outBytesPerSec: Double($0.bytesOut) / seconds)
        }
    }
}
