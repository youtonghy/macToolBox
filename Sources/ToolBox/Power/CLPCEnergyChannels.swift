import Foundation
import IOKit

/// AppleCLPC aggregate energy counters for macOS 27.
///
/// macOS 27 refreshes the IOReport "Energy Model" CPU/ANE/DRAM counters only for
/// Apple-entitled samplers (other processes see them frozen for minutes), while
/// AppleCLPC's "Energy Counters" stay live and need neither root nor entitlements.
/// They cannot be enumerated with IOReportCopyAllChannels, so the descriptors are
/// synthesised from per-driver report IDs (`index << 32 | key`).
///
/// Report IDs are from macmon's `src/clpc.rs` (MIT License, Copyright (c) 2024
/// vladkens), generated from macOS 27.2 (26B123). Unknown drivers or other macOS
/// major versions return nil, so the sampler keeps using the Energy Model.
enum CLPCEnergyChannels {
    enum Kind: String, CaseIterable {
        case cpu = "CPU Energy"
        case gpu = "GPU Energy"
        case ane = "ANE"
        case dram = "DRAM"
    }

    struct Channel: Equatable {
        let id: UInt64
        let kind: Kind
    }

    static let supportedMajorVersion = 27

    private static let indices: [Kind: UInt64] = [.cpu: 16, .gpu: 25, .ane: 24, .dram: 26]

    // Keys identify the aggregate counters, including both dies on Ultra.
    private static let keys: [String: [Kind: UInt32]] = [
        "com.apple.driver.AppleT6000CLPCv3": [.cpu: 0x4747_9059, .gpu: 0x4519_BF1E, .ane: 0x9AAA_17F8, .dram: 0xD6CA_0CFB],
        "com.apple.driver.AppleT6002CLPC": [.cpu: 0xB501_816B, .gpu: 0x9E2C_3E8B, .ane: 0x14D5_A574, .dram: 0x7670_4B08],
        "com.apple.driver.AppleT6020CLPC": [.cpu: 0xE301_CD75, .gpu: 0x8F34_CC7A, .ane: 0x7415_FB0F, .dram: 0x2624_4BB6],
        "com.apple.driver.AppleT6022CLPC": [.cpu: 0x76F5_FD21, .gpu: 0x9062_4499, .ane: 0x3C09_7307, .dram: 0xE8F2_DDF9],
        "com.apple.driver.AppleT6030CLPC": [.cpu: 0xBE03_A01A, .gpu: 0x472D_6C9C, .ane: 0xB899_0C38, .dram: 0x2380_9C0F],
        "com.apple.driver.AppleT6031CLPC": [.cpu: 0xD81E_0084, .gpu: 0x1085_F98B, .ane: 0x313A_3BE1, .dram: 0x65FF_699D],
        "com.apple.driver.AppleT6032CLPC": [.cpu: 0xF4A2_1308, .gpu: 0x85E8_0513, .ane: 0x63DC_8E25, .dram: 0x63DC_AAE5],
        "com.apple.driver.AppleT6041CLPC": [.cpu: 0x263C_F1F0, .gpu: 0x22E4_CF59, .ane: 0x7849_FB5C, .dram: 0xFE93_2624],
        "com.apple.driver.AppleT6050CLPC": [.cpu: 0xD3AB_60BB, .gpu: 0x27CD_4CE5, .ane: 0x8C0F_1C59, .dram: 0xF3C8_1737],
        "com.apple.driver.AppleT6050dCLPC": [.cpu: 0x18B3_010E, .gpu: 0xEDEC_A11A, .ane: 0x188B_D883, .dram: 0xA331_96F9],
        "com.apple.driver.AppleT8103CLPCv3": [.cpu: 0x2CDD_31F2, .gpu: 0x21BE_CF42, .ane: 0x0667_FB81, .dram: 0xC0C2_0839],
        "com.apple.driver.AppleT8112CLPC": [.cpu: 0xB543_5137, .gpu: 0x638D_9D52, .ane: 0xEA08_9C36, .dram: 0x8B6E_0FAA],
        "com.apple.driver.AppleT8122CLPC": [.cpu: 0x54B5_1C99, .gpu: 0xCE2D_D9DC, .ane: 0x960A_FE2F, .dram: 0x0B96_41D3],
        "com.apple.driver.AppleT8132CLPC": [.cpu: 0x4A85_4D94, .gpu: 0x3B3E_3B79, .ane: 0x1FF4_A9EC, .dram: 0x9A44_D225],
        "com.apple.driver.AppleT8140CLPC": [.cpu: 0x9BF5_4436, .gpu: 0xEF70_589C, .ane: 0x569D_941B, .dram: 0x035F_5005],
        "com.apple.driver.AppleT8142CLPC": [.cpu: 0x4370_8744, .gpu: 0x6A01_0933, .ane: 0xBC5E_FDF0, .dram: 0xE136_33AA],
        "com.apple.driver.AppleT8152CLPC": [.cpu: 0x485D_4BFC, .gpu: 0x1178_4654, .ane: 0x9380_C6BB, .dram: 0xE17C_13BF],
    ]

    static func channels(bundle: String, majorVersion: Int) -> [Channel]? {
        guard majorVersion == supportedMajorVersion, let driverKeys = keys[bundle] else { return nil }
        return Kind.allCases.compactMap { kind in
            guard let index = indices[kind], let key = driverKeys[kind] else { return nil }
            return Channel(id: index << 32 | UInt64(key), kind: kind)
        }
    }

    /// IOReport channel descriptors for every AppleCLPC driver this Mac exposes.
    static func descriptors(
        majorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    ) -> [NSDictionary] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleCLPC"), &iterator)
            == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var result: [NSDictionary] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            var driverID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(entry, &driverID) == KERN_SUCCESS,
                  let bundle = IORegistryEntryCreateCFProperty(
                    entry, "CFBundleIdentifier" as CFString, kCFAllocatorDefault, 0
                  )?.takeRetainedValue() as? String,
                  let channels = channels(bundle: bundle, majorVersion: majorVersion) else { continue }
            result += channels.map { descriptor(driverID: driverID, channel: $0) }
        }
        return result
    }

    static func descriptor(driverID: UInt64, channel: Channel) -> NSDictionary {
        // IOReportTypes.h: simple integer format, power category, one element.
        let channelType: Int64 = 1 | (2 << 16) | (1 << 32)
        // Energy unit scaled to nanojoules.
        let unit: Int64 = (3 << 56) | (118 << 32)
        // IOReport getters cache derived fields in the descriptor, so it must be mutable.
        return NSMutableDictionary(dictionary: [
            "DriverID": NSNumber(value: Int64(bitPattern: driverID)),
            "DriverName": "AppleCLPC",
            "IOReportGroupName": "CLPC",
            "IOReportSubGroupName": "Energy Counters",
            "IOReportChannelInfo": ["IOReportChannelUnit": NSNumber(value: unit)],
            "LegendChannel": [
                NSNumber(value: Int64(bitPattern: channel.id)),
                NSNumber(value: channelType),
                channel.kind.rawValue,
            ],
        ])
    }
}
