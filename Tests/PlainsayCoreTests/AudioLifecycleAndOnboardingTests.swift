import AVFoundation
import CoreAudio
import Foundation
import os
import Testing
@testable import PlainsayCore

private final class LifecycleUnsignedTokenStore: CloudTokenStoring, @unchecked Sendable {
    var token: String?
}

@Suite("Audio lifecycle and onboarding permission activation")
@MainActor
struct AudioLifecycleAndOnboardingTests {
    private func temporaryDirectory(_ label: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsay-audio-onboard-\(label)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func isolatedSettings(_ label: String) -> PlainsaySettings {
        let settings = PlainsaySettings(
            defaults: UserDefaults(suiteName: "plainsay.audio-onboard.\(label).\(UUID().uuidString)")!
        )
        settings.playFeedbackSounds = false
        settings.hotkeyMode = .holdOnly
        return settings
    }

    private func makeCoordinator(
        label: String,
        recorder: FakeRecorder = FakeRecorder(),
        outputMute: FakeOutputMute = FakeOutputMute(),
        engine: FakeEngine = FakeEngine(),
        inserter: FakeInserter = FakeInserter()
    ) -> DictationCoordinator {
        DictationCoordinator(
            settings: isolatedSettings(label),
            history: TranscriptHistory(directory: temporaryDirectory("\(label)-history")),
            pendingAudio: PendingAudioStore(directory: temporaryDirectory("\(label)-pending")),
            cloud: PlainsayCloudClient(
                baseURL: "https://cloud.invalid.plainsay.tests",
                tokenStore: LifecycleUnsignedTokenStore()
            ),
            recorder: recorder,
            outputMute: outputMute,
            inserter: inserter,
            makeEngine: { _, _, _ in engine },
            makeCleaner: { _ in NoCleanup() },
            microphoneAuthorized: { true },
            usesInjectedEngine: true
        )
    }

    // MARK: - AudioRecorder lifecycle

    @Test("AudioRecorder ignores configuration changes posted by unrelated AVAudioEngine instances")
    func ignoresForeignEngineConfigurationChange() {
        let recorder = AudioRecorder(defaultInputDeviceID: { 42 })
        let foreignEngine = AVAudioEngine()

        NotificationCenter.default.post(
            name: .AVAudioEngineConfigurationChange,
            object: foreignEngine
        )

        #expect(!recorder.captureWasInterrupted)
        #expect(!recorder.needsEngineRebuild)
    }

    @Test("AudioRecorder does not schedule rebuild on wake if engine was never touched")
    func wakeOnUntouchedEngineIsNoOp() {
        let recorder = AudioRecorder(defaultInputDeviceID: { 42 })

        recorder.handleSystemWake()

        #expect(!recorder.needsEngineRebuild)
        #expect(!recorder.captureWasInterrupted)
    }

    @Test("AudioRecorder rebuild policy triggers on device change, device disconnect, or rebuild flag")
    func rebuildPolicyDetectsDeviceChanges() {
        #expect(!AudioRecorder.shouldRebuildEngine(needsRebuild: false, boundInputDeviceID: nil, currentInputDeviceID: 42))
        #expect(!AudioRecorder.shouldRebuildEngine(needsRebuild: false, boundInputDeviceID: 42, currentInputDeviceID: 42))
        #expect(AudioRecorder.shouldRebuildEngine(needsRebuild: false, boundInputDeviceID: 42, currentInputDeviceID: 99))
        #expect(AudioRecorder.shouldRebuildEngine(needsRebuild: false, boundInputDeviceID: 42, currentInputDeviceID: nil))
        #expect(AudioRecorder.shouldRebuildEngine(needsRebuild: true, boundInputDeviceID: 42, currentInputDeviceID: 42))
    }

    // MARK: - Sleep/wake and zero-sample capture

    @Test("System sleep during active recording cancels capture and restores muted output")
    func systemSleepCancelsRecordingAndRestoresOutput() async {
        let recorder = FakeRecorder()
        let outputMute = FakeOutputMute()
        let settings = isolatedSettings("sleep-cancel")
        settings.muteOutputWhileRecording = true
        let coordinator = DictationCoordinator(
            settings: settings,
            history: TranscriptHistory(directory: temporaryDirectory("sleep-history")),
            pendingAudio: PendingAudioStore(directory: temporaryDirectory("sleep-pending")),
            cloud: PlainsayCloudClient(
                baseURL: "https://cloud.invalid.plainsay.tests",
                tokenStore: LifecycleUnsignedTokenStore()
            ),
            recorder: recorder,
            outputMute: outputMute,
            inserter: FakeInserter(),
            makeEngine: { _, _, _ in FakeEngine() },
            makeCleaner: { _ in NoCleanup() },
            microphoneAuthorized: { true },
            usesInjectedEngine: true
        )
        await coordinator.reloadModel()

        coordinator.handleHotkeyEdge(.down(at: 0))
        #expect(coordinator.phase == .recording)
        #expect(recorder.isRecording)
        // Wait for the zero-delay mute task to apply.
        let deadline = ContinuousClock.now + .seconds(1)
        while !outputMute.isMuted && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(outputMute.isMuted)

        coordinator.handleSystemWillSleep()

        #expect(coordinator.phase == .cancelled)
        #expect(!recorder.isRecording)
        #expect(!outputMute.isMuted)
        #expect(!coordinator.mayStillWriteHistory)

        // Confirm activeEngineWork returned to 0 so model reloads do not deadlock.
        await coordinator.reloadModel()
        #expect(coordinator.modelState == .ready)
    }

    @Test("Sustained hold with zero captured samples surfaces a microphone error instead of silent discard")
    func zeroSamplesAfterSustainedHoldSurfacesError() async {
        let recorder = FakeRecorder()
        recorder.duration = 0
        recorder.elapsed = 1.5
        let coordinator = makeCoordinator(label: "zero-samples", recorder: recorder)
        await coordinator.reloadModel()

        coordinator.handleHotkeyEdge(.down(at: 0))
        #expect(coordinator.phase == .recording)

        coordinator.handleHotkeyEdge(.up(at: 1.5))

        guard case .error(let message) = coordinator.phase else {
            Issue.record("Expected error phase for zero-sample capture, got \(coordinator.phase)")
            return
        }
        #expect(!message.isEmpty)
        #expect(coordinator.lastErrorMessage == message)
        #expect(!coordinator.mayStillWriteHistory)
    }

    @Test("Quick stray tap with zero samples still silently discards to idle")
    func quickTapWithZeroSamplesDiscardsSilently() async {
        let recorder = FakeRecorder()
        recorder.duration = 0
        recorder.elapsed = 0.1
        let coordinator = makeCoordinator(label: "stray-tap", recorder: recorder)
        await coordinator.reloadModel()

        coordinator.handleHotkeyEdge(.down(at: 0))
        coordinator.handleHotkeyEdge(.up(at: 0.1))

        #expect(coordinator.phase == .idle)
        #expect(coordinator.lastErrorMessage == nil)
    }

    // MARK: - Onboarding hotkey startup & permission activation

    @Test("Hotkey tap failure while permissions are missing defers quietly without stuck HUD error")
    func hotkeyFailureWithoutPermissionsDefersQuietly() async {
        let coordinator = makeCoordinator(label: "hotkey-missing-perms")
        await coordinator.reloadModel()
        coordinator.startHotkeysOverride = { throw HotkeyMonitorError.tapCreationFailed }

        let started = coordinator.ensureHotkeysStarted(
            accessibilityGranted: false,
            inputMonitoringGranted: false
        )

        #expect(!started)
        #expect(coordinator.phase == .idle)
        #expect(coordinator.hotkeyErrorMessage == nil)
        #expect(coordinator.lastErrorMessage == nil)
        // Ready screen must still surface Missing Permissions (and Review Permissions button),
        // not hide it behind a stuck coordinator error.
        let readiness = SetupReadinessState.resolve(
            modelState: coordinator.modelState,
            phase: coordinator.phase,
            missingPermissions: [.accessibility, .inputMonitoring],
            hotkeyErrorMessage: coordinator.hotkeyErrorMessage
        )
        #expect(readiness == .missingPermissions([.accessibility, .inputMonitoring]))
    }

    @Test("Hotkey tap failure after permissions are granted surfaces restart guidance and clears once tap starts")
    func hotkeyFailureWithPermissionsSurfacesAndRecovers() async {
        let coordinator = makeCoordinator(label: "hotkey-recovery")
        await coordinator.reloadModel()
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        coordinator.startHotkeysOverride = {
            let count = attempts.withLock { value -> Int in
                value += 1
                return value
            }
            if count == 1 {
                throw HotkeyMonitorError.tapCreationFailed
            }
        }

        let firstAttempt = coordinator.ensureHotkeysStarted(
            accessibilityGranted: true,
            inputMonitoringGranted: true
        )
        #expect(!firstAttempt)
        // Must not pin a permanent error HUD at launch.
        #expect(coordinator.phase == .idle)
        #expect(coordinator.hotkeyErrorMessage != nil)
        #expect(coordinator.lastErrorMessage == coordinator.hotkeyErrorMessage)
        #expect(
            SetupReadinessState.resolve(
                modelState: coordinator.modelState,
                phase: coordinator.phase,
                missingPermissions: [],
                hotkeyErrorMessage: coordinator.hotkeyErrorMessage
            ) == .needsAttention
        )

        // Retrying once the tap can be created clears the hotkey error and restores readiness.
        let secondAttempt = coordinator.ensureHotkeysStarted(
            accessibilityGranted: true,
            inputMonitoringGranted: true
        )
        #expect(secondAttempt)
        #expect(coordinator.hotkeyErrorMessage == nil)
        #expect(coordinator.lastErrorMessage == nil)
        #expect(
            SetupReadinessState.resolve(
                modelState: coordinator.modelState,
                phase: coordinator.phase,
                missingPermissions: [],
                hotkeyErrorMessage: coordinator.hotkeyErrorMessage
            ) == .ready
        )
    }

    @Test("PermissionStatus.onGrantsChanged fires only when grants change, not on no-op refreshes")
    func permissionStatusNotifiesOnlyOnGrantTransition() {
        struct PollState: Sendable {
            var granted: [Permission: Bool] = [
                .microphone: false,
                .accessibility: false,
                .inputMonitoring: false,
            ]
            var promptable: [Permission: Bool] = [
                .microphone: true,
                .accessibility: true,
                .inputMonitoring: true,
            ]
            var notifications = 0
        }

        let state = OSAllocatedUnfairLock(initialState: PollState())

        let status = PermissionStatus(
            isGranted: { perm in state.withLock { $0.granted[perm] == true } },
            canStillPrompt: { perm in state.withLock { $0.promptable[perm] == true } }
        )
        status.onGrantsChanged = {
            state.withLock { $0.notifications += 1 }
        }

        // No-op refresh: must not fire.
        status.refresh()
        #expect(state.withLock { $0.notifications } == 0)

        // Promptable-only change: must not fire.
        state.withLock { $0.promptable[.accessibility] = false }
        status.refresh()
        #expect(state.withLock { $0.notifications } == 0)

        // Grant transition: must fire once.
        state.withLock { $0.granted[.accessibility] = true }
        status.refresh()
        #expect(state.withLock { $0.notifications } == 1)

        // Subsequent unchanged refresh: must not fire again.
        status.refresh()
        #expect(state.withLock { $0.notifications } == 1)
    }

    @Test("dismissLastIssue clears a matching error phase")
    func dismissLastIssueClearsMatchingErrorPhase() async {
        let recorder = FakeRecorder()
        recorder.duration = 0
        recorder.elapsed = 1.5
        let coordinator = makeCoordinator(label: "dismiss-error", recorder: recorder)
        await coordinator.reloadModel()

        coordinator.handleHotkeyEdge(.down(at: 0))
        coordinator.handleHotkeyEdge(.up(at: 1.5))

        guard case .error = coordinator.phase else {
            Issue.record("Expected error phase")
            return
        }
        #expect(coordinator.lastErrorMessage != nil)

        coordinator.dismissLastIssue()
        #expect(coordinator.phase == .idle)
        #expect(coordinator.lastErrorMessage == nil)
    }
}
