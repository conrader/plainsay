import Foundation
import Testing
@testable import PlainsayCore

@Suite("Setup assistant settings")
@MainActor
struct OnboardingSettingsTests {
    @Test("A new preferences store needs the current setup")
    func newInstallNeedsOnboarding() {
        let settings = makeSettings()

        #expect(settings.onboardingVersion == 0)
        #expect(settings.needsOnboarding)
    }

    @Test("A new setup starts with Local speech")
    func newInstallStartsLocal() {
        let settings = makeSettings()

        #expect(settings.needsOnboarding)
        #expect(settings.transcriptionSource == .onDevice)
    }

    @Test("Only Plainsay Cloud bundles Polishing")
    func cloudBundlesPolishing() {
        #expect(TranscriptionSource.cloud.bundlesPolishing)
        #expect(!TranscriptionSource.onDevice.bundlesPolishing)
        #expect(!TranscriptionSource.remote.bundlesPolishing)
    }

    @Test("Confirming Cloud selects and persists its included Polishing")
    func cloudSelectionIncludesPolishing() {
        let defaults = makeDefaults()
        let settings = PlainsaySettings(defaults: defaults)
        settings.cleanupEnabled = false
        settings.cleanupProvider = .anthropic

        let changed = settings.applySetupSpeechSelection(
            source: .cloud,
            model: .smallEN
        )

        #expect(changed)
        #expect(settings.transcriptionSource == .cloud)
        #expect(settings.model == .smallEN)
        #expect(settings.cleanupEnabled)
        #expect(settings.cleanupProvider == .plainsay)

        let relaunched = PlainsaySettings(defaults: defaults)
        #expect(relaunched.transcriptionSource == .cloud)
        #expect(relaunched.cleanupEnabled)
        #expect(relaunched.cleanupProvider == .plainsay)
    }

    @Test("Repairing Cloud Polishing counts as a configuration change")
    func cloudPolishingRepairTriggersRefresh() {
        let settings = makeSettings()
        settings.transcriptionSource = .cloud
        settings.model = .smallEN
        settings.cleanupEnabled = true
        settings.cleanupProvider = .gemini

        let repaired = settings.applySetupSpeechSelection(
            source: .cloud,
            model: .smallEN
        )
        let repeated = settings.applySetupSpeechSelection(
            source: .cloud,
            model: .smallEN
        )

        #expect(repaired)
        #expect(!repeated)
        #expect(settings.cleanupProvider == .plainsay)
    }

    @Test("Local and BYOK speech preserve the independent Polishing choice")
    func nonCloudSelectionPreservesPolishing() {
        for source in [TranscriptionSource.onDevice, .remote] {
            let settings = makeSettings()
            settings.cleanupEnabled = false
            settings.cleanupProvider = .custom

            settings.applySetupSpeechSelection(source: source, model: .baseEN)

            #expect(settings.transcriptionSource == source)
            #expect(!settings.cleanupEnabled)
            #expect(settings.cleanupProvider == .custom)
        }
    }

    @Test("Completing setup persists its version")
    func completionPersists() {
        let defaults = makeDefaults()
        let settings = PlainsaySettings(defaults: defaults)

        settings.onboardingVersion = PlainsaySettings.currentOnboardingVersion

        let relaunched = PlainsaySettings(defaults: defaults)
        #expect(relaunched.onboardingVersion == 1)
        #expect(!relaunched.needsOnboarding)
    }

    @Test("A fully-authorized legacy install skips first-run setup")
    func authorizedLegacyInstallMigrates() {
        let settings = makeSettings()

        let migrated = settings.migrateLegacyOnboardingIfNeeded(
            allPermissionsGranted: true
        )

        #expect(migrated)
        #expect(settings.onboardingVersion == PlainsaySettings.currentOnboardingVersion)
        #expect(!settings.needsOnboarding)
    }

    @Test("Missing permissions do not make a new install look migrated")
    func incompleteInstallDoesNotMigrate() {
        let settings = makeSettings()

        let migrated = settings.migrateLegacyOnboardingIfNeeded(
            allPermissionsGranted: false
        )

        #expect(!migrated)
        #expect(settings.onboardingVersion == 0)
        #expect(settings.needsOnboarding)
    }

    @Test("A configured legacy install migrates even when a permission is missing")
    func configuredLegacyInstallWithMissingPermissionMigrates() {
        let defaults = makeDefaults()
        let legacySettings = PlainsaySettings(defaults: defaults)
        legacySettings.model = .parakeetTDT06BV3

        let updatedSettings = PlainsaySettings(defaults: defaults)
        let migrated = updatedSettings.migrateLegacyOnboardingIfNeeded(
            allPermissionsGranted: false
        )

        #expect(migrated)
        #expect(updatedSettings.onboardingVersion == PlainsaySettings.currentOnboardingVersion)
        #expect(!updatedSettings.needsOnboarding)
    }

    @Test("Closing a presented setup never masquerades as a legacy install")
    func interruptedFirstRunDoesNotMigrate() {
        let defaults = makeDefaults()
        let firstRun = PlainsaySettings(defaults: defaults)
        firstRun.model = .parakeetTDT06BV3
        firstRun.onboardingWasPresented = true

        let relaunched = PlainsaySettings(defaults: defaults)

        let migrated = relaunched.migrateLegacyOnboardingIfNeeded(
            allPermissionsGranted: false
        )

        #expect(!migrated)
        #expect(relaunched.onboardingVersion == 0)
        #expect(relaunched.needsOnboarding)
    }

    @Test("Migration never rewrites an existing version")
    func existingVersionIsPreserved() {
        let settings = makeSettings()
        settings.onboardingVersion = PlainsaySettings.currentOnboardingVersion + 1

        let migrated = settings.migrateLegacyOnboardingIfNeeded(
            allPermissionsGranted: true
        )

        #expect(!migrated)
        #expect(settings.onboardingVersion == PlainsaySettings.currentOnboardingVersion + 1)
        #expect(!settings.needsOnboarding)
    }

    private func makeSettings() -> PlainsaySettings {
        PlainsaySettings(defaults: makeDefaults())
    }

    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "plainsay.onboarding.\(UUID().uuidString)")!
    }
}

@Suite("Setup resumes after a permission relaunch")
@MainActor
struct OnboardingStepTests {
    private func freshSettings() -> PlainsaySettings {
        let suite = "plainsay.tests.step.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return PlainsaySettings(defaults: defaults)
    }

    /// Granting Accessibility or Input Monitoring makes macOS quit the app.
    /// Setup is interrupted precisely when the user does what setup asked, so
    /// the step has to outlive the process.
    @Test("A step survives being written and read back")
    func stepPersists() {
        let settings = freshSettings()
        #expect(settings.onboardingStep == 0)

        settings.onboardingStep = 5
        #expect(settings.onboardingStep == 5)
    }

    @Test("A fresh install starts at the beginning")
    func freshInstallStartsAtZero() {
        #expect(freshSettings().onboardingStep == 0)
    }

    @Test("Engine startup resumes on relaunch only after Configure has been passed")
    func engineStartupResumesAfterConfigure() {
        let settings = freshSettings()

        for step in 0..<PlainsaySettings.speechConfirmedOnboardingStep {
            settings.onboardingStep = step
            #expect(!settings.shouldStartEngineDuringOnboarding, "step \(step) must not start before Configure")
        }

        for step in PlainsaySettings.speechConfirmedOnboardingStep...6 {
            settings.onboardingStep = step
            #expect(settings.shouldStartEngineDuringOnboarding, "step \(step) must resume engine startup")
        }

        // Once onboarding is completed, normal launch owns startup instead.
        settings.onboardingVersion = PlainsaySettings.currentOnboardingVersion
        #expect(!settings.shouldStartEngineDuringOnboarding)
    }
}

@Suite("Onboarding readiness and permission status")
@MainActor
struct OnboardingReadinessTests {
    @Test("PermissionStatus updates canStillPrompt even when grant state is unchanged")
    func permissionStatusTracksPromptConsumption() {
        @MainActor
        final class PermissionStateBox {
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
        }

        let box = PermissionStateBox()
        let status = PermissionStatus(
            isGranted: { box.granted[$0] == true },
            canStillPrompt: { box.promptable[$0] == true }
        )

        #expect(status.canStillPrompt(.accessibility))
        #expect(!status.isGranted(.accessibility))

        // Consuming the one-time Accessibility prompt leaves isGranted false,
        // but must immediately flip canStillPrompt so the button becomes "Open Settings…".
        box.promptable[.accessibility] = false
        status.refresh()
        #expect(!status.canStillPrompt(.accessibility))
        #expect(!status.isGranted(.accessibility))

        // Granting all permissions updates allGranted and empties missing.
        for permission in Permission.allCases {
            box.granted[permission] = true
        }
        status.refresh()
        #expect(status.allGranted)
        #expect(status.missing.isEmpty)
    }

    @Test("Ready screen distinguishes missing permissions, model failures, and active preparation")
    func setupReadinessResolution() {
        #expect(
            SetupReadinessState.resolve(
                modelState: .ready,
                phase: .idle,
                missingPermissions: []
            ) == .ready
        )

        #expect(
            SetupReadinessState.resolve(
                modelState: .ready,
                phase: .idle,
                missingPermissions: [.accessibility, .inputMonitoring]
            ) == .missingPermissions([.accessibility, .inputMonitoring])
        )

        #expect(
            SetupReadinessState.resolve(
                modelState: .downloading(progress: 0.4),
                phase: .idle,
                missingPermissions: [.accessibility]
            ) == .preparing
        )

        #expect(
            SetupReadinessState.resolve(
                modelState: .loading(progress: nil),
                phase: .idle,
                missingPermissions: []
            ) == .preparing
        )

        #expect(
            SetupReadinessState.resolve(
                modelState: .failed("network offline"),
                phase: .idle,
                missingPermissions: []
            ) == .needsAttention
        )

        #expect(
            SetupReadinessState.resolve(
                modelState: .ready,
                phase: .error("hotkey monitor failed"),
                missingPermissions: []
            ) == .needsAttention
        )
    }
}
