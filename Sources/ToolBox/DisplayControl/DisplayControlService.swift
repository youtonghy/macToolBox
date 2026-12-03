import AppKit
import Combine
import CoreGraphics
import Foundation
import OSLog

private final class DisplayControlReconfigurationContext {
    private let lock = NSLock()
    private weak var service: DisplayControlService?
    private var sessionID: UInt64?

    init(service: DisplayControlService) {
        self.service = service
    }

    func activate(sessionID: UInt64) {
        lock.lock()
        self.sessionID = sessionID
        lock.unlock()
    }

    func deactivate() {
        lock.lock()
        sessionID = nil
        lock.unlock()
    }

    // CoreGraphics can call from outside MainActor, so preserve the session at ingress.
    func dispatchReconfiguration() {
        lock.lock()
        let activeService = service
        let activeSessionID = sessionID
        lock.unlock()
        guard let activeService, let activeSessionID else { return }

        Task { @MainActor [weak activeService] in
            activeService?.handleDisplayReconfiguration(sessionID: activeSessionID)
        }
    }
}

private let displayControlReconfigurationCallback: CGDisplayReconfigurationCallBack = { _, _, userInfo in
    guard let userInfo else { return }
    let context = Unmanaged<DisplayControlReconfigurationContext>
        .fromOpaque(userInfo)
        .takeUnretainedValue()
    context.dispatchReconfiguration()
}

protocol DisplayControlLifecycleSleeper: Sendable {
    func sleep(nanoseconds: UInt64) async throws
}

struct TaskDisplayControlLifecycleSleeper: DisplayControlLifecycleSleeper {
    func sleep(nanoseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}

struct DisplayControlTiming: Sendable {
    var brightnessFrameDelayNanos: UInt64
    var refreshDebounceNanos: UInt64
    var reconfigurationRefreshDelayNanos: UInt64
    var wakeRefreshDelayNanos: UInt64

    static let live = DisplayControlTiming(
        brightnessFrameDelayNanos: 20_000_000,
        refreshDebounceNanos: 250_000_000,
        reconfigurationRefreshDelayNanos: 1_000_000_000,
        wakeRefreshDelayNanos: 3_000_000_000
    )
    static let immediateForTests = DisplayControlTiming(
        brightnessFrameDelayNanos: 0,
        refreshDebounceNanos: 0,
        reconfigurationRefreshDelayNanos: 0,
        wakeRefreshDelayNanos: 0
    )
}

private struct ControlWriteKey: Hashable {
    var displayID: CGDirectDisplayID
    var kind: DisplayControlKind
}

enum DisplayBrightnessWritePolicy: Equatable, Sendable {
    case manual
    case scheduled
}

private struct BrightnessWriteRequest: Equatable {
    var target: Double
    var smooth: Bool
    var force: Bool
    var policy: DisplayBrightnessWritePolicy
    /// Monotonic per-display sequence; a failure only rolls back state when
    /// the failed request is still the newest intent.
    var sequence: UInt64
}

/// One serial user intent for a display's audio controls. Volume and mute
/// changes are applied by a single per-display worker so interleaved calls
/// can never leave the hardware reflecting an older intent.
private struct AudioWriteRequest: Equatable {
    var volume: Double?
    var muted: Bool?
    var sequence: UInt64
}

private struct PendingControlRequest: Equatable {
    var target: Double
    var sequence: UInt64
}

private struct PendingPresetRequest: Equatable {
    var rawValue: UInt8
    var sequence: UInt64
}

@MainActor
final class DisplayControlService: ObservableObject {
    static let shared = DisplayControlService()

    @Published private(set) var snapshot = DisplayControlSnapshot(timestamp: Date(), displays: [])
    @Published private(set) var colorPresetErrors: [CGDirectDisplayID: String] = [:]
    /// Non-nil when the most recent refresh failed. A failed refresh keeps
    /// the last valid snapshot instead of publishing an empty topology, so
    /// consumers can distinguish "no displays" from "probe failed".
    @Published private(set) var lastRefreshError: String?

    private let provider: DisplayControlProviding
    private let timing: DisplayControlTiming
    private let observesSystemEvents: Bool
    private let lifecycleSleeper: any DisplayControlLifecycleSleeper
    private let logger = Logger(subsystem: "ToolBox", category: "DisplayControl")
    private lazy var displayReconfigurationContext = DisplayControlReconfigurationContext(service: self)

    private var refreshTask: Task<Void, Never>?
    /// Set by lifecycle refreshes and cleared once the provider has dropped
    /// its failed capability reads, so a later plain refresh that cancels the
    /// lifecycle one still performs the invalidation.
    private var capabilityReadRetryPending = false
    private var refreshAfterWritesTask: Task<Void, Never>?
    private var refreshAfterWritesID: UUID?
    private var lifecycleRefreshTask: Task<Void, Never>?
    private var lifecycleRefreshID: UUID?

    private var desiredValues: [ControlWriteKey: Double] = [:]
    private var lastSuccessfulValues: [ControlWriteKey: Double] = [:]
    private var userTargetKeys = Set<ControlWriteKey>()
    /// Capabilities from the most recently seeded snapshot. Because
    /// @Published emits on willSet, `snapshot` still reflects the previous
    /// topology while consumers react to a new emission — quantization must
    /// use the already-seeded (new) raw ranges.
    private var seededControlValues: [ControlWriteKey: DisplayControlValue] = [:]

    private var latestBrightnessRequests: [CGDirectDisplayID: BrightnessWriteRequest] = [:]
    private var brightnessWorkers: [CGDirectDisplayID: Task<Void, Never>] = [:]
    private var brightnessWorkerIDs: [CGDirectDisplayID: UUID] = [:]
    private var brightnessRequestSequences: [CGDirectDisplayID: UInt64] = [:]
    private let manualBrightnessWriteSubject = PassthroughSubject<
        (displayID: CGDirectDisplayID, normalizedValue: Double),
        Never
    >()
    private let brightnessWriteFailureSubject = PassthroughSubject<
        (displayID: CGDirectDisplayID, policy: DisplayBrightnessWritePolicy),
        Never
    >()

    private var pendingControlTargets: [ControlWriteKey: PendingControlRequest] = [:]
    private var controlWorkers: [ControlWriteKey: Task<Void, Never>] = [:]
    private var controlWorkerIDs: [ControlWriteKey: UUID] = [:]
    private var controlRequestSequences: [ControlWriteKey: UInt64] = [:]

    private var pendingAudioRequests: [CGDirectDisplayID: AudioWriteRequest] = [:]
    private var audioWorkers: [CGDirectDisplayID: Task<Void, Never>] = [:]
    private var audioWorkerIDs: [CGDirectDisplayID: UUID] = [:]
    private var audioRequestSequences: [CGDirectDisplayID: UInt64] = [:]

    private var pendingPresetTargets: [CGDirectDisplayID: PendingPresetRequest] = [:]
    private var presetWorkers: [CGDirectDisplayID: Task<Void, Never>] = [:]
    private var presetWorkerIDs: [CGDirectDisplayID: UUID] = [:]
    private var presetRequestSequences: [CGDirectDisplayID: UInt64] = [:]
    private var desiredPresetValues: [CGDirectDisplayID: UInt8] = [:]
    private var lastVerifiedPresetValues: [CGDirectDisplayID: UInt8] = [:]

    private var displayCallbackRegistered = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var started = false
    private var sessionID: UInt64 = 0
    private var isSuspended = false
    private var isWakeSettling = false
    /// Last observed connection token per display; a changed token under the
    /// same CGDirectDisplayID means the display was replugged.
    private var lastSeedTokens: [CGDirectDisplayID: UInt64?] = [:]

    init(
        provider: DisplayControlProviding = DarwinDisplayControlProvider(),
        timing: DisplayControlTiming = .live,
        observesSystemEvents: Bool = true,
        lifecycleSleeper: any DisplayControlLifecycleSleeper = TaskDisplayControlLifecycleSleeper()
    ) {
        self.provider = provider
        self.timing = timing
        self.observesSystemEvents = observesSystemEvents
        self.lifecycleSleeper = lifecycleSleeper
    }

    func start() {
        guard !started else { return }
        started = true
        sessionID &+= 1
        isSuspended = false
        isWakeSettling = false
        if observesSystemEvents {
            registerDisplayReconfigurationCallback()
            registerWorkspaceObservers(sessionID: sessionID)
        }
        refresh()
    }

    /// Test seam: publish a snapshot without going through the provider.
    func setSnapshotForTesting(_ snapshot: DisplayControlSnapshot) {
        seedValues(from: snapshot)
        self.snapshot = snapshot
    }

    func stop() {
        started = false
        sessionID &+= 1
        isSuspended = false
        isWakeSettling = false
        cancelLifecycleRefresh()
        refreshTask?.cancel()
        refreshTask = nil
        cancelPendingWrites()
        unregisterDisplayReconfigurationCallback()
        unregisterWorkspaceObservers()
    }

    func refresh() {
        refresh(retryingCapabilityReads: false)
    }

    /// `retryingCapabilityReads` is set for display reconfiguration and wake
    /// refreshes: the provider otherwise skips displays whose capability
    /// read failed, because re-probing them on every refresh is slow.
    private func refresh(retryingCapabilityReads: Bool) {
        guard !isSuspended else { return }
        if retryingCapabilityReads {
            capabilityReadRetryPending = true
        }

        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            do {
                if capabilityReadRetryPending {
                    await provider.invalidateCapabilityReadFailures()
                    try Task.checkCancellation()
                    capabilityReadRetryPending = false
                }
                let next = try await provider.snapshot()
                try Task.checkCancellation()
                lastRefreshError = nil
                // Seed BEFORE publishing: @Published emits on willSet, and
                // consumers (e.g. the schedule coordinator) may enqueue new
                // writes during the event — seeding afterwards would wipe
                // that fresh state on replug/removal.
                seedValues(from: next)
                snapshot = next
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                logger.error("Display control refresh failed: \(error.localizedDescription, privacy: .public)")
                // A transient provider failure must not be represented as an
                // empty topology: keep the last valid snapshot and surface
                // the error separately.
                lastRefreshError = error.localizedDescription
            }
        }
    }

    func readValue(
        displayID: CGDirectDisplayID,
        kind: DisplayControlKind
    ) async throws -> DisplayControlValue {
        try await provider.readValue(displayID: displayID, kind: kind)
    }

    var manualBrightnessWrites: AnyPublisher<
        (displayID: CGDirectDisplayID, normalizedValue: Double),
        Never
    > {
        manualBrightnessWriteSubject.eraseToAnyPublisher()
    }

    /// Reports hardware write failures for brightness requests, including
    /// the originating policy so scheduled writes can be retried.
    var brightnessWriteFailures: AnyPublisher<
        (displayID: CGDirectDisplayID, policy: DisplayBrightnessWritePolicy),
        Never
    > {
        brightnessWriteFailureSubject.eraseToAnyPublisher()
    }

    @discardableResult
    func writeValue(
        displayID: CGDirectDisplayID,
        kind: DisplayControlKind,
        normalizedValue: Double,
        options: DisplayControlWriteOptions = .none
    ) async throws -> DisplayControlValue {
        try await provider.writeValue(
            displayID: displayID,
            kind: kind,
            normalizedValue: normalizedValue,
            options: options
        )
    }

    func presentedValue(displayID: CGDirectDisplayID, kind: DisplayControlKind) -> Double? {
        desiredValues[ControlWriteKey(displayID: displayID, kind: kind)]
    }

    func presentedColorPreset(displayID: CGDirectDisplayID) -> UInt8? {
        desiredPresetValues[displayID]
    }

    func colorPresetError(displayID: CGDirectDisplayID) -> String? {
        colorPresetErrors[displayID]
    }

    func normalizedStep(displayID: CGDirectDisplayID, kind: DisplayControlKind) -> Double {
        let key = ControlWriteKey(displayID: displayID, kind: kind)
        let value = seededControlValues[key]
            ?? snapshot.displays
                .first(where: { $0.id == displayID })?
                .controls.first(where: { $0.kind == kind })?
                .value
        return Self.normalizedStep(for: value)
    }

    func quantizedValue(
        displayID: CGDirectDisplayID,
        kind: DisplayControlKind,
        normalizedValue: Double
    ) -> Double {
        let step = normalizedStep(displayID: displayID, kind: kind)
        let value = Self.clamp(normalizedValue)
        return Self.clamp((value / step).rounded() * step)
    }

    func writeBrightness(
        displayID: CGDirectDisplayID,
        normalizedValue: Double,
        smooth: Bool = true,
        policy: DisplayBrightnessWritePolicy = .manual
    ) {
        guard !isSuspended else { return }
        let key = ControlWriteKey(displayID: displayID, kind: .brightness)
        let target = quantizedValue(
            displayID: displayID,
            kind: .brightness,
            normalizedValue: normalizedValue
        )
        desiredValues[key] = target
        userTargetKeys.insert(key)

        let force = policy == .scheduled
        brightnessRequestSequences[displayID] = (brightnessRequestSequences[displayID] ?? 0) + 1
        latestBrightnessRequests[displayID] = BrightnessWriteRequest(
            target: target,
            smooth: smooth,
            force: force,
            policy: policy,
            sequence: brightnessRequestSequences[displayID] ?? 0
        )

        if policy == .manual {
            manualBrightnessWriteSubject.send((displayID, target))
        }

        guard brightnessWorkers[displayID] == nil else { return }

        let workerID = UUID()
        brightnessWorkerIDs[displayID] = workerID
        brightnessWorkers[displayID] = Task { [weak self] in
            await self?.runBrightnessWorker(
                displayID: displayID,
                workerID: workerID
            )
        }
    }

    func writeControl(
        displayID: CGDirectDisplayID,
        kind: DisplayControlKind,
        normalizedValue: Double
    ) {
        if kind == .brightness {
            writeBrightness(displayID: displayID, normalizedValue: normalizedValue)
            return
        }
        if kind == .volume {
            setVolume(displayID: displayID, normalizedValue: normalizedValue)
            return
        }
        if kind == .mute {
            setMuted(displayID: displayID, muted: normalizedValue >= 0.5)
            return
        }
        enqueueControlWrite(
            displayID: displayID,
            kind: kind,
            normalizedValue: normalizedValue
        )
    }

    func setVolume(displayID: CGDirectDisplayID, normalizedValue: Double) {
        guard !isSuspended else { return }
        let volumeKey = ControlWriteKey(displayID: displayID, kind: .volume)
        let muteKey = ControlWriteKey(displayID: displayID, kind: .mute)
        let target = quantizedValue(
            displayID: displayID,
            kind: .volume,
            normalizedValue: normalizedValue
        )
        desiredValues[volumeKey] = target
        desiredValues[muteKey] = target <= 0 ? 1 : 0
        userTargetKeys.insert(volumeKey)
        userTargetKeys.insert(muteKey)
        enqueueAudioRequest(displayID: displayID) { request in
            request.volume = target
            request.muted = target <= 0
        }
    }

    func setColorPreset(displayID: CGDirectDisplayID, rawValue: UInt8) {
        guard !isSuspended else { return }
        desiredPresetValues[displayID] = rawValue
        colorPresetErrors[displayID] = nil
        presetRequestSequences[displayID] = (presetRequestSequences[displayID] ?? 0) + 1
        pendingPresetTargets[displayID] = PendingPresetRequest(
            rawValue: rawValue,
            sequence: presetRequestSequences[displayID] ?? 0
        )
        guard presetWorkers[displayID] == nil else { return }

        let workerID = UUID()
        presetWorkerIDs[displayID] = workerID
        presetWorkers[displayID] = Task { [weak self] in
            await self?.runPresetWorker(displayID: displayID, workerID: workerID)
        }
    }

    func stepValue(displayID: CGDirectDisplayID, kind: DisplayControlKind, delta: Double) {
        let key = ControlWriteKey(displayID: displayID, kind: kind)
        // With an unknown current value, step from the midpoint rather than
        // an end of the range so a single key press cannot jump to 0 or 100%.
        let baseline = desiredValues[key]
            ?? snapshotValue(displayID: displayID, kind: kind)
            ?? Self.unknownValueStepBaseline
        let next = Self.clamp(baseline + delta)
        if kind == .brightness {
            writeBrightness(displayID: displayID, normalizedValue: next)
        } else if kind == .volume {
            setVolume(displayID: displayID, normalizedValue: next)
        } else {
            writeControl(displayID: displayID, kind: kind, normalizedValue: next)
        }
    }

    func setMuted(displayID: CGDirectDisplayID, muted: Bool) {
        guard !isSuspended else { return }
        let muteKey = ControlWriteKey(displayID: displayID, kind: .mute)
        desiredValues[muteKey] = muted ? 1 : 0
        userTargetKeys.insert(muteKey)
        enqueueAudioRequest(displayID: displayID) { request in
            request.muted = muted
        }
    }

    func toggleMute(displayID: CGDirectDisplayID) {
        let key = ControlWriteKey(displayID: displayID, kind: .mute)
        let current = desiredValues[key] ?? snapshotValue(displayID: displayID, kind: .mute) ?? 0
        writeControl(
            displayID: displayID,
            kind: .mute,
            normalizedValue: current >= 0.5 ? 0 : 1
        )
    }

    private func enqueueControlWrite(
        displayID: CGDirectDisplayID,
        kind: DisplayControlKind,
        normalizedValue: Double
    ) {
        guard !isSuspended else { return }
        let key = ControlWriteKey(displayID: displayID, kind: kind)
        let target = quantizedValue(
            displayID: displayID,
            kind: kind,
            normalizedValue: normalizedValue
        )
        desiredValues[key] = target
        userTargetKeys.insert(key)
        controlRequestSequences[key] = (controlRequestSequences[key] ?? 0) + 1
        pendingControlTargets[key] = PendingControlRequest(
            target: target,
            sequence: controlRequestSequences[key] ?? 0
        )
        guard controlWorkers[key] == nil else { return }

        let workerID = UUID()
        controlWorkerIDs[key] = workerID
        controlWorkers[key] = Task { [weak self] in
            await self?.runControlWorker(key: key, workerID: workerID)
        }
    }

    private func runBrightnessWorker(
        displayID: CGDirectDisplayID,
        workerID: UUID
    ) async {
        let key = ControlWriteKey(displayID: displayID, kind: .brightness)
        var transient = lastSuccessfulValues[key] ?? trustedSnapshotValue(
            displayID: displayID,
            kind: .brightness
        )
        var failedPolicy: DisplayBrightnessWritePolicy?
        var activeSequence: UInt64?

        while true {
            do {
                while brightnessWorkerIDs[displayID] == workerID,
                      let request = latestBrightnessRequests[displayID] {
                    try Task.checkCancellation()
                    failedPolicy = request.policy
                    activeSequence = request.sequence
                    let target = request.target
                    let next: Double
                    if !request.smooth || transient == nil {
                        next = target
                    } else if abs(target - transient!) < 0.01 {
                        next = target
                    } else {
                        let distance = target - transient!
                        let step = distance > 0
                            ? max(distance / 6, 0.01)
                            : min(distance / 6, -0.01)
                        next = Self.clamp(transient! + step)
                    }

                    var options: DisplayControlWriteOptions = request.force ? .force : .none
                    if next != target { options.insert(.intermediate) }
                    let value = try await provider.writeValue(
                        displayID: displayID,
                        kind: .brightness,
                        normalizedValue: next,
                        options: options
                    )
                    try Task.checkCancellation()
                    guard brightnessWorkerIDs[displayID] == workerID else { return }
                    transient = value.normalized
                    lastSuccessfulValues[key] = value.normalized

                    if let latest = latestBrightnessRequests[displayID],
                       latest.sequence == request.sequence,
                       abs(latest.target - value.normalized) < 0.0001 {
                        // Only complete when the successful write corresponds
                        // to the newest request: a newer same-target request
                        // (e.g. a scheduled force write) must still run.
                        latestBrightnessRequests[displayID] = nil
                        break
                    }
                    if timing.brightnessFrameDelayNanos > 0 {
                        try await Task.sleep(nanoseconds: timing.brightnessFrameDelayNanos)
                    } else {
                        await Task.yield()
                    }
                }
                finishBrightnessWorker(displayID: displayID, workerID: workerID)
                return
            } catch is CancellationError {
                finishBrightnessWorker(displayID: displayID, workerID: workerID)
                return
            } catch {
                guard brightnessWorkerIDs[displayID] == workerID else { return }
                logger.error("Brightness write failed: \(error.localizedDescription, privacy: .public)")
                // A newer intent was submitted while this write was in
                // flight: the failure belongs to the superseded request, so
                // keep the newer request and process it instead of rolling
                // it back.
                if let current = latestBrightnessRequests[displayID],
                   current.sequence != activeSequence {
                    continue
                }
                if let failedPolicy {
                    brightnessWriteFailureSubject.send((displayID, failedPolicy))
                }
                latestBrightnessRequests[displayID] = nil
                restoreDesiredValue(for: key)
                finishBrightnessWorker(displayID: displayID, workerID: workerID)
                return
            }
        }
    }

    private func finishBrightnessWorker(displayID: CGDirectDisplayID, workerID: UUID) {
        guard brightnessWorkerIDs[displayID] == workerID else { return }
        brightnessWorkers[displayID] = nil
        brightnessWorkerIDs[displayID] = nil
        scheduleRefreshWhenIdle()
    }

    private func runControlWorker(key: ControlWriteKey, workerID: UUID) async {
        while true {
            do {
                while controlWorkerIDs[key] == workerID,
                      let pending = pendingControlTargets.removeValue(forKey: key) {
                    try Task.checkCancellation()
                    let value = try await provider.writeValue(
                        displayID: key.displayID,
                        kind: key.kind,
                        normalizedValue: pending.target
                    )
                    try Task.checkCancellation()
                    guard controlWorkerIDs[key] == workerID else { return }
                    lastSuccessfulValues[key] = value.normalized
                }
                finishControlWorker(key: key, workerID: workerID)
                return
            } catch is CancellationError {
                finishControlWorker(key: key, workerID: workerID)
                return
            } catch {
                guard controlWorkerIDs[key] == workerID else { return }
                logger.error("Display control write failed: \(error.localizedDescription, privacy: .public)")
                // A newer target was enqueued while this write was in
                // flight: process it instead of rolling it back.
                if pendingControlTargets[key] != nil {
                    continue
                }
                restoreDesiredValue(for: key)
                finishControlWorker(key: key, workerID: workerID)
                return
            }
        }
    }

    private func finishControlWorker(key: ControlWriteKey, workerID: UUID) {
        guard controlWorkerIDs[key] == workerID else { return }
        controlWorkers[key] = nil
        controlWorkerIDs[key] = nil
        scheduleRefreshWhenIdle()
    }

    private func enqueueAudioRequest(
        displayID: CGDirectDisplayID,
        mutate: (inout AudioWriteRequest) -> Void
    ) {
        audioRequestSequences[displayID] = (audioRequestSequences[displayID] ?? 0) + 1
        var request = pendingAudioRequests[displayID]
            ?? AudioWriteRequest(volume: nil, muted: nil, sequence: audioRequestSequences[displayID] ?? 0)
        mutate(&request)
        request.sequence = audioRequestSequences[displayID] ?? 0
        pendingAudioRequests[displayID] = request
        guard audioWorkers[displayID] == nil else { return }

        let workerID = UUID()
        audioWorkerIDs[displayID] = workerID
        audioWorkers[displayID] = Task { [weak self] in
            await self?.runAudioWorker(displayID: displayID, workerID: workerID)
        }
    }

    private enum ControlWritability {
        case writable
        case notWritable
        /// The display is absent from the current snapshot; defer to the provider.
        case unknown
    }

    private func controlWritability(
        displayID: CGDirectDisplayID,
        kind: DisplayControlKind
    ) -> ControlWritability {
        guard let capability = snapshot.displays
            .first(where: { $0.id == displayID })?
            .controls.first(where: { $0.kind == kind }) else {
            return .unknown
        }
        return capability.status.isWritable ? .writable : .notWritable
    }

    private enum AudioPartResult {
        case success
        case failure(String)
        case aborted
    }

    /// Writes one audio control as part of an audio intent. Only commits
    /// the last-successful bookkeeping when the invoking worker still owns
    /// the display, so a stale worker cannot pollute a newer session.
    private func writeAudioPart(
        displayID: CGDirectDisplayID,
        kind: DisplayControlKind,
        normalizedValue: Double,
        workerID: UUID
    ) async -> AudioPartResult {
        do {
            let value = try await provider.writeValue(
                displayID: displayID,
                kind: kind,
                normalizedValue: normalizedValue
            )
            guard !Task.isCancelled,
                  audioWorkerIDs[displayID] == workerID else {
                return .aborted
            }
            lastSuccessfulValues[ControlWriteKey(displayID: displayID, kind: kind)] = value.normalized
            return .success
        } catch is CancellationError {
            return .aborted
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    private func runAudioWorker(displayID: CGDirectDisplayID, workerID: UUID) async {
        let volumeKey = ControlWriteKey(displayID: displayID, kind: .volume)
        let muteKey = ControlWriteKey(displayID: displayID, kind: .mute)

        while audioWorkerIDs[displayID] == workerID,
              let request = pendingAudioRequests.removeValue(forKey: displayID) {
            do {
                try Task.checkCancellation()
            } catch {
                break
            }
            let muteWritability = controlWritability(displayID: displayID, kind: .mute)
            let volumeWritability = controlWritability(displayID: displayID, kind: .volume)
            let muteTarget = request.muted.map { $0 ? 1.0 : 0.0 }

            // Ordering: unmute before raising volume (avoid a pop); mute
            // after lowering volume (never blast audio at the old level).
            var orderedParts: [(key: ControlWriteKey, value: Double, writable: Bool)] = []
            if let muteTarget, muteTarget == 0 {
                orderedParts.append((muteKey, 0, muteWritability != .notWritable))
            }
            if let volume = request.volume {
                orderedParts.append((volumeKey, volume, volumeWritability != .notWritable))
            }
            if let muteTarget, muteTarget == 1 {
                orderedParts.append((muteKey, 1, muteWritability != .notWritable))
            }

            for part in orderedParts {
                guard audioWorkerIDs[displayID] == workerID else {
                    finishAudioWorker(displayID: displayID, workerID: workerID)
                    return
                }
                if !part.writable {
                    // The display supports one audio control but not the
                    // other: skip the unsupported part instead of blocking
                    // (or rolling back) the supported one. A newer intent
                    // must not be rolled back by this superseded request —
                    // re-check currency here, not before the awaits.
                    logger.debug("Skipping unwritable audio part \(part.key.kind.rawValue, privacy: .public) for display \(displayID, privacy: .public).")
                    if audioRequestSequences[displayID] == request.sequence {
                        restoreDesiredValue(for: part.key)
                    }
                    continue
                }
                switch await writeAudioPart(
                    displayID: displayID,
                    kind: part.key.kind,
                    normalizedValue: part.value,
                    workerID: workerID
                ) {
                case .success:
                    continue
                case .aborted:
                    finishAudioWorker(displayID: displayID, workerID: workerID)
                    return
                case let .failure(message):
                    // A stale worker (replaced or stopped mid-write) must not
                    // roll back the newer session's desired state.
                    guard audioWorkerIDs[displayID] == workerID else {
                        finishAudioWorker(displayID: displayID, workerID: workerID)
                        return
                    }
                    logger.error("Audio write failed for \(part.key.kind.rawValue, privacy: .public) on display \(displayID, privacy: .public): \(message, privacy: .public)")
                    // Partial success stays; and if a newer intent was
                    // submitted mid-flight (the await may have taken a while),
                    // only it owns the desired state.
                    if audioRequestSequences[displayID] == request.sequence {
                        restoreDesiredValue(for: part.key)
                    }
                }
            }
        }
        finishAudioWorker(displayID: displayID, workerID: workerID)
    }

    private func finishAudioWorker(displayID: CGDirectDisplayID, workerID: UUID) {
        guard audioWorkerIDs[displayID] == workerID else { return }
        audioWorkers[displayID] = nil
        audioWorkerIDs[displayID] = nil
        scheduleRefreshWhenIdle()
    }

    private func runPresetWorker(displayID: CGDirectDisplayID, workerID: UUID) async {
        while true {
            do {
                while presetWorkerIDs[displayID] == workerID,
                      let pending = pendingPresetTargets.removeValue(forKey: displayID) {
                    try Task.checkCancellation()
                    let result = try await provider.writeColorPreset(
                        displayID: displayID,
                        rawValue: pending.rawValue
                    )
                    try Task.checkCancellation()
                    guard presetWorkerIDs[displayID] == workerID else { return }
                    lastVerifiedPresetValues[displayID] = result.verifiedRawValue
                    if pendingPresetTargets[displayID] == nil {
                        desiredPresetValues[displayID] = result.verifiedRawValue
                    }
                    colorPresetErrors[displayID] = nil
                }
                finishPresetWorker(displayID: displayID, workerID: workerID)
                return
            } catch is CancellationError {
                finishPresetWorker(displayID: displayID, workerID: workerID)
                return
            } catch {
                guard presetWorkerIDs[displayID] == workerID else { return }
                logger.error("Color preset write failed: \(error.localizedDescription, privacy: .public)")
                // A newer preset was enqueued mid-flight: process it instead
                // of surfacing a stale error.
                if pendingPresetTargets[displayID] != nil {
                    continue
                }
                pendingPresetTargets[displayID] = nil
                desiredPresetValues[displayID] = lastVerifiedPresetValues[displayID]
                colorPresetErrors[displayID] = error.localizedDescription
                finishPresetWorker(displayID: displayID, workerID: workerID)
                return
            }
        }
    }

    private func finishPresetWorker(displayID: CGDirectDisplayID, workerID: UUID) {
        guard presetWorkerIDs[displayID] == workerID else { return }
        presetWorkers[displayID] = nil
        presetWorkerIDs[displayID] = nil
        scheduleRefreshWhenIdle()
    }

    private func scheduleRefreshWhenIdle() {
        guard brightnessWorkers.isEmpty,
              controlWorkers.isEmpty,
              audioWorkers.isEmpty,
              presetWorkers.isEmpty else {
            return
        }
        refreshAfterWritesTask?.cancel()
        let taskID = UUID()
        refreshAfterWritesID = taskID
        refreshAfterWritesTask = Task { [weak self] in
            guard let self else { return }
            do {
                if timing.refreshDebounceNanos > 0 {
                    try await Task.sleep(nanoseconds: timing.refreshDebounceNanos)
                } else {
                    await Task.yield()
                }
                try Task.checkCancellation()
                guard refreshAfterWritesID == taskID else { return }
                refreshAfterWritesTask = nil
                refreshAfterWritesID = nil
                refresh()
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    /// Fences every in-flight worker and drops all per-display state.
    /// Used when a display is removed or replugged under the same
    /// CGDirectDisplayID, so nothing from the old physical connection leaks
    /// into the new one (a single already-started bus write may still
    /// complete at the transport level; its results are discarded).
    private func dropDisplayState(displayID: CGDirectDisplayID) {
        brightnessWorkers.removeValue(forKey: displayID)?.cancel()
        brightnessWorkerIDs[displayID] = nil
        latestBrightnessRequests[displayID] = nil
        brightnessRequestSequences[displayID] = nil

        for key in controlWorkers.keys where key.displayID == displayID {
            controlWorkers.removeValue(forKey: key)?.cancel()
            controlWorkerIDs[key] = nil
            pendingControlTargets[key] = nil
            controlRequestSequences[key] = nil
        }

        audioWorkers.removeValue(forKey: displayID)?.cancel()
        audioWorkerIDs[displayID] = nil
        pendingAudioRequests[displayID] = nil
        audioRequestSequences[displayID] = nil

        removePresetState(displayID: displayID)
        presetRequestSequences[displayID] = nil

        for kind in DisplayControlKind.allCases {
            let key = ControlWriteKey(displayID: displayID, kind: kind)
            desiredValues.removeValue(forKey: key)
            lastSuccessfulValues.removeValue(forKey: key)
            userTargetKeys.remove(key)
            seededControlValues.removeValue(forKey: key)
        }
        lastSeedTokens.removeValue(forKey: displayID)
        scheduleRefreshWhenIdle()
    }

    private func seedValues(from snapshot: DisplayControlSnapshot) {
        let displayedIDs = Set(snapshot.displays.map(\.id))

        // Drop per-display state for removed/replugged displays BEFORE
        // rebuilding the seeded-capability view.
        for key in seededControlValues.keys where !displayedIDs.contains(key.displayID) {
            seededControlValues.removeValue(forKey: key)
        }

        // Removal: displays that previously held state but are absent now.
        let trackedIDs = Set(lastSeedTokens.keys)
            .union(desiredValues.keys.map(\.displayID))
            .union(lastSuccessfulValues.keys.map(\.displayID))
            .union(userTargetKeys.map(\.displayID))
            .union(brightnessWorkers.keys)
            .union(audioWorkers.keys)
            .union(presetWorkers.keys)
            .union(controlWorkers.keys.map(\.displayID))
        for displayID in trackedIDs.subtracting(displayedIDs) {
            dropDisplayState(displayID: displayID)
        }

        // Replug under the same ID: fence workers and clear stale targets.
        for display in snapshot.displays {
            let token = display.connectionToken
            if let previous = lastSeedTokens[display.id], previous != token {
                dropDisplayState(displayID: display.id)
            }
            lastSeedTokens[display.id] = token
        }

        let knownPresetIDs = Set(presetWorkers.keys)
            .union(pendingPresetTargets.keys)
            .union(desiredPresetValues.keys)
            .union(lastVerifiedPresetValues.keys)
            .union(colorPresetErrors.keys)
        for displayID in knownPresetIDs.subtracting(displayedIDs) {
            removePresetState(displayID: displayID)
        }

        let activeKeys = Set(
            brightnessWorkers.keys.map { ControlWriteKey(displayID: $0, kind: .brightness) }
        ).union(controlWorkers.keys).union(
            audioWorkers.keys.flatMap {
                [
                    ControlWriteKey(displayID: $0, kind: .volume),
                    ControlWriteKey(displayID: $0, kind: .mute),
                ]
            }
        )

        // Rebuild the seeded-capability view wholesale from this snapshot:
        // capabilities without a value (e.g. write-only after a replug) must
        // not leave the previous connection's raw range behind.
        seededControlValues.removeAll()

        for display in snapshot.displays {
            for capability in display.controls {
                let key = ControlWriteKey(displayID: display.id, kind: capability.kind)
                if let value = capability.value {
                    seededControlValues[key] = value
                }
                guard !activeKeys.contains(key) else { continue }
                guard let value = capability.value else {
                    // Unknown current value (e.g. a failed read after a
                    // preset change reset it): drop the stale presentation
                    // instead of showing an old number as current. A user
                    // target still in flight keeps its value.
                    if !userTargetKeys.contains(key) {
                        desiredValues.removeValue(forKey: key)
                        lastSuccessfulValues.removeValue(forKey: key)
                    }
                    continue
                }
                if userTargetKeys.contains(key) {
                    let step = Self.normalizedStep(for: value)
                    if capability.status == .available,
                       let target = desiredValues[key],
                       abs(target - value.normalized) <= step / 2 + 0.0001 {
                        userTargetKeys.remove(key)
                        desiredValues[key] = value.normalized
                        lastSuccessfulValues[key] = value.normalized
                    }
                    continue
                }
                desiredValues[key] = value.normalized
                if capability.status == .available {
                    lastSuccessfulValues[key] = value.normalized
                }
            }

            guard presetWorkers[display.id] == nil else { continue }
            guard display.colorPreset?.status == .available else {
                desiredPresetValues[display.id] = nil
                lastVerifiedPresetValues[display.id] = nil
                colorPresetErrors[display.id] = nil
                continue
            }
            if let currentRawValue = display.colorPreset?.currentRawValue {
                desiredPresetValues[display.id] = currentRawValue
                lastVerifiedPresetValues[display.id] = currentRawValue
            } else if let lastVerified = lastVerifiedPresetValues[display.id] {
                // A transient probe read failure must not erase the last value
                // verified by a successful write/readback. The menu keeps
                // showing it until a real read succeeds or presets disappear.
                desiredPresetValues[display.id] = lastVerified
            }
        }
    }

    private func removePresetState(displayID: CGDirectDisplayID) {
        presetWorkerIDs[displayID] = nil
        presetWorkers.removeValue(forKey: displayID)?.cancel()
        pendingPresetTargets[displayID] = nil
        desiredPresetValues[displayID] = nil
        lastVerifiedPresetValues[displayID] = nil
        colorPresetErrors[displayID] = nil
    }

    private func snapshotValue(
        displayID: CGDirectDisplayID,
        kind: DisplayControlKind
    ) -> Double? {
        snapshot.displays
            .first(where: { $0.id == displayID })?
            .controls.first(where: { $0.kind == kind })?
            .value?.normalized
    }

    private func trustedSnapshotValue(
        displayID: CGDirectDisplayID,
        kind: DisplayControlKind
    ) -> Double? {
        guard let capability = snapshot.displays
            .first(where: { $0.id == displayID })?
            .controls.first(where: { $0.kind == kind }),
            capability.status == .available else {
            return nil
        }
        return capability.value?.normalized
    }

    private func restoreDesiredValue(for key: ControlWriteKey) {
        userTargetKeys.remove(key)
        desiredValues[key] = lastSuccessfulValues[key]
            ?? snapshotValue(displayID: key.displayID, kind: key.kind)
    }

    private func registerDisplayReconfigurationCallback() {
        let context = displayReconfigurationContext
        context.activate(sessionID: sessionID)

        guard !displayCallbackRegistered else { return }
        // Keep this lifetime token alive until callback removal succeeds.
        let opaqueContext = Unmanaged.passRetained(context).toOpaque()
        let error = CGDisplayRegisterReconfigurationCallback(
            displayControlReconfigurationCallback,
            opaqueContext
        )
        guard error == .success else {
            Unmanaged<DisplayControlReconfigurationContext>.fromOpaque(opaqueContext).release()
            context.deactivate()
            logger.error("Display reconfiguration callback registration failed: \(error.rawValue, privacy: .public)")
            return
        }
        displayCallbackRegistered = true
    }

    private func unregisterDisplayReconfigurationCallback() {
        guard displayCallbackRegistered else { return }
        let context = displayReconfigurationContext
        context.deactivate()
        let opaqueContext = Unmanaged.passUnretained(context).toOpaque()
        let error = CGDisplayRemoveReconfigurationCallback(
            displayControlReconfigurationCallback,
            opaqueContext
        )
        guard error == .success else {
            logger.error("Display reconfiguration callback removal failed: \(error.rawValue, privacy: .public)")
            return
        }
        Unmanaged<DisplayControlReconfigurationContext>.fromOpaque(opaqueContext).release()
        displayCallbackRegistered = false
    }

    private func registerWorkspaceObservers(sessionID: UInt64) {
        guard workspaceObservers.isEmpty else { return }

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.suspendForSleep(sessionID: sessionID)
            }
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.suspendForSleep(sessionID: sessionID)
            }
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.resumeAfterWake(sessionID: sessionID)
            }
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.resumeAfterWake(sessionID: sessionID)
            }
        })
    }

    private func unregisterWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    func handleDisplayReconfiguration() {
        handleDisplayReconfiguration(sessionID: sessionID)
    }

    func handleDisplayReconfiguration(sessionID: UInt64) {
        guard started,
              self.sessionID == sessionID,
              !isSuspended,
              !isWakeSettling else {
            return
        }
        scheduleLifecycleRefresh(
            after: timing.reconfigurationRefreshDelayNanos,
            completesWakeSettling: false
        )
    }

    func suspendForSleep() {
        suspendForSleep(sessionID: sessionID)
    }

    private func suspendForSleep(sessionID: UInt64) {
        guard started, self.sessionID == sessionID else { return }
        isSuspended = true
        isWakeSettling = false
        cancelLifecycleRefresh()
        refreshTask?.cancel()
        refreshTask = nil
        cancelPendingWrites()
    }

    func resumeAfterWake() {
        resumeAfterWake(sessionID: sessionID)
    }

    private func resumeAfterWake(sessionID: UInt64) {
        guard started, self.sessionID == sessionID, isSuspended else { return }
        isSuspended = false
        isWakeSettling = true
        scheduleLifecycleRefresh(
            after: timing.wakeRefreshDelayNanos,
            completesWakeSettling: true
        )
    }

    private func scheduleLifecycleRefresh(
        after delayNanos: UInt64,
        completesWakeSettling: Bool
    ) {
        cancelLifecycleRefresh()
        let taskID = UUID()
        let currentSessionID = sessionID
        let sleeper = lifecycleSleeper
        lifecycleRefreshID = taskID
        lifecycleRefreshTask = Task { [weak self, sleeper] in
            do {
                if delayNanos > 0 {
                    try await sleeper.sleep(nanoseconds: delayNanos)
                } else {
                    await Task.yield()
                }
                try Task.checkCancellation()
                guard let self,
                      self.started,
                      self.sessionID == currentSessionID,
                      self.lifecycleRefreshID == taskID,
                      !self.isSuspended else {
                    return
                }
                if completesWakeSettling {
                    guard self.isWakeSettling else { return }
                    self.isWakeSettling = false
                }
                self.lifecycleRefreshTask = nil
                self.lifecycleRefreshID = nil
                self.refresh(retryingCapabilityReads: true)
            } catch is CancellationError {
                return
            } catch {
                self?.logger.error("Lifecycle refresh scheduling failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func cancelLifecycleRefresh() {
        lifecycleRefreshTask?.cancel()
        lifecycleRefreshTask = nil
        lifecycleRefreshID = nil
    }

    private func cancelPendingWrites() {
        brightnessWorkers.values.forEach { $0.cancel() }
        controlWorkers.values.forEach { $0.cancel() }
        audioWorkers.values.forEach { $0.cancel() }
        presetWorkers.values.forEach { $0.cancel() }
        refreshAfterWritesTask?.cancel()

        brightnessWorkers.removeAll()
        brightnessWorkerIDs.removeAll()
        latestBrightnessRequests.removeAll()
        brightnessRequestSequences.removeAll()
        controlWorkers.removeAll()
        controlWorkerIDs.removeAll()
        pendingControlTargets.removeAll()
        controlRequestSequences.removeAll()
        audioWorkers.removeAll()
        audioWorkerIDs.removeAll()
        pendingAudioRequests.removeAll()
        audioRequestSequences.removeAll()
        presetWorkers.removeAll()
        presetWorkerIDs.removeAll()
        pendingPresetTargets.removeAll()
        presetRequestSequences.removeAll()
        desiredPresetValues.removeAll()
        lastVerifiedPresetValues.removeAll()
        colorPresetErrors.removeAll()
        refreshAfterWritesTask = nil
        refreshAfterWritesID = nil
        desiredValues.removeAll()
        lastSuccessfulValues.removeAll()
        userTargetKeys.removeAll()
        seededControlValues.removeAll()
        lastSeedTokens.removeAll()
    }

    static let unknownValueStepBaseline = 0.5

    private static func normalizedStep(for value: DisplayControlValue?) -> Double {
        guard let value, value.rawMaximum > value.rawMinimum else { return 0.01 }
        return min(max(1 / Double(value.rawMaximum - value.rawMinimum), 0.0001), 1)
    }

    private static func clamp(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}
