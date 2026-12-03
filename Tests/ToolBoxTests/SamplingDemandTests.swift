import XCTest
@testable import ToolBoxCore

final class SamplingDemandTests: XCTestCase {
    func testNothingIsSampledWhileNothingIsOnScreen() {
        let demand = SamplingDemand.resolve(
            panelShown: false,
            visibleElements: Set(MenuBarElementID.allCases),
            settingsVisible: false,
            settingsTab: .customization
        )
        XCTAssertEqual(demand, SamplingDemand())
    }

    func testOpenPanelSamplesOnlyElementsTheUserShows() {
        let demand = SamplingDemand.resolve(
            panelShown: true,
            visibleElements: [.cableStatus, .displayControl],
            settingsVisible: false,
            settingsTab: nil
        )
        XCTAssertEqual(demand, SamplingDemand(power: false, cables: true, wifi: false))
    }

    func testSettingsTabsSampleWhatTheyShow() {
        func demand(_ tab: SettingsTab, visible: Bool = true) -> SamplingDemand {
            SamplingDemand.resolve(panelShown: false, visibleElements: [], settingsVisible: visible, settingsTab: tab)
        }
        XCTAssertEqual(demand(.customization), SamplingDemand(power: true, cables: true, wifi: true))
        XCTAssertEqual(demand(.cables), SamplingDemand(power: false, cables: true, wifi: false))
        XCTAssertEqual(demand(.wifi), SamplingDemand(power: false, cables: false, wifi: true))
        XCTAssertEqual(demand(.about), SamplingDemand())
        XCTAssertEqual(demand(.cables, visible: false), SamplingDemand())
    }

    @MainActor
    func testGateStartsImmediatelyAndStopsAfterLinger() async throws {
        var applied: [Bool] = []
        let gate = SamplingDemandGate(linger: .milliseconds(50)) { applied.append($0) }

        gate.update(needed: true)
        gate.update(needed: true)
        XCTAssertEqual(applied, [true])

        gate.update(needed: false)
        XCTAssertEqual(applied, [true], "stop waits for the linger period")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(applied, [true, false])
        XCTAssertFalse(gate.isRunning)
    }

    @MainActor
    func testReopeningWithinLingerKeepsSamplerRunning() async throws {
        var applied: [Bool] = []
        let gate = SamplingDemandGate(linger: .milliseconds(100)) { applied.append($0) }

        gate.update(needed: true)
        gate.update(needed: false)
        gate.update(needed: true)
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertEqual(applied, [true])
        XCTAssertTrue(gate.isRunning)
    }

    @MainActor
    func testStopNowSkipsLinger() {
        var applied: [Bool] = []
        let gate = SamplingDemandGate(linger: .seconds(60)) { applied.append($0) }

        gate.update(needed: true)
        gate.update(needed: false)
        gate.stopNow()

        XCTAssertEqual(applied, [true, false])
    }
}
