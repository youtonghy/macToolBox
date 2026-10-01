import Foundation

/// Hosted unit tests launch the full app with the installed app's bundle
/// identifier, defaults, and system-wide service names. Its launch side effects
/// would act on the user's real installation: re-registering the power helper
/// to the test build broke authorized sampling, and the CLI socket, hotkeys,
/// display, and audio control are just as global.
enum TestHostEnvironment {
    /// XCTest sets these before the host app launches, i.e. before the test
    /// bundle (and `XCTestCase`) is loaded.
    static func isHostingTests(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
            .contains { environment[$0] != nil }
    }
}
