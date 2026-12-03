import CoreGraphics
import Foundation

struct DisplayHardwareIdentity: Hashable, Sendable {
    var vendorNumber: UInt32?
    var modelNumber: UInt32?
    var serialNumber: UInt32?
}

struct DisplayCapabilityCacheKey: Hashable, Sendable {
    var displayID: CGDirectDisplayID
    var hardwareIdentity: DisplayHardwareIdentity
    var backendName: String
    var connectionToken: UInt64
}

struct DisplayCapabilityStore {
    private var reports: [DisplayCapabilityCacheKey: DDCCapabilityReport] = [:]
    /// Connections whose capability-string read (and model fallback) failed,
    /// with the uptime of the failure. A capability read is a multi-block DDC
    /// transaction with up to 11 retries, so a failing display must not be
    /// re-probed on every snapshot.
    private var failures: [DisplayCapabilityCacheKey: TimeInterval] = [:]

    var count: Int {
        reports.count
    }

    mutating func report(for key: DisplayCapabilityCacheKey) -> DDCCapabilityReport? {
        invalidateOtherConnections(for: key)
        return reports[key]
    }

    mutating func record(
        _ report: DDCCapabilityReport,
        for key: DisplayCapabilityCacheKey
    ) {
        invalidateOtherConnections(for: key)
        reports[key] = report
        failures[key] = nil
    }

    /// True while a failure recorded for `key` is younger than `retryInterval`.
    /// Older failures are dropped so the next probe tries the display again.
    mutating func hasRecentFailure(
        for key: DisplayCapabilityCacheKey,
        now: TimeInterval,
        retryInterval: TimeInterval
    ) -> Bool {
        invalidateOtherConnections(for: key)
        guard let failedAt = failures[key] else { return false }
        if now >= failedAt, now - failedAt < retryInterval {
            return true
        }
        failures[key] = nil
        return false
    }

    mutating func recordFailure(
        for key: DisplayCapabilityCacheKey,
        at now: TimeInterval
    ) {
        invalidateOtherConnections(for: key)
        failures[key] = now
    }

    /// Forgets every recorded failure so the next snapshot re-reads the
    /// capability string. Successful reports stay cached: they are keyed by
    /// the physical connection and do not change while it persists.
    mutating func invalidateFailures() {
        failures.removeAll()
    }

    mutating func retainConnections(_ keys: Set<DisplayCapabilityCacheKey>) {
        reports = reports.filter { keys.contains($0.key) }
        failures = failures.filter { keys.contains($0.key) }
    }

    mutating func invalidate(displayID: CGDirectDisplayID) {
        reports = reports.filter { $0.key.displayID != displayID }
        failures = failures.filter { $0.key.displayID != displayID }
    }

    private mutating func invalidateOtherConnections(for key: DisplayCapabilityCacheKey) {
        reports = reports.filter {
            $0.key.displayID != key.displayID || $0.key == key
        }
        failures = failures.filter {
            $0.key.displayID != key.displayID || $0.key == key
        }
    }
}
