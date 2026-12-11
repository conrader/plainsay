import FluidAudio
import Foundation
import Testing
@testable import PlainsayCore

@Suite("On-device model selection")
@MainActor
struct OnDeviceModelTests {
    private func makeSettings() -> PlainsaySettings {
        PlainsaySettings(
            defaults: UserDefaults(suiteName: "plainsay.models.\(UUID().uuidString)")!
        )
    }

    @Test("Parakeet persists as the selected local model")
    func parakeetPersists() {
        let suiteName = "plainsay.models.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let settings = PlainsaySettings(defaults: defaults)

        settings.model = .parakeetTDT06BV3

        #expect(PlainsaySettings(defaults: defaults).model == .parakeetTDT06BV3)
    }

    @Test("A Polish-primary bilingual legacy install without a model keeps Whisper Turbo")
    func legacyPolishEnglishModelFallback() {
        let suite = "plainsay.models.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        PlainsaySettings(defaults: defaults).spokenLanguages = ["pl", "en"]
        #expect(defaults.object(forKey: "model") == nil)

        let upgraded = PlainsaySettings(defaults: defaults)
        #expect(upgraded.model == .largeV3Turbo)
        #expect(upgraded.migrateLegacyOnboardingIfNeeded(allPermissionsGranted: false))
        #expect(ProviderFactory.makeEngine(upgraded) { _ in } is WhisperKitEngine)
        #expect(PlainsaySettings(defaults: defaults).model == .largeV3Turbo)
    }

    @Test("First-run Polish-primary bilingual setup defaults to Parakeet and persists the choice")
    func firstRunPolishEnglishModelFallback() {
        let suite = "plainsay.models.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = PlainsaySettings(defaults: defaults)
        settings.onboardingWasPresented = true
        settings.spokenLanguages = ["en", "pl"]
        #expect(PlainsaySettings(defaults: defaults).model == .largeV3Turbo)

        settings.spokenLanguages = ["pl-PL", "en-US"]
        let expected: OnDeviceModel = OnDeviceModel.parakeetUltra.isSupportedOnCurrentHardware
            ? .parakeetUltra : .largeV3Turbo
        let resumedSetup = PlainsaySettings(defaults: defaults)
        #expect(resumedSetup.model == expected)
        #expect(defaults.object(forKey: "model") == nil)

        let recommendation = OnDeviceModel.recommended(for: resumedSetup.spokenLanguages)
        #expect(recommendation == expected)
        resumedSetup.applySetupSpeechSelection(source: .onDevice, model: recommendation)
        resumedSetup.onboardingVersion = PlainsaySettings.currentOnboardingVersion

        #expect(defaults.data(forKey: "model") != nil)
        #expect(PlainsaySettings(defaults: defaults).model == expected)
    }

    @Test("A preference written by the old Whisper-only enum still decodes")
    func oldWhisperPreferenceStillDecodes() {
        let suite = "plainsay.models.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let setup = PlainsaySettings(defaults: defaults)
        setup.onboardingWasPresented = true
        setup.spokenLanguages = ["pl", "en"]
        defaults.set(
            Data(#""openai_whisper-small.en""#.utf8),
            forKey: "model"
        )

        #expect(PlainsaySettings(defaults: defaults).model == .smallEN)
    }

    @Test("The factory constructs Parakeet for the Parakeet selection")
    func factorySelectsParakeet() {
        let settings = makeSettings()
        settings.transcriptionSource = .onDevice
        settings.model = .parakeetTDT06BV3

        let engine = ProviderFactory.makeEngine(settings) { _ in }

        #expect(engine is ParakeetEngine)
    }

    @Test("Whisper selections continue to use WhisperKit")
    func factoryKeepsWhisperKit() {
        let settings = makeSettings()
        settings.transcriptionSource = .onDevice
        settings.model = .largeV3Turbo

        let engine = ProviderFactory.makeEngine(settings) { _ in }

        #expect(engine is WhisperKitEngine)
    }

    @Test("Parakeet advertises its actual local capabilities")
    func parakeetMetadata() {
        let model = OnDeviceModel.parakeetTDT06BV3

        #expect(!model.isEnglishOnly)
        #expect(!model.supportsDecoderPrompt)
        #expect(model.approximateSize.contains("483"))
    }

    private var expectedRecommendation: OnDeviceModel {
        OnDeviceModel.parakeetUltra.isSupportedOnCurrentHardware ? .parakeetUltra : .largeV3Turbo
    }

    @Test("Ultra is the default across the Parakeet language set")
    func ultraDefault() {
        #expect(DictationTuning.defaultModel == .parakeetUltra)
        #expect(OnDeviceModel.parakeetLanguageCodes.count == 25)
        for language in Language.allCases {
            let expected = ["be", "bs", "sr"].contains(language.rawValue) ? .largeV3Turbo : expectedRecommendation
            #expect(OnDeviceModel.recommended(for: [language.rawValue]) == expected)
        }
    }

    @Test("New model sizes and capabilities match the downloaded variants")
    func newModelMetadata() {
        for (model, size) in [
            (OnDeviceModel.parakeetUltra, "632"),
            (.cohereTranscribe2Nano, "530"),
            (.cohereTranscribe2, "4.26"),
        ] {
            #expect(!model.isEnglishOnly)
            #expect(!model.supportsDecoderPrompt)
            #expect(model.whisperKitModelID == nil)
            #expect(model.approximateSize.replacingOccurrences(of: ",", with: ".").contains(size))
            #expect(model.isSupportedOnCurrentHardware == OnDeviceModel.parakeetTDT06BV3.isSupportedOnCurrentHardware)
        }
        let cohereCodes = Set(CohereAsrConfig.Language.allCases.map(\.rawValue))
        #expect(cohereCodes == Set(["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]))
    }

    @Test("Cohere coverage matches the 14 language codes in FluidAudio")
    func cohereLanguageCoverage() {
        #expect(OnDeviceModel.cohereLanguageCodes.count == 14)
        #expect(OnDeviceModel.cohereLanguageCodes == Set(CohereAsrConfig.Language.allCases.map(\.rawValue)))
    }

    @Test("Model coverage reports distinct uncovered primary languages in selection order")
    func unsupportedSpokenLanguages() {
        let languages = [" EN-US ", "ja-JP", "uk-UA", "pl-PL", "JA", " ", "pt_BR", "ar", "uk"]
        let scenarios: [(OnDeviceModel, [String])] = [
            (.baseEN, ["ja", "uk", "pl", "pt", "ar"]),
            (.smallEN, ["ja", "uk", "pl", "pt", "ar"]),
            (.parakeetUltra, ["ja", "ar"]),
            (.parakeetTDT06BV3, ["ja", "ar"]),
            (.cohereTranscribe2Nano, ["uk"]),
            (.cohereTranscribe2, ["uk"]),
            (.distilLargeV3Turbo, []),
            (.largeV3Turbo, []),
        ]
        for (model, expected) in scenarios {
            #expect(model.unsupportedSpokenLanguages(in: languages) == expected)
            #expect(model.unsupportedSpokenLanguages(in: []) == [])
        }
    }

    @Test("Factory selects the requested Parakeet weights and preserves the language hint")
    func factoryParakeetVariants() throws {
        let settings = makeSettings()
        for (model, variant) in [(OnDeviceModel.parakeetUltra, ParakeetEngine.Model.ultra), (.parakeetTDT06BV3, .v3)] {
            settings.model = model
            for (languages, expected) in [(["pl-PL"], "pl"), (["pl", "en"], nil)] {
                settings.spokenLanguages = languages
                let engine = try #require(ProviderFactory.makeOnDeviceEngine(settings) { _ in } as? ParakeetEngine)
                #expect(engine.model == variant)
                #expect(engine.configuredLanguage == expected)
            }
        }
    }

    @Test("Factory routes Cohere variants and only prompts with one supported language")
    func factoryCohereVariants() throws {
        let settings = makeSettings()
        let scenarios: [([String], CohereAsrConfig.Language?)] = [
            (["pl-PL"], .polish), (["en-US", "en-GB"], .english), (["ja"], .japanese),
            (["en", "pl"], nil), (["uk"], nil), ([], nil),
        ]
        for (model, variant) in [
            (OnDeviceModel.cohereTranscribe2Nano, CohereEngine.Model.transcribe2Nano),
            (.cohereTranscribe2, .transcribe2),
        ] {
            settings.model = model
            for (languages, expected) in scenarios {
                settings.spokenLanguages = languages
                let engine = try #require(ProviderFactory.makeOnDeviceEngine(settings) { _ in } as? CohereEngine)
                #expect(engine.model == variant)
                #expect(engine.configuredLanguage == expected)
            }
        }
    }

    @Test("No languages chosen yet recommends Parakeet")
    func recommendsParakeetByDefault() {
        #expect(OnDeviceModel.recommended(for: []) == expectedRecommendation)
    }

    @Test("Languages Parakeet actually covers still recommend Parakeet")
    func recommendsParakeetWhenCovered() {
        #expect(OnDeviceModel.recommended(for: ["pl", "en"]) == expectedRecommendation)
        #expect(OnDeviceModel.recommended(for: ["de"]) == expectedRecommendation)
        // Region-qualified codes match on the primary subtag, same as
        // SupportedLanguage.primaryCode elsewhere.
        #expect(OnDeviceModel.recommended(for: ["pt-BR"]) == expectedRecommendation)
    }

    @Test("A language outside Parakeet's coverage recommends Whisper instead")
    func recommendsWhisperWhenUncovered() {
        #expect(OnDeviceModel.recommended(for: ["ja"]) == .largeV3Turbo)
        #expect(OnDeviceModel.recommended(for: ["ar"]) == .largeV3Turbo)
        // Mixed: even one unsupported language should move the whole
        // recommendation to Whisper, since Parakeet can't cover all of them.
        #expect(OnDeviceModel.recommended(for: ["en", "hi"]) == .largeV3Turbo)
    }
}
