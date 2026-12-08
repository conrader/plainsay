import AppKit
import SwiftUI
import PlainsayCore

/// Single owner of the app's long-lived objects, so the scenes and the app
/// delegate are looking at the same coordinator.
@MainActor
final class AppModel {
    static let shared = AppModel()

    let settings = PlainsaySettings.shared
    let coordinator: DictationCoordinator
    let permissionStatus = PermissionStatus()
    /// Owned here, not by the enrollment view, so that a voice-filter model
    /// download survives the window that started it and stays visible in the
    /// menu bar.
    let voiceEnrollment = VoiceEnrollment()
    /// Owns Sparkle. Created once here so the scheduled check starts at launch
    /// rather than only when a menu happens to be drawn.
    let updates = UpdateController()
    let hud: HUDController
    let settingsWindow: SettingsWindowController
    lazy var voiceEditWindow = VoiceEditWindowController(
        settings: settings,
        editGate: coordinator.privateDictation.hostedEdits,
        refusesEditing: { [weak self] in self?.coordinator.refuseEditingIfPrivate() ?? false }
    )
    lazy var correctionWindow = DictationCorrectionWindow(coordinator: coordinator, settings: settings)
    lazy var setupAssistantWindow: SetupAssistantWindowController = {
        SetupAssistantWindowController(
            settings: settings,
            coordinator: coordinator,
            permissionStatus: permissionStatus,
            voiceEnrollment: voiceEnrollment,
            onSpeechConfirmed: { [weak self] selectionChanged in
                self?.prepareSelectedSpeechModelFromSetup(selectionChanged: selectionChanged)
            }
        )
    }()

    private let usageStatistics: UsageStatistics
    private let startupState = AppStartupState()

    private init() {
        let settings = PlainsaySettings.shared
        let usageStatistics = UsageStatistics()
        let coordinator = DictationCoordinator(settings: settings, usageStatistics: usageStatistics)
        self.usageStatistics = usageStatistics
        self.coordinator = coordinator
        self.hud = HUDController(coordinator: coordinator)
        self.settingsWindow = SettingsWindowController(
            settings: settings,
            coordinator: coordinator,
            permissionStatus: permissionStatus,
            updates: updates,
            voiceEnrollment: voiceEnrollment
        )
        settings.onUsageStatisticsChanged = { [usageStatistics] revision in
            usageStatistics.updateConsent(revision)
        }
        coordinator.onVoiceEdit = { [weak self] in
            guard let self, !self.coordinator.phase.isBusy, !self.coordinator.refuseEditingIfPrivate() else { return }
            self.voiceEditWindow.show()
        }
        coordinator.onCorrectLastDictation = { [weak self] in
            guard let self, !self.coordinator.refuseEditingIfPrivate() else { return }
            self.correctionWindow.show(record: true)
        }
        permissionStatus.onGrantsChanged = { [weak self] in
            guard let self, self.startupState.hasStarted else { return }
            self.coordinator.ensureHotkeysStarted(
                accessibilityGranted: self.permissionStatus.isGranted(.accessibility),
                inputMonitoringGranted: self.permissionStatus.isGranted(.inputMonitoring)
            )
        }
    }

    /// Starts the long-lived services once. Setup and normal launch can race
    /// here without installing two hotkey monitors or loading two models.
    func start(requestMicrophonePermission: Bool = true) async {
        await beginStartupIfNeeded(requestMicrophonePermission: requestMicrophonePermission).value
    }

    @discardableResult
    private func beginStartupIfNeeded(requestMicrophonePermission: Bool = true) -> Task<Void, Never> {
        startupState.beginStartupIfNeeded(
            prepare: { [usageStatistics, settings, hud] in
                usageStatistics.updateConsent(settings.usageStatisticsConsentRevision)
                hud.start()
            },
            run: { [coordinator] in
                await coordinator.start(requestMicrophonePermission: requestMicrophonePermission)
            }
        )
    }

    /// The model choice is deliberately confirmed before startup: first-run
    /// setup must never download the default model while the user is still
    /// deciding. Re-running setup reloads an already-running coordinator.
    private func prepareSelectedSpeechModelFromSetup(selectionChanged: Bool) {
        startupState.confirmSpeechSelection(
            selectionChanged: selectionChanged,
            modelState: coordinator.modelState,
            prepare: { [usageStatistics, settings, hud] in
                usageStatistics.updateConsent(settings.usageStatisticsConsentRevision)
                hud.start()
            },
            startBody: { [coordinator] in
                await coordinator.start(requestMicrophonePermission: false)
            },
            reloadModel: { [coordinator] in
                await coordinator.reloadModel()
            }
        )
    }
}

/// Coordinates one-time app startup with setup-assistant confirmation so
/// `hasStarted` becomes true synchronously on the calling turn and rapid
/// back/continue transitions never race a `nil` task window.
@MainActor
final class AppStartupState {
    private(set) var startTask: Task<Void, Never>?
    var hasStarted: Bool { startTask != nil }

    @discardableResult
    func beginStartupIfNeeded(
        prepare: () -> Void = {},
        run: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        if let startTask {
            return startTask
        }
        prepare()
        let task = Task { @MainActor in
            await run()
        }
        startTask = task
        return task
    }

    @discardableResult
    func confirmSpeechSelection(
        selectionChanged: Bool,
        modelState: SpeechModelLoadState,
        prepare: () -> Void = {},
        startBody: @escaping @MainActor () async -> Void,
        reloadModel: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never>? {
        if startTask == nil {
            return beginStartupIfNeeded(prepare: prepare, run: startBody)
        } else if selectionChanged || modelState == .idle {
            return Task { @MainActor in await reloadModel() }
        } else if case .failed = modelState {
            return Task { @MainActor in await reloadModel() }
        }
        return nil
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var sleepObserver: (any NSObjectProtocol)?
    private var launchTask: Task<Void, Never>?
    private var isPreviewMode = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu bar only: no Dock icon, no app switcher entry.
        NSApp.setActivationPolicy(.accessory)

        if renderVoiceEditPreviewIfRequested() {
            isPreviewMode = true
            return
        }
        if renderCorrectionPreviewIfRequested() {
            isPreviewMode = true
            return
        }

        // Design review mode: render the HUD's states and start nothing else.
        if ProcessInfo.processInfo.environment["WSPR_HUD_PREVIEW"] == "1" {
            isPreviewMode = true
            MainActor.assumeIsolated { showHUDPreviewWindow() }
            return
        }

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                AppModel.shared.coordinator.handleSystemWillSleep()
            }
        }

        launchTask = Task { @MainActor in
            let model = AppModel.shared
            model.permissionStatus.refresh()
            model.settings.migrateLegacyOnboardingIfNeeded(
                allPermissionsGranted: model.permissionStatus.allGranted
            )

            if model.settings.needsOnboarding {
                // Let the menu-bar scene finish mounting before bringing its
                // companion first-run window forward.
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                openSetupAssistant()
                // If macOS quit Plainsay mid-setup (for Accessibility or Input
                // Monitoring) after the user already confirmed their speech
                // choice, resume starting the engine immediately — they will
                // not cross Configure again.
                if model.settings.shouldStartEngineDuringOnboarding {
                    await model.start(requestMicrophonePermission: false)
                }
                return
            }

            // Without all three grants the app is inert, so say so immediately
            // rather than letting the first hotkey press fail silently.
            if !model.permissionStatus.allGranted {
                // The Settings scene does not exist yet at
                // `didFinishLaunching`; give SwiftUI a beat to install it.
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            }
            guard !Task.isCancelled else { return }
            // Permission buttons own every system prompt. Launch can prepare
            // the selected model, but must not surprise the user with one.
            await model.start(requestMicrophonePermission: false)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard !isPreviewMode else { return }
        MainActor.assumeIsolated {
            AppModel.shared.permissionStatus.refresh()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        launchTask?.cancel()
        launchTask = nil
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        guard !isPreviewMode else { return }
        MainActor.assumeIsolated {
            AppModel.shared.coordinator.stop()
            AppModel.shared.hud.stop()
        }
    }
}

@MainActor
func openSettings() {
    AppModel.shared.settingsWindow.show()
}

@MainActor
func openSetupAssistant() {
    AppModel.shared.setupAssistantWindow.show()
}
