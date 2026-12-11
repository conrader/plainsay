import Foundation
import PlainsayCore
import Testing
@testable import PlainsayApp

@Suite("Onboarding and app hardening")
struct OnboardingAndAppHardeningTests {
    @Test("Setup assistant resumes saved step only during incomplete onboarding, never when reopened later")
    @MainActor
    func setupInitialStepResetsAfterCompletion() {
        #expect(SetupAssistantView.initialStep(needsOnboarding: true, savedStep: 0) == .speech)
        #expect(
            SetupAssistantView.initialStep(
                needsOnboarding: true,
                savedStep: SetupAssistantView.Step.permissions.rawValue
            ) == .permissions
        )
        #expect(SetupAssistantView.initialStep(needsOnboarding: true, savedStep: 99) == .speech)

        // Once onboarding is complete, reopening Setup Assistant must always
        // start at Speech even if a prior run closed on Ready or Permissions.
        #expect(
            SetupAssistantView.initialStep(
                needsOnboarding: false,
                savedStep: SetupAssistantView.Step.ready.rawValue
            ) == .speech
        )
        #expect(
            SetupAssistantView.initialStep(
                needsOnboarding: false,
                savedStep: SetupAssistantView.Step.permissions.rawValue
            ) == .speech
        )
    }

    @Test("Resuming interrupted onboarding after Configure preserves the user's chosen on-device model")
    @MainActor
    func setupInitialSpeechDraftPreservesConfirmedModel() {
        // Before Configure is confirmed (steps 0–2), recommend based on spoken languages.
        let beforeConfigure = SetupAssistantView.initialSpeechDraft(
            needsOnboarding: true,
            savedStep: SetupAssistantView.Step.configure.rawValue,
            persistedModel: .smallEN,
            spokenLanguages: ["en"]
        )
        #expect(beforeConfigure.model == OnDeviceModel.recommended(for: ["en"]))
        #expect(!beforeConfigure.manuallyChosen)

        // After Configure is confirmed (steps 3+, e.g. macOS relaunched on Permissions),
        // preserve the user's persisted choice rather than resetting to the default recommendation.
        let afterRestartOnPermissions = SetupAssistantView.initialSpeechDraft(
            needsOnboarding: true,
            savedStep: SetupAssistantView.Step.permissions.rawValue,
            persistedModel: .smallEN,
            spokenLanguages: ["en"]
        )
        #expect(afterRestartOnPermissions.model == .smallEN)
        #expect(afterRestartOnPermissions.manuallyChosen)

        // Re-running Setup Assistant after completion also preserves persisted model.
        let reopenedAfterCompletion = SetupAssistantView.initialSpeechDraft(
            needsOnboarding: false,
            savedStep: 0,
            persistedModel: .distilLargeV3Turbo,
            spokenLanguages: ["en"]
        )
        #expect(reopenedAfterCompletion.model == .distilLargeV3Turbo)
        #expect(reopenedAfterCompletion.manuallyChosen)
    }

    @Test("Configure step validates custom BYOK Base URL and model in addition to API key")
    @MainActor
    func configureContinueRequirementValidatesCustomRemoteProvider() {
        // Non-configure steps are never gated.
        #expect(SetupAssistantView.continueRequirement(
            step: .speech,
            speechSource: .remote,
            cloudAccountActive: false,
            asrProvider: .custom,
            asrAPIKey: "",
            resolvedASRModel: "",
            resolvedASRBaseURL: ""
        ) == nil)

        // Preset remote provider requires a non-whitespace API key.
        #expect(SetupAssistantView.continueRequirement(
            step: .configure,
            speechSource: .remote,
            cloudAccountActive: false,
            asrProvider: .groq,
            asrAPIKey: "   ",
            resolvedASRModel: ASRProvider.groq.defaultModel,
            resolvedASRBaseURL: ASRProvider.groq.defaultBaseURL
        ) != nil)
        #expect(SetupAssistantView.continueRequirement(
            step: .configure,
            speechSource: .remote,
            cloudAccountActive: false,
            asrProvider: .groq,
            asrAPIKey: "gsk_valid",
            resolvedASRModel: ASRProvider.groq.defaultModel,
            resolvedASRBaseURL: ASRProvider.groq.defaultBaseURL
        ) == nil)

        // Custom remote provider also requires a valid http(s) Base URL and a model name.
        #expect(SetupAssistantView.continueRequirement(
            step: .configure,
            speechSource: .remote,
            cloudAccountActive: false,
            asrProvider: .custom,
            asrAPIKey: "sk-custom",
            resolvedASRModel: "whisper-1",
            resolvedASRBaseURL: ""
        ) != nil)
        #expect(SetupAssistantView.continueRequirement(
            step: .configure,
            speechSource: .remote,
            cloudAccountActive: false,
            asrProvider: .custom,
            asrAPIKey: "sk-custom",
            resolvedASRModel: "whisper-1",
            resolvedASRBaseURL: "ftp://example.com/v1"
        ) != nil)
        #expect(SetupAssistantView.continueRequirement(
            step: .configure,
            speechSource: .remote,
            cloudAccountActive: false,
            asrProvider: .custom,
            asrAPIKey: "sk-custom",
            resolvedASRModel: "   ",
            resolvedASRBaseURL: "https://example.com/v1/"
        ) != nil)
        #expect(SetupAssistantView.continueRequirement(
            step: .configure,
            speechSource: .remote,
            cloudAccountActive: false,
            asrProvider: .custom,
            asrAPIKey: "sk-custom",
            resolvedASRModel: "whisper-1",
            resolvedASRBaseURL: "https://example.com/v1/"
        ) == nil)

        #expect(!SetupAssistantView.isValidCustomASRBaseURL(""))
        #expect(!SetupAssistantView.isValidCustomASRBaseURL("not-a-url"))
        #expect(!SetupAssistantView.isValidCustomASRBaseURL("https://"))
        #expect(SetupAssistantView.isValidCustomASRBaseURL("http://localhost:8080/v1"))
        #expect(SetupAssistantView.isValidCustomASRBaseURL("https://api.example.com/v1///"))
    }

    @Test("SpeechConfigurationSnapshot detects spoken-language and remote-provider changes")
    @MainActor
    func speechConfigurationSnapshotDetectsAllEngineInputs() throws {
        let suite = "plainsay.onboarding-snapshot.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let settings = PlainsaySettings(defaults: defaults)

        let baseline = SetupAssistantView.SpeechConfigurationSnapshot(settings: settings)

        settings.spokenLanguages = ["en", "pl"]
        let withLanguages = SetupAssistantView.SpeechConfigurationSnapshot(settings: settings)
        #expect(withLanguages != baseline)

        settings.transcriptionSource = .remote
        settings.asrProvider = .groq
        let remoteGroq = SetupAssistantView.SpeechConfigurationSnapshot(settings: settings)

        settings.asrProvider = .openAI
        #expect(SetupAssistantView.SpeechConfigurationSnapshot(settings: settings) != remoteGroq)

        let remoteOpenAI = SetupAssistantView.SpeechConfigurationSnapshot(settings: settings)
        settings.asrModel = "gpt-4o-mini-transcribe"
        #expect(SetupAssistantView.SpeechConfigurationSnapshot(settings: settings) != remoteOpenAI)

        settings.asrProvider = .custom
        let customEmpty = SetupAssistantView.SpeechConfigurationSnapshot(settings: settings)
        settings.asrBaseURL = "https://asr.example.com/v1"
        #expect(SetupAssistantView.SpeechConfigurationSnapshot(settings: settings) != customEmpty)
    }

    @Test("AppStartupState records startup synchronously so immediate speech changes trigger reloadModel")
    @MainActor
    func appStartupStateSynchronouslyTracksStartupAndReloadsOnFollowUpChange() async {
        let state = AppStartupState()
        var startCount = 0
        var reloadCount = 0

        #expect(!state.hasStarted)

        // First confirmation starts the app and synchronously marks hasStarted = true.
        let firstTask = state.confirmSpeechSelection(
            selectionChanged: false,
            modelState: .idle,
            startBody: { startCount += 1 },
            reloadModel: { reloadCount += 1 }
        )
        #expect(state.hasStarted)

        // A second confirmation on the very same turn (before the first Task executes)
        // with selectionChanged == true must reload rather than race a nil startTask.
        let secondTask = state.confirmSpeechSelection(
            selectionChanged: true,
            modelState: .downloading(progress: 0.1),
            startBody: { startCount += 1 },
            reloadModel: { reloadCount += 1 }
        )

        // A failed model state also triggers reload even when selectionChanged is false.
        let thirdTask = state.confirmSpeechSelection(
            selectionChanged: false,
            modelState: .failed("network lost"),
            startBody: { startCount += 1 },
            reloadModel: { reloadCount += 1 }
        )

        // A ready model with no change is a no-op.
        let fourthTask = state.confirmSpeechSelection(
            selectionChanged: false,
            modelState: .ready,
            startBody: { startCount += 1 },
            reloadModel: { reloadCount += 1 }
        )

        await firstTask?.value
        await secondTask?.value
        await thirdTask?.value
        #expect(fourthTask == nil)

        #expect(startCount == 1)
        #expect(reloadCount == 2)
    }

    @Test("Menu bar status, recovery action, and accessibility label surface hotkey errors")
    func menuBarSurfacesHotkeyErrorAndRestartRecovery() {
        let hotkeyError = "Hotkey event tap failed — restart Plainsay."

        let status = MenuContent.unresolvedHotkeyStatus(hotkeyErrorMessage: hotkeyError)
        #expect(status?.contains(hotkeyError) == true)
        #expect(MenuContent.unresolvedHotkeyStatus(hotkeyErrorMessage: nil) == nil)
        #expect(MenuContent.unresolvedHotkeyStatus(hotkeyErrorMessage: "") == nil)

        #expect(MenuContent.resolvedHeaderRecoveryAction(modelAction: nil, hotkeyErrorMessage: hotkeyError) == .restart)
        #expect(MenuContent.resolvedHeaderRecoveryAction(modelAction: .retry, hotkeyErrorMessage: hotkeyError) == .retry)
        #expect(MenuContent.resolvedHeaderRecoveryAction(modelAction: nil, hotkeyErrorMessage: nil) == nil)

        let a11y = MenuBarIcon.hotkeyErrorAccessibilityLabel(hotkeyErrorMessage: hotkeyError)
        #expect(a11y?.contains(hotkeyError) == true)
        #expect(MenuBarIcon.hotkeyErrorAccessibilityLabel(hotkeyErrorMessage: nil) == nil)
    }

    @Test("Translation targets deduplicate regional variants and retain active targets")
    func translationTargetsDeduplicateAndRetainActiveTarget() {
        #expect(
            MenuContent.resolvedTranslationTargets(
                spokenLanguages: ["en-US", "en-GB", "pl-PL", "pl"],
                activeTarget: nil
            ) == ["en", "pl"]
        )
        #expect(
            MenuContent.resolvedTranslationTargets(
                spokenLanguages: ["pl"],
                activeTarget: "de-DE"
            ) == ["pl", "en", "de"]
        )
        #expect(
            MenuContent.resolvedTranslationTargets(
                spokenLanguages: [],
                activeTarget: nil
            ) == ["en"]
        )
        #expect(
            MenuContent.resolvedTranslationTargets(
                spokenLanguages: [" ", "\n", "pl-PL"],
                activeTarget: nil
            ) == ["pl", "en"]
        )
        #expect(MenuContent.isTranslationOff(activeTarget: nil) == true)
        #expect(MenuContent.isTranslationOff(activeTarget: "   ") == true)
        #expect(MenuContent.isTranslationOff(activeTarget: "en") == false)
    }

    @Test("Profile app picker rejects Plainsay's own bundle identifier and empty values")
    @MainActor
    func profileAppsRejectsOwnBundleIdentifier() {
        #expect(ProfileApps.selectableBundleIdentifier(nil) == nil)
        #expect(ProfileApps.selectableBundleIdentifier("") == nil)
        #expect(ProfileApps.selectableBundleIdentifier(DictationProfile.ownBundleIdentifier) == nil)
        #expect(ProfileApps.selectableBundleIdentifier(DictationProfile.ownBundleIdentifier.uppercased()) == nil)
        #expect(ProfileApps.selectableBundleIdentifier("com.apple.mail") == "com.apple.mail")
    }

    @Test("HUD elapsed seconds clamp non-finite and negative intervals safely")
    func hudClampedElapsedSecondsHandlesNonFiniteAndNegative() {
        #expect(HUDView.clampedElapsedSeconds(-5) == 0)
        #expect(HUDView.clampedElapsedSeconds(.nan) == 0)
        #expect(HUDView.clampedElapsedSeconds(.infinity) == 0)
        #expect(HUDView.clampedElapsedSeconds(-.infinity) == 0)
        #expect(HUDView.clampedElapsedSeconds(1e300) == Int(Double(Int.max / 2)))
        #expect(HUDView.clampedElapsedSeconds(65.9) == 65)
    }

    @Test("ModelLoadStatusView uses voice-specific accessibility labels for voice subject")
    @MainActor
    func modelLoadStatusAccessibilityRespectsSubject() {
        let speechDownloading = ModelLoadStatusView.accessibilityLabel(for: .downloading(progress: 0.4), subject: .speech)
        let voiceDownloading = ModelLoadStatusView.accessibilityLabel(for: .downloading(progress: 0.4), subject: .voice)
        #expect(speechDownloading != voiceDownloading)
        #expect(voiceDownloading.localizedCaseInsensitiveContains("voice"))

        let speechPreparing = ModelLoadStatusView.accessibilityLabel(for: .loading(progress: nil), subject: .speech)
        let voicePreparing = ModelLoadStatusView.accessibilityLabel(for: .loading(progress: nil), subject: .voice)
        #expect(speechPreparing != voicePreparing)
        #expect(voicePreparing.localizedCaseInsensitiveContains("voice"))
    }

    @Test("On-device model coverage warning reports unsupported languages and omits warning when covered")
    @MainActor
    func modelCoverageWarningFormatsUnsupportedLanguagesAndRecommendation() {
        // Covered languages return nil across Parakeet Ultra, Cohere 2.0 Nano/Full, and Whisper.
        #expect(
            OnDeviceModelCoveragePresentation.unsupportedLanguagesWarning(
                for: .parakeetUltra,
                spokenLanguages: ["en", "pl"],
                interfaceLanguage: "en"
            ) == nil
        )
        #expect(
            OnDeviceModelCoveragePresentation.unsupportedLanguagesWarning(
                for: .cohereTranscribe2Nano,
                spokenLanguages: ["en", "ja"],
                interfaceLanguage: "en"
            ) == nil
        )
        #expect(
            OnDeviceModelCoveragePresentation.unsupportedLanguagesWarning(
                for: .cohereTranscribe2,
                spokenLanguages: ["en", "ko", "zh"],
                interfaceLanguage: "en"
            ) == nil
        )
        #expect(
            OnDeviceModelCoveragePresentation.unsupportedLanguagesWarning(
                for: .largeV3Turbo,
                spokenLanguages: ["en", "ja", "pl"],
                interfaceLanguage: "en"
            ) == nil
        )

        // Parakeet Ultra does not cover Japanese; warning names Japanese and the recommended model.
        let parakeetWarning = OnDeviceModelCoveragePresentation.unsupportedLanguagesWarning(
            for: .parakeetUltra,
            spokenLanguages: ["en", "ja"],
            interfaceLanguage: "en"
        )
        #expect(parakeetWarning?.contains("Japanese") == true)
        #expect(parakeetWarning?.contains(OnDeviceModel.recommended(for: ["en", "ja"]).displayName) == true)

        // Cohere 2.0 Nano and Full do not cover Ukrainian; warning names Ukrainian and the recommended model.
        let cohereRecommendation = OnDeviceModel.recommended(for: ["en", "uk"]).displayName
        let cohereNanoWarning = OnDeviceModelCoveragePresentation.unsupportedLanguagesWarning(
            for: .cohereTranscribe2Nano,
            spokenLanguages: ["en", "uk"],
            interfaceLanguage: "en"
        )
        #expect(cohereNanoWarning?.contains("Ukrainian") == true)
        #expect(cohereNanoWarning?.contains(cohereRecommendation) == true)

        let cohereFullWarning = OnDeviceModelCoveragePresentation.unsupportedLanguagesWarning(
            for: .cohereTranscribe2,
            spokenLanguages: ["en", "uk"],
            interfaceLanguage: "en"
        )
        #expect(cohereFullWarning == cohereNanoWarning)

        // English-only Whisper warns on non-English languages.
        let whisperENWarning = OnDeviceModelCoveragePresentation.unsupportedLanguagesWarning(
            for: .baseEN,
            spokenLanguages: ["en", "pl"],
            interfaceLanguage: "en"
        )
        #expect(whisperENWarning?.contains("Polish") == true)
        #expect(whisperENWarning?.contains(OnDeviceModel.recommended(for: ["en", "pl"]).displayName) == true)
    }
}
