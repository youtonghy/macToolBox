import Foundation

/// Pure behavior shared by the coordinator and hardware-independent tests.
/// Ported from https://github.com/jlxc2001/MacBook-Duo (LiveEffectPolicy).
enum DuoEffectPolicy {
    static func remaining(angle: Double, velocity: Double, endpoint: Double, preview: Bool) -> Double {
        if preview { return 0.35 }
        guard angle.isFinite, velocity.isFinite, endpoint.isFinite, endpoint > 0 else { return 0 }
        let prediction = max(-4, min(0, velocity * 0.04))
        return min(1, max(0, 1 - max(0, angle + prediction) / endpoint))
    }

    static func captureFPS(remaining: Double, velocity: Double) -> Int32 {
        remaining > 0.008 || abs(velocity) > 2 ? 30 : 2
    }

    /// Margin above the calibrated endpoint before the coordinator may drop
    /// to its slow idle cadence, so a lid starting to close from the idle
    /// state is noticed before the effect has to appear.
    static let idleAngleMargin = 5.0

    /// True when the lid is held open past the endpoint, the overlay is
    /// hidden and nothing is moving: the 60 Hz update loop, 30 Hz sensor
    /// polling and Metal rendering can drop to an idle cadence.
    static func isIdle(
        angle: Double,
        velocity: Double,
        endpoint: Double,
        remaining: Double,
        preview: Bool,
        overlayVisible: Bool
    ) -> Bool {
        guard !preview, !overlayVisible, remaining == 0,
              angle.isFinite, velocity.isFinite, endpoint.isFinite else { return false }
        return abs(velocity) <= 2 && angle >= endpoint + idleAngleMargin
    }

    /// Update-loop and sensor-poll intervals for the active and idle states.
    static func updateInterval(idle: Bool) -> TimeInterval { idle ? 0.1 : 1.0 / 60 }
    static func sensorPollInterval(idle: Bool) -> TimeInterval { idle ? 0.1 : 1.0 / 30 }

    static func retryDelay(failures: Int) -> TimeInterval {
        min(30, Double(max(1, failures)) * 2)
    }
}
