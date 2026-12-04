@testable import ToolBoxCore
import XCTest

final class CLPCEnergyChannelsTests: XCTestCase {
    func testReportIDsMatchIndependentCatalogEntries() throws {
        // Full IDs from macmon's 27.0.1 static catalog checks: M1 Ultra, M2, M5.
        let expected: [(String, [UInt64])] = [
            ("com.apple.driver.AppleT6002CLPC", [0x0000_0010_B501_816B, 0x0000_0019_9E2C_3E8B, 0x0000_0018_14D5_A574]),
            ("com.apple.driver.AppleT8112CLPC", [0x0000_0010_B543_5137, 0x0000_0019_638D_9D52, 0x0000_0018_EA08_9C36]),
            ("com.apple.driver.AppleT8142CLPC", [0x0000_0010_4370_8744, 0x0000_0019_6A01_0933, 0x0000_0018_BC5E_FDF0]),
        ]
        for (bundle, ids) in expected {
            let channels = try XCTUnwrap(CLPCEnergyChannels.channels(bundle: bundle, majorVersion: 27))
            XCTAssertEqual(channels.map(\.kind), [.cpu, .gpu, .ane, .dram])
            XCTAssertEqual(Array(channels.prefix(3).map(\.id)), ids)
        }
        let m5 = try XCTUnwrap(CLPCEnergyChannels.channels(bundle: "com.apple.driver.AppleT8142CLPC", majorVersion: 27))
        XCTAssertEqual(m5.last?.id, 0x0000_001A_E136_33AA)
    }

    func testUnknownDriversAndOtherMacOSVersionsKeepEnergyModel() {
        XCTAssertNil(CLPCEnergyChannels.channels(bundle: "com.apple.driver.AppleUnknownCLPC", majorVersion: 27))
        XCTAssertNil(CLPCEnergyChannels.channels(bundle: "AppleT8112CLPC", majorVersion: 27))
        for version in [15, 26, 28] {
            XCTAssertNil(CLPCEnergyChannels.channels(bundle: "com.apple.driver.AppleT8112CLPC", majorVersion: version))
        }
    }

    func testDescriptorIsAnEnergyChannelInNanojoules() {
        let channel = CLPCEnergyChannels.Channel(id: 0x0000_0010_D3AB_60BB, kind: .cpu)
        let descriptor = CLPCEnergyChannels.descriptor(driverID: 0x1_0000_063C, channel: channel)
        XCTAssertEqual(descriptor["IOReportGroupName"] as? String, "CLPC")
        XCTAssertEqual((descriptor["DriverID"] as? NSNumber)?.uint64Value, 0x1_0000_063C)
        let legend = descriptor["LegendChannel"] as? [Any]
        XCTAssertEqual((legend?.first as? NSNumber)?.uint64Value, channel.id)
        XCTAssertEqual(legend?.last as? String, "CPU Energy")
        XCTAssertTrue(descriptor is NSMutableDictionary)
    }

    /// On macOS 27 the Energy Model CPU counter is frozen for this process, so a
    /// valid CPU reading proves the live CLPC counters are in use.
    func testSamplerReadsLiveCPUPowerOnMacOS27() throws {
        guard !CLPCEnergyChannels.descriptors().isEmpty else {
            throw XCTSkip("No supported AppleCLPC driver on this Mac or macOS version.")
        }
        let sampler = try IOReportPowerSampler()
        XCTAssertTrue(sampler.usesCLPC)
        XCTAssertNil(try sampler.sample())
        Thread.sleep(forTimeInterval: 0.5)
        let reading = try XCTUnwrap(try sampler.sample())
        XCTAssertEqual(reading.invalidChannels, [])
        XCTAssertGreaterThan(reading.cpuChannelCount, 0)
        XCTAssertGreaterThan(reading.cpuWatts, 0)
        XCTAssertLessThan(reading.cpuWatts, 500)
    }
}
