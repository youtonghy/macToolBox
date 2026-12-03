import CoreGraphics
import Foundation

struct DisplayControlValueKey: Hashable, Sendable {
    var displayID: CGDirectDisplayID
    var kind: DisplayControlKind
}

struct DisplayControlValueStore {
    private var values: [DisplayControlValueKey: DisplayControlValue] = [:]
    private var lastSuccessfulRawValues: [DisplayControlValueKey: UInt16] = [:]
    /// Last brightness handed to `brightnessMemory` per display; saving
    /// decodes, re-encodes and writes UserDefaults, so unchanged values
    /// (repeated probes, no-op writes) are skipped.
    private var lastRememberedBrightness: [DisplayBrightnessMemoryIdentity: Double] = [:]
    private let brightnessMemory: DisplayBrightnessRemembering

    init(brightnessMemory: DisplayBrightnessRemembering = DisplayBrightnessMemoryStore()) {
        self.brightnessMemory = brightnessMemory
    }

    /// The last value read from or written to the display, or nil when the
    /// current value is unknown (no successful read or write yet).
    func value(for key: DisplayControlValueKey) -> DisplayControlValue? {
        values[key]
    }

    /// Range used to quantize a write: the known value's range, or the MCCS
    /// conventional range before the display has reported its own.
    private func writeBaseline(for key: DisplayControlValueKey) -> DisplayControlValue {
        values[key] ?? Self.unobservedValue(kind: key.kind)
    }

    mutating func recordObserved(
        _ value: DisplayControlValue,
        for key: DisplayControlValueKey,
        identity: DisplayBrightnessMemoryIdentity? = nil
    ) {
        values[key] = value
        if lastSuccessfulRawValues[key] != value.rawCurrent {
            lastSuccessfulRawValues[key] = nil
        }
        if key.kind == .brightness, let identity {
            rememberBrightness(value.normalized, for: identity)
        }
    }

    private mutating func rememberBrightness(
        _ normalized: Double,
        for identity: DisplayBrightnessMemoryIdentity
    ) {
        if let last = lastRememberedBrightness[identity], abs(last - normalized) < 0.000_001 {
            return
        }
        lastRememberedBrightness[identity] = normalized
        brightnessMemory.save(normalized, for: identity)
    }

    mutating func capability(
        for key: DisplayControlValueKey,
        identity: DisplayBrightnessMemoryIdentity? = nil,
        observedValue: DisplayControlValue?
    ) -> DisplayControlCapability {
        if let observedValue {
            recordObserved(observedValue, for: key, identity: identity)
            return DisplayControlCapability(
                kind: key.kind,
                status: .available,
                value: observedValue,
                unavailableReason: nil
            )
        }

        // Brightness this app last set or read on the same physical display
        // stands in for an unreadable value; nothing else is assumed.
        if values[key] == nil,
           key.kind == .brightness,
           let identity,
           let remembered = brightnessMemory.load(for: identity) {
            values[key] = Self.unobservedValue(kind: key.kind, normalized: remembered)
        }

        return DisplayControlCapability(
            kind: key.kind,
            status: .writeOnly,
            value: value(for: key),
            unavailableReason: "Current value unavailable; DDC writes remain enabled."
        )
    }

    func rawValue(for key: DisplayControlValueKey, normalized: Double) throws -> UInt16 {
        guard normalized.isFinite, (0...1).contains(normalized) else {
            throw DisplayControlError.invalidValue(normalized)
        }
        if key.kind == .mute {
            return normalized >= 0.5 ? 1 : 2
        }

        let current = writeBaseline(for: key)
        guard current.rawMaximum > current.rawMinimum else {
            throw DisplayControlError.invalidRange(
                minimum: current.rawMinimum,
                maximum: current.rawMaximum
            )
        }
        let span = Double(current.rawMaximum - current.rawMinimum)
        let raw = Double(current.rawMinimum) + span * normalized
        return UInt16(min(max(raw.rounded(), Double(current.rawMinimum)), Double(current.rawMaximum)))
    }

    func shouldWrite(
        _ rawValue: UInt16,
        for key: DisplayControlValueKey,
        force: Bool = false
    ) -> Bool {
        if force { return true }
        return lastSuccessfulRawValues[key] != rawValue
    }

    /// Quantizes `normalized`, performs the hardware write only when the raw
    /// value changes (or `force` is set), and returns the resulting value.
    ///
    /// When the write is skipped because the raw value is unchanged, the
    /// stored normalized value still moves to the request: both map to the
    /// same hardware state, and callers that wait for `normalized` to reach
    /// their target (the smooth brightness worker) would otherwise never
    /// converge.
    mutating func applyWrite(
        normalized: Double,
        for key: DisplayControlValueKey,
        force: Bool,
        persist: Bool = true,
        identity: @autoclosure () -> DisplayBrightnessMemoryIdentity? = nil,
        perform: (UInt16) -> Bool
    ) throws -> DisplayControlValue {
        let rawValue = try rawValue(for: key, normalized: normalized)
        if shouldWrite(rawValue, for: key, force: force) {
            guard perform(rawValue) else {
                throw DisplayControlError.writeFailed(key.displayID, key.kind)
            }
            recordSuccessfulWrite(
                rawValue,
                normalized: normalized,
                for: key,
                identity: persist ? identity() : nil
            )
        } else if var value = values[key], value.rawCurrent == rawValue {
            value.normalized = normalized
            values[key] = value
            // The settled value of a ramp can land here when its raw value
            // was already written by the previous step; remember it anyway.
            if persist, key.kind == .brightness, let identity = identity() {
                rememberBrightness(normalized, for: identity)
            }
        }
        // A skipped write implies an earlier recorded write, so the value is
        // known here; the baseline only guards the unreachable case.
        return values[key] ?? writeBaseline(for: key)
    }

    mutating func recordSuccessfulWrite(
        _ rawValue: UInt16,
        normalized: Double,
        for key: DisplayControlValueKey,
        identity: DisplayBrightnessMemoryIdentity? = nil
    ) {
        var value = writeBaseline(for: key)
        value.timestamp = Date()
        value.rawCurrent = rawValue
        value.normalized = normalized
        values[key] = value
        lastSuccessfulRawValues[key] = rawValue
        if key.kind == .brightness, let identity {
            rememberBrightness(normalized, for: identity)
        }
    }

    mutating func retainDisplays(_ displayIDs: Set<CGDirectDisplayID>) {
        values = values.filter { displayIDs.contains($0.key.displayID) }
        lastSuccessfulRawValues = lastSuccessfulRawValues.filter {
            displayIDs.contains($0.key.displayID)
        }
    }

    mutating func invalidate(
        displayID: CGDirectDisplayID,
        kinds: Set<DisplayControlKind>
    ) {
        values = values.filter {
            $0.key.displayID != displayID || !kinds.contains($0.key.kind)
        }
        lastSuccessfulRawValues = lastSuccessfulRawValues.filter {
            $0.key.displayID != displayID || !kinds.contains($0.key.kind)
        }
    }

    /// A value on the MCCS conventional range (0...100, mute 0...2) for a
    /// display that has not reported its own. Used to quantize writes and to
    /// carry remembered brightness; never presented as a fresh reading.
    private static func unobservedValue(
        kind: DisplayControlKind,
        normalized: Double = 0
    ) -> DisplayControlValue {
        let maximum: UInt16 = kind == .mute ? 2 : 100
        let clamped = kind == .mute ? 0 : min(max(normalized, 0), 1)
        let raw = kind == .mute
            ? 2
            : UInt16(min(max((clamped * Double(maximum)).rounded(), 0), Double(maximum)))
        return DisplayControlValue(
            kind: kind,
            timestamp: Date(),
            rawCurrent: raw,
            rawMinimum: 0,
            rawMaximum: maximum,
            normalized: clamped
        )
    }
}
