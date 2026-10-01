import XCTest
@testable import ToolBoxCore

final class TestHostEnvironmentTests: XCTestCase {
    /// The hosting app checked this same environment at launch, so it skipped
    /// re-registering the installed app's power helper and other global services.
    func testThisTestHostIsDetected() {
        XCTAssertTrue(TestHostEnvironment.isHostingTests())
    }

    func testOrdinaryLaunchIsNotATestHost() {
        XCTAssertFalse(TestHostEnvironment.isHostingTests(environment: [:]))
        XCTAssertFalse(TestHostEnvironment.isHostingTests(environment: ["PATH": "/usr/bin"]))
        XCTAssertTrue(TestHostEnvironment.isHostingTests(environment: ["XCTestSessionIdentifier": "1"]))
    }
}
