import XCTest
@testable import MacGuard

final class LaunchctlDisabledDBTests: XCTestCase {
    func testParsesModernFormat() {
        let out = """
        disabled services = {
        \t"com.apple.example" => disabled
        \t"com.foo.bar" => enabled
        \t"org.baz.agent" => disabled
        }
        """
        XCTAssertEqual(LaunchctlDisabledDB.disabledLabels(from: out), ["com.apple.example", "org.baz.agent"])
    }

    func testParsesLegacyBooleanFormat() {
        let out = "disabled services = {\n\t\"a.b\" => true\n\t\"c.d\" => false\n}\n"
        XCTAssertEqual(LaunchctlDisabledDB.disabledLabels(from: out), ["a.b"])
    }

    func testIgnoresNoiseErrorsAndCarriageReturns() {
        XCTAssertTrue(LaunchctlDisabledDB.disabledLabels(from: "").isEmpty)
        XCTAssertTrue(LaunchctlDisabledDB.disabledLabels(from: "Could not print disabled services: Operation not permitted").isEmpty)
        XCTAssertEqual(LaunchctlDisabledDB.disabledLabels(from: "\"x.y\" => disabled\r\"p.q\" => enabled\r"), ["x.y"])
        XCTAssertTrue(LaunchctlDisabledDB.disabledLabels(from: "\"\" => disabled").isEmpty)
        XCTAssertTrue(LaunchctlDisabledDB.disabledLabels(from: "\" => disabled").isEmpty)
    }

    func testOverridesDistinguishUnreadableFromEmptyAndExplicitlyEnabled() {
        let readableButEmpty = LaunchctlDisabledDB.parse("disabled services = {\n}\n")
        XCTAssertTrue(readableButEmpty.readable, "an empty but well-formed database is readable — nothing is overridden")
        XCTAssertTrue(readableButEmpty.disabled.isEmpty)

        XCTAssertFalse(LaunchctlDisabledDB.isReadable(""), "no output: we know nothing")
        XCTAssertFalse(LaunchctlDisabledDB.isReadable("Could not print disabled services: Operation not permitted"))

        let o = LaunchctlDisabledDB.parse("disabled services = {\n\t\"a.b\" => disabled\n\t\"c.d\" => enabled\n\t\"e.f\" => false\n}")
        XCTAssertTrue(o.readable)
        XCTAssertEqual(o.disabled, ["a.b"])
        XCTAssertEqual(o.enabled, ["c.d", "e.f"], "an explicit 'enabled' override also beats a plist's Disabled key")
    }
}
