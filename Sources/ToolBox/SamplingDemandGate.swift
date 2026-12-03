import Foundation

/// Turns a background sampler on while something on screen needs its data
/// and off again shortly after nothing does.
///
/// Starting is immediate so an opened panel gets fresh data right away.
/// Stopping waits for `linger` so quickly closing and reopening the menu
/// panel does not restart samplers (and reset IOReport/powermetrics warm-up)
/// every time.
@MainActor
final class SamplingDemandGate {
    private let linger: Duration
    private let apply: (Bool) -> Void
    private var pendingStop: Task<Void, Never>?
    private(set) var isRunning = false

    init(linger: Duration = .seconds(5), apply: @escaping (Bool) -> Void) {
        self.linger = linger
        self.apply = apply
    }

    func update(needed: Bool) {
        if needed {
            pendingStop?.cancel()
            pendingStop = nil
            guard !isRunning else { return }
            isRunning = true
            apply(true)
            return
        }

        guard isRunning, pendingStop == nil else { return }
        let linger = linger
        pendingStop = Task { [weak self] in
            try? await Task.sleep(for: linger)
            guard !Task.isCancelled else { return }
            self?.stopNow()
        }
    }

    /// Stops immediately, e.g. when the app is quitting.
    func stopNow() {
        pendingStop?.cancel()
        pendingStop = nil
        guard isRunning else { return }
        isRunning = false
        apply(false)
    }
}

/// Which visible surfaces need which samplers.
struct SamplingDemand: Equatable {
    var power = false
    var cables = false
    var wifi = false

    static func resolve(
        panelShown: Bool,
        visibleElements: Set<MenuBarElementID>,
        settingsVisible: Bool,
        settingsTab: SettingsTab?
    ) -> SamplingDemand {
        var demand = SamplingDemand()
        if panelShown {
            demand.power = visibleElements.contains(.chipPower)
            demand.cables = visibleElements.contains(.cableStatus)
            demand.wifi = visibleElements.contains(.wifiSignal)
        }
        guard settingsVisible, let settingsTab else { return demand }
        switch settingsTab {
        case .customization:
            // The customization tab renders live previews of every element.
            demand.power = true
            demand.cables = true
            demand.wifi = true
        case .cables:
            demand.cables = true
        case .wifi:
            demand.wifi = true
        default:
            break
        }
        return demand
    }
}
