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
    private var startTask: Task<Void, Never>?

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
            guard let self, self.startTask != nil else { return }
            self.coordinator.ensureHotkeysStarted(
                accessibilityGranted: self.permissionStatus.isGranted(.accessibility),
                inputMonitoringGranted: self.permissionStatus.isGranted(.inputMonitoring)
            )
        }
    }

    /// Starts the long-lived services once. Setup and normal launch can race
    /// here without installing two hotkey monitors or loading two models.
    func start(requestMicrophonePermission: Bool = true) async {
        if let startTask {
            await startTask.value
            return
        }

        usageStatistics.updateConsent(settings.usageStatisticsConsentRevision)
        hud.start()
        let task = Task { @MainActor [coordinator] in
            await coordinator.start(requestMicrophonePermission: requestMicrophonePermission)
        }
        startTask = task
        await task.value
    }

    /// The model choice is deliberately confirmed before startup: first-run
    /// setup must never download the default model while the user is still
    /// deciding. Re-running setup reloads an already-running coordinator.
    private func prepareSelectedSpeechModelFromSetup(selectionChanged: Bool) {
        if startTask == nil {
            Task { await start(requestMicrophonePermission: false) }
        } else if selectionChanged || coordinator.modelState == .idle {
            Task { await coordinator.reloadModel() }
        } else if case .failed = coordinator.modelState {
            Task { await coordinator.reloadModel() }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var sleepObserver: (any NSObjectProtocol)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu bar only: no Dock icon, no app switcher entry.
        NSApp.setActivationPolicy(.accessory)

        if renderVoiceEditPreviewIfRequested() { return }
        if renderCorrectionPreviewIfRequested() { return }

        // Design review mode: render the HUD's states and start nothing else.
        if ProcessInfo.processInfo.environment["WSPR_HUD_PREVIEW"] == "1" {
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

        Task { @MainActor in
            let model = AppModel.shared
            model.permissionStatus.refresh()
            model.settings.migrateLegacyOnboardingIfNeeded(
                allPermissionsGranted: model.permissionStatus.allGranted
            )

            if model.settings.needsOnboarding {
                // Let the menu-bar scene finish mounting before bringing its
                // companion first-run window forward.
                try? await Task.sleep(for: .milliseconds(250))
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
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            }
            // Permission buttons own every system prompt. Launch can prepare
            // the selected model, but must not surprise the user with one.
            await model.start(requestMicrophonePermission: false)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppModel.shared.permissionStatus.refresh()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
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
