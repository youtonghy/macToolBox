import Foundation

protocol CableSnapshotProviding: AnyObject {
    func snapshot() async throws -> CableSnapshot
    func watch(interval: TimeInterval) -> AsyncThrowingStream<CableSnapshot, Error>
}

extension CableSnapshotProviding {
    func watch() -> AsyncThrowingStream<CableSnapshot, Error> {
        watch(interval: 1.0)
    }
}

enum CableSnapshotError: Error, LocalizedError {
    case iokitUnavailable

    var errorDescription: String? {
        switch self {
        case .iokitUnavailable:
            return "IOKit cable registry data is unavailable on this Mac."
        }
    }
}

struct CableSnapshot: Codable, Equatable, Sendable {
    var timestamp: Date
    var ports: [CablePortSnapshot]
    var adapter: PowerAdapterSnapshot?
    var isDesktopMac: Bool
    var batteryFullyCharged: Bool?
    var batteryIsCharging: Bool?
}

struct CablePortSnapshot: Codable, Equatable, Identifiable, Sendable {
    var id: UInt64
    var name: String
    var className: String
    var type: String?
    var portNumber: Int?
    var connectionActive: Bool?
    var pdCapable: Bool
    var transportsSupported: [String]
    var transportsActive: [String]
    var transportsProvisioned: [String]
    var plugOrientation: Int?
    var cableIdentities: [CableIdentitySnapshot]
    var cableCapability: CableCapabilitySnapshot?
    var powerNegotiation: PowerNegotiationSnapshot?
    var dataTransport: DataTransportSnapshot?
    var displayTransport: DisplayTransportSnapshot?
}

struct PowerAdapterSnapshot: Codable, Equatable, Sendable {
    var name: String?
    var manufacturer: String?
    var model: String?
    var description: String?
    var watts: Int?
    var voltageMV: Int?
    var currentMA: Int?
    var adapterID: Int?
    var familyCode: Int?
}

struct PowerNegotiationSnapshot: Codable, Equatable, Sendable {
    var sourceName: String?
    var options: [PowerOptionSnapshot]
    var winningOption: PowerOptionSnapshot?
    var negotiatedWatts: Double?
    var chargerWatts: Double?
    var cableMaxWatts: Double?
    var likelyBottleneck: PowerBottleneck?
}

struct PowerOptionSnapshot: Codable, Equatable, Sendable {
    var voltageMV: Int
    var maxCurrentMA: Int
    var maxPowerMW: Int

    var watts: Double {
        Double(maxPowerMW) / 1_000.0
    }
}

enum PowerBottleneck: String, Codable, Equatable, Sendable {
    case cable
    case charger
    case mac
    case none
    case unknown
}

struct CableIdentitySnapshot: Codable, Equatable, Sendable {
    var endpoint: CableIdentityEndpoint
    var vendorID: Int?
    var productID: Int?
    var vendorName: String?
    var productName: String?
    var bcdDevice: Int?
    var specRevision: String?
    var vdos: [UInt32]
    var rawVDOData: Data?
}

enum CableIdentityEndpoint: String, Codable, Equatable, Sendable {
    case sop
    case sopPrime
    case sopDoublePrime
}

struct CableCapabilitySnapshot: Codable, Equatable, Sendable {
    var sourceEndpoint: CableIdentityEndpoint
    var vdoVersion: Int?
    var cableType: CableTypeSnapshot?
    var maxCurrentA: Double?
    var maxVoltageV: Double?
    var maxWatts: Double?
    var speedGbps: Double?
    var speedDescription: String?
    var cableLatency: Int?
    var cableTermination: Int?
    var eprCapable: Bool?
    var vbusThroughCable: Bool?
    var activeCable: Bool?
    var hasSOPDoublePrimeController: Bool?
    var warnings: [String]
}

enum CableTypeSnapshot: String, Codable, Equatable, Sendable {
    case passive
    case active
    case opticallyIsolated
    case unknown
}

struct DataTransportSnapshot: Codable, Equatable, Sendable {
    var active: Bool
    var usb3Signaling: Int?
    var usb3Description: String?
    var controllerCableSpeedGbps: Double?
    var cableAdvertisedSpeedGbps: Double?
    var effectiveSpeedGbps: Double?
    var dataRole: Int?
    var transportRestricted: Bool?
}

struct DisplayTransportSnapshot: Codable, Equatable, Sendable {
    var active: Bool
    var tunneled: Bool?
    var laneCount: Int?
    var maxLaneCount: Int?
    var linkRate: Int?
    var linkRateDescription: String?
    var estimatedPayloadGbps: Double?
    var hpdState: Int?
    var role: String?
    var sinkCount: Int?
    var monitors: [DisplayMonitorSnapshot]
}

struct DisplayMonitorSnapshot: Codable, Equatable, Sendable {
    var name: String?
    var productName: String?
    var vendorName: String?
    var productID: Int?
    var vendorID: Int?
    var serialNumber: String?
    var isVirtual: Bool?
}
