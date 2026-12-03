import Combine
import Foundation

@MainActor
final class WiFiSignalModel: ObservableObject {
    @Published private(set) var snapshot: WiFiSnapshot
    @Published private(set) var history: [WiFiHistoryPoint] = []

    private let provider: WiFiSnapshotProviding
    private let sampleInterval: TimeInterval
    private let historyWindow: TimeInterval
    private var started = false
    private var sessionID: UInt64 = 0

    init(
        provider: WiFiSnapshotProviding = CoreWLANWiFiProvider(),
        sampleInterval: TimeInterval = 2,
        historyWindow: TimeInterval = 5 * 60
    ) {
        self.provider = provider
        self.sampleInterval = sampleInterval
        self.historyWindow = historyWindow
        snapshot = .noInterface()
    }

    func start() {
        guard !started else { return }
        started = true
        sessionID &+= 1
        let currentSessionID = sessionID

        provider.onUpdate = { [weak self] snapshot in
            guard let self,
                  self.started,
                  self.sessionID == currentSessionID else {
                return
            }
            self.ingest(snapshot)
        }
        provider.start(interval: sampleInterval)
    }

    func stop() {
        guard started else { return }
        started = false
        sessionID &+= 1
        provider.stop()
        provider.onUpdate = nil
    }

    /// Assigns `history` at most once per sample (and not at all when a
    /// disconnected sample trims nothing), instead of publishing for both the
    /// trim and the append.
    private func ingest(_ nextSnapshot: WiFiSnapshot) {
        snapshot = nextSnapshot
        let cutoff = nextSnapshot.timestamp.addingTimeInterval(-historyWindow)
        var nextHistory = history
        nextHistory.removeAll { $0.timestamp < cutoff }
        if nextSnapshot.state == .connected,
           let rssi = nextSnapshot.rssi,
           let noise = nextSnapshot.noise {
            nextHistory.append(WiFiHistoryPoint(
                timestamp: nextSnapshot.timestamp,
                rssi: rssi,
                noise: noise
            ))
        }
        if nextHistory != history {
            history = nextHistory
        }
    }
}
