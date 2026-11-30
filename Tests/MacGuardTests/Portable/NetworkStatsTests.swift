import XCTest
@testable import MacGuard

final class NetworkStatsTests: XCTestCase {

    // Real layout of `netstat -ib` on macOS: the Address column is blank for lo0/utun link rows.
    private let netstat = """
    Name       Mtu   Network       Address            Ipkts Ierrs     Ibytes    Opkts Oerrs     Obytes  Coll
    lo0        16384 <Link#1>                        123456     0   12345678   123456     0   12345678     0
    lo0        16384 127           127.0.0.1         123456     -   12345678   123456     -   12345678     -
    gif0*      1280  <Link#2>                             0     0          0        0     0          0     0
    en0        1500  <Link#6>    aa:bb:cc:dd:ee:ff  5555555     0 6666666666  4444444     0 5555555555     0
    en0        1500  192.168.1     192.168.1.5        5555555     -  6666666666  4444444     -  5555555555     -
    en5*       1500  <Link#9>    aa:bb:cc:dd:ee:00       10     0       2000       20     0       3000     0
    utun3      1380  <Link#12>                        999999     0 9999999999   888888     0 8888888888     0
    bridge0    1500  <Link#13>   aa:bb:cc:dd:ee:11   777777     0 7777777777   666666     0 6666666666     0
    """

    func testParsesOnlyRealInterfacesFromTheLinkRows() throws {
        let parsed = try XCTUnwrap(NetworkStats.parseNetstat(netstat))
        XCTAssertEqual(Set(parsed.keys), ["en0", "en5"], "loopback, tunnels and bridges would double-count traffic")
        XCTAssertEqual(parsed["en0"], NetworkCounters(inBytes: 6_666_666_666, outBytes: 5_555_555_555,
                                                      inPackets: 5_555_555, outPackets: 4_444_444))
        XCTAssertEqual(parsed["en5"]?.inBytes, 2000, "a trailing * (interface down) is part of the display, not the name")
    }

    func testBlankAddressColumnStillParsesFromTheRight() throws {
        let line = "en1  1500  <Link#7>       100  0  2000  200  0  4000  0"
        let parsed = try XCTUnwrap(NetworkStats.parseNetstat(line))
        XCTAssertEqual(parsed["en1"], NetworkCounters(inBytes: 2000, outBytes: 4000, inPackets: 100, outPackets: 200))
    }

    func testGarbageYieldsNoDataNotZeros() {
        XCTAssertNil(NetworkStats.parseNetstat(""))
        XCTAssertNil(NetworkStats.parseNetstat("netstat: command not found"))
        XCTAssertNil(NetworkStats.parseNetstat("en0 1500 <Link#6> a b c d e f g"), "non-numeric counters")
        XCTAssertNil(NetworkStats.parseNetstat("lo0 16384 <Link#1> 1 0 2 3 0 4 0"), "only the loopback")
    }

    func testRatesAreDeltasPerSecond() {
        let a = ["en0": NetworkCounters(inBytes: 1_000, outBytes: 500, inPackets: 10, outPackets: 5)]
        let b = ["en0": NetworkCounters(inBytes: 5_000, outBytes: 1_500, inPackets: 50, outPackets: 15)]
        let r = NetworkStats.rates(previous: a, current: b, seconds: 2)
        XCTAssertEqual(r.inBytesPerSec, 2_000, accuracy: 0.001)
        XCTAssertEqual(r.outBytesPerSec, 500, accuracy: 0.001)
        XCTAssertEqual(r.inPacketsPerSec, 20, accuracy: 0.001)
        XCTAssertEqual(r.outPacketsPerSec, 5, accuracy: 0.001)
    }

    func testANewInterfaceDoesNotCountItsLifetimeTotalAsOneBurst() {
        let a = ["en0": NetworkCounters(inBytes: 100, outBytes: 100, inPackets: 1, outPackets: 1)]
        let b = ["en0": NetworkCounters(inBytes: 200, outBytes: 100, inPackets: 2, outPackets: 1),
                 "en5": NetworkCounters(inBytes: 9_000_000_000, outBytes: 9_000_000_000, inPackets: 9_000_000, outPackets: 9_000_000)]
        let r = NetworkStats.rates(previous: a, current: b, seconds: 1)
        XCTAssertEqual(r.inBytesPerSec, 100, accuracy: 0.001)
        XCTAssertEqual(r.inPacketsPerSec, 1, accuracy: 0.001)
    }

    func testCountersGoingBackwardsAndZeroIntervalsAreHarmless() {
        let a = ["en0": NetworkCounters(inBytes: 1_000, outBytes: 1_000, inPackets: 10, outPackets: 10)]
        let reset = ["en0": NetworkCounters(inBytes: 5, outBytes: 5, inPackets: 1, outPackets: 1)]
        XCTAssertEqual(NetworkStats.rates(previous: a, current: reset, seconds: 1), NetworkRates())
        XCTAssertEqual(NetworkStats.rates(previous: a, current: a, seconds: 0), NetworkRates())
        XCTAssertEqual(NetworkStats.rates(previous: a, current: a, seconds: -3), NetworkRates())
    }

    func testLabels() {
        XCTAssertEqual(NetworkStats.rateLabel(0), "0 B/s")
        XCTAssertEqual(NetworkStats.rateLabel(999), "999 B/s")
        XCTAssertEqual(NetworkStats.rateLabel(340_000), "340 KB/s")
        XCTAssertEqual(NetworkStats.rateLabel(1_250_000), "1.2 MB/s")
        XCTAssertEqual(NetworkStats.rateLabel(-5), "0 B/s")
        XCTAssertEqual(NetworkStats.packetLabel(1_230), "1230 pkt/s")
        XCTAssertEqual(NetworkStats.packetLabel(25_000), "25.0k pkt/s")
    }

    // MARK: nettop

    func testNettopParsesByHeaderName() {
        let out = """
        time,,bytes_in,bytes_out,
        12:00:00.000000,Safari.4242,123456,7890,
        12:00:00.000000,com.apple.WebKit.Networking.4300,1000,2000,
        12:00:00.000000,kernel_task.0,5,5,
        12:00:00.000000,not-a-process,1,1,
        """
        let parsed = NettopParser.parse(out)
        XCTAssertEqual(parsed[4242], ProcessNetCounters(name: "Safari", bytesIn: 123_456, bytesOut: 7_890))
        XCTAssertEqual(parsed[4300]?.name, "com.apple.WebKit.Networking", "the pid is what follows the LAST dot")
        XCTAssertNil(parsed[0], "pid 0 is the kernel, not a process to report on")
        XCTAssertEqual(parsed.count, 2)
    }

    func testNettopHandlesReorderedColumnsAndRepeatedSamples() {
        let out = """
        time,,bytes_out,bytes_in,
        12:00:00,App.10,1,2,
        time,,bytes_out,bytes_in,
        12:00:01,App.10,100,200,
        """
        XCTAssertEqual(NettopParser.parse(out)[10], ProcessNetCounters(name: "App", bytesIn: 200, bytesOut: 100),
                       "columns are found by name and the later sample wins")
    }

    func testNettopToleratesUnitsAndJunk() {
        XCTAssertEqual(NettopParser.byteCount("1024"), 1024)
        XCTAssertEqual(NettopParser.byteCount("1.5 KiB"), 1536)
        XCTAssertEqual(NettopParser.byteCount("2 MiB"), 2_097_152)
        XCTAssertNil(NettopParser.byteCount("lots"))
        XCTAssertNil(NettopParser.byteCount("-5"))
        XCTAssertNil(NettopParser.byteCount("-1.0 KiB"))
        XCTAssertTrue(NettopParser.parse("").isEmpty)
        XCTAssertTrue(NettopParser.parse("nettop: permission denied").isEmpty)
        XCTAssertTrue(NettopParser.parse("12:00:00,App.1,5,6,").isEmpty, "no header, no guessing")
    }

    func testProcessRatesFromADeltaSample() {
        let delta: [Int32: ProcessNetCounters] = [
            1: ProcessNetCounters(name: "A", bytesIn: 2_000, bytesOut: 400),
            2: ProcessNetCounters(name: "B", bytesIn: 0, bytesOut: 0),
        ]
        let r = NettopParser.rates(fromDeltas: delta, seconds: 2)
        XCTAssertEqual(r[1], ProcessNetRate(inBytesPerSec: 1_000, outBytesPerSec: 200))
        XCTAssertEqual(r[2], ProcessNetRate(inBytesPerSec: 0, outBytesPerSec: 0))
        XCTAssertTrue(NettopParser.rates(fromDeltas: delta, seconds: 0).isEmpty)
    }

    func testNettopArgumentsUseDeltaModeAndTwoSamples() {
        XCTAssertTrue(NettopParser.arguments.contains("-d"))
        XCTAssertEqual(NettopParser.arguments[NettopParser.arguments.firstIndex(of: "-L")! + 1], "2",
                       "the second sample is the one-second delta")
    }
}
