import Foundation
import XCTest
@testable import ToolBoxCore

private struct StubReleaseClient: AppReleaseFetching {
    let releases: [AppRelease]
    func fetchReleases() async throws -> [AppRelease] { releases }
}

/// Download that stays in flight until the test releases it, then behaves
/// like URLSession: a cancelled task surfaces as `URLError.cancelled`.
private actor BlockingStager: AppUpdateStaging {
    private var downloadStarted: [CheckedContinuation<Void, Never>] = []
    private var release: CheckedContinuation<Void, Never>?
    private(set) var downloadCount = 0
    private var isDownloading = false

    func restorePendingUpdate() async throws -> PendingAppUpdate? { nil }

    func downloadAndStage(_ appRelease: AppRelease) async throws -> PendingAppUpdate {
        downloadCount += 1
        isDownloading = true
        downloadStarted.forEach { $0.resume() }
        downloadStarted.removeAll()
        await withTaskCancellationHandler {
            await withCheckedContinuation { release = $0 }
        } onCancel: {
            Task { await self.finish() }
        }
        isDownloading = false
        if Task.isCancelled { throw URLError(.cancelled) }
        return PendingAppUpdate(version: appRelease.version ?? "", stagedAppPath: "/tmp/ToolBox.app")
    }

    func launchInstaller(for pending: PendingAppUpdate) async throws {}

    func waitUntilDownloading() async {
        if isDownloading { return }
        await withCheckedContinuation { downloadStarted.append($0) }
    }

    func finish() {
        release?.resume()
        release = nil
    }
}

@MainActor
final class AppUpdateCoordinatorTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        suiteName = "AppUpdateCoordinatorTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testAutomaticCheckDuringDownloadDoesNotCancelIt() async throws {
        let stager = BlockingStager()
        let coordinator = makeCoordinator(stager: stager)

        coordinator.checkForUpdates(userInitiated: false)
        await stager.waitUntilDownloading()
        XCTAssertEqual(coordinator.state, .downloading(version: "1.2.0"))

        // A 6 h tick or channel change arrives mid-download.
        coordinator.checkForUpdates(userInitiated: false)
        coordinator.channel = .beta
        await yield()
        XCTAssertEqual(coordinator.state, .downloading(version: "1.2.0"))

        await stager.finish()
        try await waitForState(coordinator, .ready(version: "1.2.0"))
        let downloadCount = await stager.downloadCount
        XCTAssertEqual(downloadCount, 1)
    }

    func testReadyUpdateIsNotDiscardedByLaterChecks() async throws {
        let stager = BlockingStager()
        let coordinator = makeCoordinator(stager: stager)
        coordinator.checkForUpdates(userInitiated: false)
        await stager.waitUntilDownloading()
        await stager.finish()
        try await waitForState(coordinator, .ready(version: "1.2.0"))

        coordinator.checkForUpdates(userInitiated: false)
        await yield()

        XCTAssertEqual(coordinator.state, .ready(version: "1.2.0"))
        let downloadCount = await stager.downloadCount
        XCTAssertEqual(downloadCount, 1)
    }

    private func makeCoordinator(stager: BlockingStager) -> AppUpdateCoordinator {
        defaults.set(false, forKey: "updates.automaticallyChecks")
        defaults.set(true, forKey: "updates.automaticallyDownloads")
        return AppUpdateCoordinator(
            defaults: defaults,
            releaseClient: StubReleaseClient(releases: [Self.release]),
            installer: stager,
            currentVersion: "1.1.0"
        )
    }

    private static let release = AppRelease(
        tagName: "v1.2.0",
        title: "1.2.0",
        isDraft: false,
        isPrerelease: false,
        publishedAt: Date(),
        assets: [AppUpdateAsset(
            name: "ToolBox-1.2.0.app.zip",
            byteCount: 100,
            downloadURL: URL(string: "https://github.com/example/ToolBox-1.2.0.app.zip")!
        )]
    )

    private func yield() async {
        for _ in 0..<50 { await Task.yield() }
    }

    private func waitForState(
        _ coordinator: AppUpdateCoordinator,
        _ expected: AppUpdateState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<2_000 {
            if coordinator.state == expected { return }
            await Task.yield()
        }
        XCTFail("state \(coordinator.state) never became \(expected)", file: file, line: line)
    }
}
