import AppKit
import SwiftUI
import Combine
import OSLog
import ToolBoxControlProtocol

@MainActor
final class TerminationShutdownCoordinator {
    private let timeout: Duration
    private var didReply = false
    private var shutdownTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?

    init(timeout: Duration) {
        self.timeout = timeout
    }

    func start(
        shutdown: @escaping @MainActor () async -> Void,
        reply: @escaping @MainActor () -> Void
    ) {
        guard shutdownTask == nil, timeoutTask == nil, !didReply else { return }
        shutdownTask = Task { [weak self] in
            await shutdown()
            self?.finish(reply: reply)
        }
        timeoutTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: self.timeout)
            } catch {
                return
            }
            self.finish(reply: reply)
        }
    }

    private func finish(reply: @MainActor () -> Void) {
        guard !didReply else { return }
        didReply = true
        shutdownTask?.cancel()
        timeoutTask?.cancel()
        shutdownTask = nil
        timeoutTask = nil
        reply()
    }
}

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private lazy var menuBarPanelController = MenuBarPanelController(
        rootView: AnyView(PopoverContent(
            state: state,
            customization: menuBarCustomization,
            hardware: hardware,
            displayControl: displayControlMenu,
            audioRouting: audioRouting,
            focusMode: focusMode,
            wifiSignal: wifiSignal,
            networkLocation: networkLocation
        )
        .environment(\.locale, AppLanguage.current.locale)),
        panelSize: currentPanelSize
    )
    private var settingsWindowController: NSWindowController?

    // Hardware, cable and Wi-Fi samplers run only while the menu panel or a
    // settings page that shows them is on screen (see SamplingDemand).
    private var samplingEnabled = false
    private var menuPanelVisible = false
    private var settingsWindowVisible = false
    private lazy var powerSamplingGate = SamplingDemandGate { [weak self] on in
        self?.hardware.setPowerSampling(on)
    }
    private lazy var cableSamplingGate = SamplingDemandGate { [weak self] on in
        self?.hardware.setCableSampling(on)
    }
    private lazy var wifiSamplingGate = SamplingDemandGate { [weak self] on in
        if on { self?.wifiSignal.start() } else { self?.wifiSignal.stop() }
    }
    private var imageToolsWindowController: NSWindowController?
    private let state = FeatureState()
    private let menuBarCustomization = MenuBarCustomizationModel()
    private let hardware = HardwareMenuModel()
    private let displayControl = DisplayControlService.shared
    private let displayControlMenu = DisplayControlMenuModel()
    private let audioRouting = AudioRoutingService()
    private let wifiSignal = WiFiSignalModel()
    private let networkLocation = NetworkLocationModel()
    private let shortcutRegistry = ShortcutRegistry()
    private let appUpdater = AppUpdateCoordinator()
    private let launchAtLogin = LaunchAtLoginController()
    private lazy var shortcutSettings = ShortcutSettingsModel(registry: shortcutRegistry)
    private let screenshotWindowProvider = WindowRegionProvider()
    private lazy var screenshotAXProvider = AXRegionProvider()
    private let screenshotPreview = ScreenshotPreviewController()
    private lazy var screenshotCoordinator: ScreenshotCoordinator = ScreenshotCoordinator(
        permission: ScreenCapturePermission(),
        captureProvider: ScreenCaptureProvider(),
        overlay: ScreenshotSelectionOverlayManager(),
        candidateResolver: { [weak self] point, generation in
            guard let self else { return [] }
            let defaults = UserDefaults.standard
            let key = "screenshot.smartElementCandidates"
            let smartCandidates = defaults.object(forKey: key) as? Bool ?? true
            let window = try? await self.screenshotWindowProvider.region(
                at: point,
                generation: generation
            )
            if smartCandidates, let window,
               let candidates = try? await self.screenshotAXProvider.regions(
                   at: point,
                   generation: generation,
                   targetWindow: window
               ) {
                return candidates
            }
            return window.map { [$0] } ?? []
        },
        windowCandidateResolver: { [weak self] point, generation in
            try? await self?.screenshotWindowProvider.region(at: point, generation: generation)
        },
        onSelectionSessionEnded: { [weak self] in
            // Leave target applications exactly as we found them: undo any
            // accessibility opt-in attributes we enabled during this session.
            self?.screenshotAXProvider.restoreActivatedApplications()
        },
        onFailure: { [weak self] error in
            guard let failure = ScreenshotFailureMessage.make(for: error) else { return }
            // Present after the coordinator finishes unwinding: the alert
            // runs a modal loop.
            DispatchQueue.main.async {
                AppAlert.show(
                    title: failure.title,
                    message: failure.message,
                    primaryButton: failure.offersPermissionSettings
                        ? (L10n.string("打开系统设置"), { self?.screenshotCoordinator.openPermissionSettings() })
                        : nil,
                    secondaryButtonTitle: L10n.string("好")
                )
            }
        },
        bringEditorForward: { [weak self] in self?.screenshotPreview.bringForward() },
        editorHandoff: { [weak self] image in self?.screenshotPreview.show(image: image) },
        documentHandoff: { [weak self] document, cleanup in
            self?.screenshotPreview.show(document: document, cleanup: cleanup)
        }
    )
    private let logger = Logger(subsystem: "ToolBox", category: "AppDelegate")
    private lazy var displayControlKeys = DisplayControlMediaKeyController(
        service: displayControl,
        menuModel: displayControlMenu,
        shortcutRegistry: shortcutRegistry
    )
    private lazy var brightnessSchedule = BrightnessScheduleCoordinator(
        service: displayControl
    )
    private let focusSystemObserver = SystemFocusModeObserver()
    private let focusOverlayManager = FocusOverlayManager()
    private lazy var focusMode = FocusModeCoordinator(
        systemObserver: focusSystemObserver,
        overlayManager: focusOverlayManager,
        screensProvider: FocusScreenProvider.currentScreens
    )
    private var cancellables = Set<AnyCancellable>()
    /// False in a unit-test host, which must not start system-wide services.
    private var didStartServices = false
    private var isTerminating = false
    private var terminationShutdownCoordinator: TerminationShutdownCoordinator?
    private var controlTransport: ToolBoxControlTransport?
    private lazy var commandRouter = ToolBoxCommandRouter(
        displayControl: displayControl,
        audioRouting: audioRouting,
        focusMode: focusMode,
        awake: awake,
        state: state,
        launchAtLogin: launchAtLogin
    )

    private var currentPanelSize: NSSize {
        let runtimeContext = MenuBarElementRuntimeContext(
            cableItemCount: hardware.cableItems.count,
            audioRowCount: audioRouting.menuRows.count,
            isAudioLiteMode: audioRouting.isLiteMode,
            hasExternalDisplay: displayControlMenu.hasExternalDisplay,
            showsColorPreset: displayControlMenu.presetAvailable
        )
        let visibleElements = MenuBarElementProjection.visibleElements(
            from: menuBarCustomization.entries,
            context: runtimeContext
        )
        return MenuPanelLayout.panelSize(elements: visibleElements, context: runtimeContext)
    }

    // Feature coordinators.
    let screenWipe = ScreenWipeCoordinator()
    let awake = AwakeCoordinator()
    let clipboardCoordinator = ClipboardCoordinator()
    private let duoEffect = DuoEffectModel()
    /// Set when the lazy coordinator is first created, so turning Duo off
    /// (including the launch-time apply) does not instantiate it just to stop it.
    private var duoEffectCoordinatorLoaded = false
    private lazy var duoEffectCoordinator: DuoEffectCoordinator = {
        duoEffectCoordinatorLoaded = true
        let coordinator = DuoEffectCoordinator(model: duoEffect)
        coordinator.onFailure = { [weak self] in
            // Start failed (no sensor / no permission): turn the toggle back off.
            self?.state.duoOn = false
        }
        return coordinator
    }()

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Belt-and-suspenders with Info.plist LSUIElement.
        NSApp.setActivationPolicy(.accessory)
        // Tests use their own fakes; see TestHostEnvironment.
        guard !TestHostEnvironment.isHostingTests() else {
            logger.notice("Hosting unit tests; skipping launch services")
            return
        }
        didStartServices = true
        screenshotPreview.onClose = { [weak self] in
            self?.screenshotCoordinator.previewClosed()
        }
        try? ScrollCaptureCleanup.removeStaleSessions()

        // Menu-bar status item.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "hammer", accessibilityDescription: "ToolBox")
            button.image?.isTemplate = true
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        // Wire toggles -> coordinators.
        state.$wipeOn
            .dropFirst().removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] on in self?.applyWipe(on) }
            .store(in: &cancellables)
        state.$awakeOn
            .dropFirst().removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] on in self?.applyAwake(on) }
            .store(in: &cancellables)
        state.$clipboardOn
            .dropFirst().removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] on in self?.applyClipboard(on) }
            .store(in: &cancellables)
        applyClipboard(state.clipboardOn)
        state.$duoOn
            .dropFirst().removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] on in self?.applyDuo(on) }
            .store(in: &cancellables)
        duoEffect.onPreview = { [weak self] in self?.duoEffectCoordinator.preview() }
        applyDuo(state.duoOn)

        shortcutRegistry.onRoutedAction = { [weak self] action in
            self?.handleShortcutAction(action) ?? false
        }
        do {
            try shortcutRegistry.start(rules: shortcutSettings.rules)
        } catch {
            logger.error(
                "Failed to start shortcut registry: \(String(describing: error), privacy: .public)"
            )
        }

        // A rebuilt or updated app must re-register the power helper before
        // launchd will start it again.
        Task { await AuthorizedPowerSettings.shared.refreshStaleRegistration() }
        samplingEnabled = true
        observeSamplingDemand()
        displayControl.start()
        brightnessSchedule.start()
        displayControlMenu.start()
        displayControlKeys.start()
        audioRouting.start()
        networkLocation.start()
        focusMode.start()
        observePanelSizeChanges()
        refreshPanelSize()
        appUpdater.start()
        do {
            let transport = ToolBoxControlTransport { [weak self] request in
                guard let self else {
                    throw ToolBoxCommandRouterError.applicationUnavailable
                }
                return try await self.commandRouter.handle(request)
            }
            try transport.start()
            controlTransport = transport
        } catch {
            logger.error("Failed to start CLI control transport: \(String(describing: error), privacy: .public)")
        }
    }

    private func observeSamplingDemand() {
        menuBarPanelController.onVisibilityChange = { [weak self] visible in
            self?.menuPanelVisible = visible
            self?.updateSamplingDemand()
        }
        menuBarCustomization.$entries
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateSamplingDemand() }
            .store(in: &cancellables)
        // The selected settings tab lives in UserDefaults (@AppStorage).
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateSamplingDemand() }
            .store(in: &cancellables)
        updateSamplingDemand()
    }

    private func updateSamplingDemand() {
        guard samplingEnabled else { return }
        let selectedTab = UserDefaults.standard
            .string(forKey: SettingsTab.selectedTabDefaultsKey)
            .flatMap(SettingsTab.init(rawValue:)) ?? .home
        let demand = SamplingDemand.resolve(
            panelShown: menuPanelVisible,
            visibleElements: Set(menuBarCustomization.entries.filter(\.isVisible).map(\.id)),
            settingsVisible: settingsWindowVisible,
            settingsTab: selectedTab
        )
        powerSamplingGate.update(needed: demand.power)
        cableSamplingGate.update(needed: demand.cables)
        wifiSamplingGate.update(needed: demand.wifi)
    }

    private func observePanelSizeChanges() {
        Publishers.CombineLatest(
            Publishers.CombineLatest(
                Publishers.CombineLatest4(
                    hardware.$cableItems.map(\.count).removeDuplicates(),
                    displayControlMenu.$displayItems.map { !$0.isEmpty }.removeDuplicates(),
                    audioRouting.$menuRows.map(\.count).removeDuplicates(),
                    displayControlMenu.$presetAvailable.removeDuplicates()
                ),
                audioRouting.$isLiteMode.removeDuplicates()
            ),
            menuBarCustomization.$entries.removeDuplicates()
        )
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.refreshPanelSize()
            }
            .store(in: &cancellables)
    }

    private func refreshPanelSize() {
        // Force lazy controller creation so the first open already uses the current layout.
        _ = menuBarPanelController
        menuBarPanelController.updatePanelSize(currentPanelSize)
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard didStartServices else { return .terminateNow }
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        stopNonAudioServices()
        let coordinator = TerminationShutdownCoordinator(timeout: .seconds(2))
        terminationShutdownCoordinator = coordinator
        coordinator.start(
            shutdown: { [weak self] in
                _ = await self?.audioRouting.shutdown()
            },
            reply: {
                sender.reply(toApplicationShouldTerminate: true)
            }
        )
        return .terminateLater
    }

    public func applicationWillTerminate(_ notification: Notification) {
        DevRuntimeLogCapture.shared.stop()
        guard didStartServices, !isTerminating else { return }
        stopNonAudioServices()
        audioRouting.stop()
    }

    private func stopNonAudioServices() {
        controlTransport?.stop()
        controlTransport = nil
        screenWipe.stop()
        if duoEffectCoordinatorLoaded {
            duoEffectCoordinator.stop(reason: L10n.string("已停止"))
        }
        screenshotCoordinator.cancel()
        screenshotPreview.close()
        displayControlKeys.stop()
        if let status = shortcutRegistry.stop() {
            logger.error("Shortcut registry cleanup incomplete: \(status, privacy: .public)")
        }
        awake.stop()
        focusMode.stop()
        samplingEnabled = false
        powerSamplingGate.stopNow()
        cableSamplingGate.stopNow()
        wifiSamplingGate.stopNow()
        hardware.stop()
        wifiSignal.stop()
        networkLocation.stop()
        displayControlMenu.stop()
        brightnessSchedule.stop()
        displayControl.stop()
    }

    // MARK: - Status item / popover

    @objc private func handleStatusItemClick(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        guard let event = NSApp.currentEvent else {
            togglePopover(button)
            return
        }

        let isRightClick = event.type == .rightMouseUp
            || (event.type == .leftMouseUp && event.modifierFlags.contains(.control))
        if isRightClick {
            showStatusMenu(with: event, button: button)
        } else {
            togglePopover(button)
        }
    }

    private func togglePopover(_ sender: Any?) {
        if menuBarPanelController.isShown {
            menuBarPanelController.close()
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        menuBarPanelController.show(relativeTo: button)
    }

    private func showStatusMenu(with event: NSEvent, button: NSStatusBarButton) {
        if menuBarPanelController.isShown {
            menuBarPanelController.close()
        }
        NSMenu.popUpContextMenu(makeStatusMenu(), with: event, for: button)
    }

    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()

        menu.addItem(NSMenuItem(
            title: L10n.openPanel,
            action: #selector(openMainPanel(_:)),
            keyEquivalent: ""
        ))
        menu.addItem(.separator())

        let wipeItem = NSMenuItem(
            title: L10n.wipeScreen,
            action: #selector(toggleWipeFromMenu(_:)),
            keyEquivalent: ""
        )
        wipeItem.state = state.wipeOn ? .on : .off
        menu.addItem(wipeItem)

        let awakeItem = NSMenuItem(
            title: L10n.backgroundWork,
            action: #selector(toggleAwakeFromMenu(_:)),
            keyEquivalent: ""
        )
        awakeItem.state = state.awakeOn ? .on : .off
        menu.addItem(awakeItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(
            title: L10n.imageTools,
            action: #selector(openImageToolsWindow(_:)),
            keyEquivalent: ""
        ))
        menu.addItem(NSMenuItem(
            title: L10n.settings,
            action: #selector(openSettingsWindow(_:)),
            keyEquivalent: ","
        ))
        menu.addItem(NSMenuItem(
            title: L10n.quit,
            action: #selector(quitApplication(_:)),
            keyEquivalent: "q"
        ))

        for item in menu.items {
            item.target = self
        }
        return menu
    }

    @objc private func openMainPanel(_ sender: Any?) {
        showPopover()
    }

    @objc private func toggleWipeFromMenu(_ sender: Any?) {
        state.wipeOn.toggle()
    }

    @objc private func toggleAwakeFromMenu(_ sender: Any?) {
        state.awakeOn.toggle()
    }

    @objc private func openSettingsWindow(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        let controller = settingsWindowController ?? makeSettingsWindowController()
        settingsWindowController = controller
        controller.showWindow(sender)
        controller.window?.makeKeyAndOrderFront(sender)
        settingsWindowVisible = true
        updateSamplingDemand()
    }

    @objc private func openImageToolsWindow(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        let controller = imageToolsWindowController ?? makeImageToolsWindowController()
        imageToolsWindowController = controller
        controller.showWindow(sender)
        controller.window?.makeKeyAndOrderFront(sender)
    }

    @objc private func quitApplication(_ sender: Any?) {
        NSApp.terminate(sender)
    }

    private func makeSettingsWindowController() -> NSWindowController {
        let windowSize = NSSize(width: 840, height: 560)
        let hostingController = GlassHostingViewController(
            rootView: AnyView(SettingsView(
                customization: menuBarCustomization,
                hardware: hardware,
                displayControl: displayControlMenu,
                duoEffect: duoEffect,
                shortcutRegistry: shortcutRegistry,
                brightnessSchedule: brightnessSchedule,
                audioRouting: audioRouting,
                focusMode: focusMode,
                wifiSignal: wifiSignal,
                networkLocation: networkLocation,
                shortcutSettings: shortcutSettings,
                clipboardCoordinator: clipboardCoordinator,
                updater: appUpdater,
                launchAtLogin: launchAtLogin
            )
            .environmentObject(state)
            .environment(\.locale, AppLanguage.current.locale)),
            contentSize: windowSize,
            contentInsets: NSEdgeInsets(top: 52, left: 20, bottom: 20, right: 20)
        )
        let window = NSWindow(contentViewController: hostingController)
        window.title = L10n.settings
        window.setContentSize(windowSize)
        window.minSize = NSSize(width: 760, height: 500)
        window.styleMask.insert(.titled)
        window.styleMask.insert(.closable)
        window.styleMask.insert(.miniaturizable)
        window.styleMask.insert(.resizable)
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.toolbarStyle = .unifiedCompact
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.center()

        // The window is kept (isReleasedWhenClosed = false), so SwiftUI
        // onDisappear does not fire on close; track visibility here instead.
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.settingsWindowVisible = false
                self?.updateSamplingDemand()
            }
        }

        let controller = NSWindowController(window: window)
        controller.shouldCascadeWindows = true
        return controller
    }

    private func makeImageToolsWindowController() -> NSWindowController {
        let windowSize = NSSize(width: 480, height: 640)
        let model = ImageToolsPanelModel()
        model.level = UserDefaults.standard.object(forKey: "imageTools.defaultLevel") as? Int
            ?? ImageQualityTable.defaultLevel
        model.renameInsteadOfOverwrite =
            UserDefaults.standard.string(forKey: "imageTools.defaultNaming") == "suffix"
        let hostingController = GlassHostingViewController(
            rootView: AnyView(ImageToolsPanelView(model: model)
                .padding(12)),
            contentSize: windowSize,
            contentInsets: NSEdgeInsets(top: 44, left: 12, bottom: 12, right: 12)
        )
        let window = NSWindow(contentViewController: hostingController)
        model.window = window
        window.title = L10n.imageTools
        window.setContentSize(windowSize)
        window.minSize = NSSize(width: 420, height: 520)
        window.styleMask.insert(.titled)
        window.styleMask.insert(.closable)
        window.styleMask.insert(.miniaturizable)
        window.styleMask.insert(.resizable)
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.toolbarStyle = .unifiedCompact
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.center()

        let controller = NSWindowController(window: window)
        controller.shouldCascadeWindows = true
        return controller
    }

    // MARK: - Feature wiring

    private func applyWipe(_ on: Bool) {
        if on {
            let started = screenWipe.start(
                exitShortcutAvailable: shortcutRegistry.isRegistered(.screenWipeExit)
            ) { [weak self] in
                // Auto-dismissed (timeout or shortcut) -> reflect in UI.
                DispatchQueue.main.async { self?.state.wipeOn = false }
            }
            if !started {
                DispatchQueue.main.async { [weak self] in self?.state.wipeOn = false }
            }
        } else {
            screenWipe.stop()
        }
    }

    private func applyAwake(_ on: Bool) {
        if on {
            do {
                _ = try awake.start()
            } catch {
                state.awakeOn = false
                logger.error("Failed to enable awake mode: \(String(describing: error), privacy: .public)")
            }
        } else {
            awake.stop()
        }
    }

    private func applyClipboard(_ on: Bool) {
        // Don't hold ⌃⌥V system-wide for a feature that is off.
        shortcutRegistry.setSuppressed(!on, for: .clipboardHistory)
        if on {
            clipboardCoordinator.start()
        } else {
            clipboardCoordinator.stop()
        }
    }

    private func applyDuo(_ on: Bool) {
        if on {
            duoEffectCoordinator.start()
        } else if duoEffectCoordinatorLoaded {
            duoEffectCoordinator.stop(reason: L10n.string("已停止"))
        }
    }

    private func handleShortcutAction(_ action: ShortcutAction) -> Bool {
        switch action {
        case .hotKey(.captureRegion):
            Task { [weak self] in await self?.screenshotCoordinator.startRegionCapture() }
            return true
        case .hotKey(.screenWipeExit):
            state.wipeOn = false
            screenWipe.stop()
            return true
        case .hotKey(.clipboardHistory):
            clipboardCoordinator.showPanel()
            return true
        case .hotKey(.duoEffectToggle):
            // Escape hatch while the fullscreen overlay is covering the desktop.
            state.duoOn.toggle()
            return true
        case .mediaKey(let event):
            return displayControlKeys.handle(event: event)
        }
    }
}
