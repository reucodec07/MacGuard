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
}
