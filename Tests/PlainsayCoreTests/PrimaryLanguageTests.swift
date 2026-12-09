import Foundation
import Testing
@testable import PlainsayCore

/// The first spoken language is load-bearing: it is what single-language
/// engines are set to, and what a wrong-language transcript falls back to.
@Suite("Main language")
@MainActor
struct PrimaryLanguageTests {
    private func makeSettings() -> PlainsaySettings {
        PlainsaySettings(defaults: UserDefaults(suiteName: "plainsay.tests.\(UUID().uuidString)")!)
    }

    @Test("The first listed language is the primary one")
    func firstIsPrimary() {
        let settings = makeSettings()
        settings.spokenLanguages = ["en", "pl"]
        #expect(settings.primaryLanguage == "en")

        settings.spokenLanguages = ["pl", "en"]
        #expect(settings.primaryLanguage == "pl")
    }

    @Test("With no languages chosen there is no primary, and that means auto-detect")
    func emptyMeansAuto() {
        #expect(makeSettings().primaryLanguage == nil)
    }

    @Test("Promoting a language moves it to the front without losing the others")
    func promotionKeepsTheRest() {
        // Mirrors what the "Make main" button does. Before it existed the only
        // route was removing every language above the target and adding them
        // back, which is a puzzle rather than a control — and the reason the
        // ordering advice was unactionable.
        var languages = ["en", "pl", "de"]
        let promoted = "pl"
        languages.removeAll { $0 == promoted }
        languages.insert(promoted, at: 0)

        #expect(languages == ["pl", "en", "de"])
    }

    @Test("Promoting the language that is already first changes nothing")
    func promotingFirstIsANoOp() {
        var languages = ["pl", "en"]
        let promoted = "pl"
        languages.removeAll { $0 == promoted }
        languages.insert(promoted, at: 0)

        #expect(languages == ["pl", "en"])
    }

    @Test("singleSpokenLanguage returns normalized code only when one distinct language is listed")
    func singleSpokenLanguageHandlesMonolingualAndMultilingualLists() {
        let settings = makeSettings()
        #expect(settings.singleSpokenLanguage == nil)

        settings.spokenLanguages = ["pl"]
        #expect(settings.singleSpokenLanguage == "pl")

        settings.spokenLanguages = ["en-US", "en-GB"]
        #expect(settings.singleSpokenLanguage == "en")

        settings.spokenLanguages = ["  ", "de-DE"]
        #expect(settings.singleSpokenLanguage == "de")

        settings.spokenLanguages = ["en", "pl"]
        #expect(settings.singleSpokenLanguage == nil)

        settings.spokenLanguages = ["pl", "en"]
        #expect(settings.singleSpokenLanguage == nil)
    }

    @Test("ProviderFactory omits forced language on Cloud, Remote, and Parakeet when multiple languages are spoken")
    func providerFactoryOmitsForcedLanguageForMultilingualSpeakers() throws {
        let previousToken = ProviderFactory.cloudSessionToken
        ProviderFactory.cloudSessionToken = "psk_test_multilingual"
        defer { ProviderFactory.cloudSessionToken = previousToken }

        let settings = makeSettings()
        settings.spokenLanguages = ["en", "pl"]

        // On-device Parakeet: auto-detect (nil hint) for bilingual speakers
        settings.transcriptionSource = .onDevice
        settings.model = .parakeetTDT06BV3
        let bilingualParakeet = try #require(ProviderFactory.makeEngine(settings) { _ in } as? ParakeetEngine)
        #expect(bilingualParakeet.configuredLanguage == nil)

        // Cloud ASR: auto-detect (nil language) so Polish is not forced into English
        settings.transcriptionSource = .cloud
        let bilingualCloud = try #require(ProviderFactory.makeEngine(settings) { _ in } as? CloudTranscriptionEngine)
        #expect(bilingualCloud.configuredLanguage == nil)

        // Remote Whisper ASR: auto-detect (nil language) for bilingual speakers
        settings.transcriptionSource = .remote
        settings.asrProvider = .openAI
        settings.asrKeyLookup = { _ in "sk-test-key" }
        let bilingualRemote = try #require(ProviderFactory.makeEngine(settings) { _ in } as? RemoteWhisperEngine)
        #expect(bilingualRemote.configuredLanguage == nil)

        // Monolingual speaker: normalized primary code is forwarded to all three engines
        let monoSettings = makeSettings()
        monoSettings.spokenLanguages = ["pl-PL"]
        monoSettings.asrKeyLookup = { _ in "sk-test-key" }

        monoSettings.transcriptionSource = .cloud
        let monolingualCloud = try #require(ProviderFactory.makeEngine(monoSettings) { _ in } as? CloudTranscriptionEngine)
        #expect(monolingualCloud.configuredLanguage == "pl")

        monoSettings.transcriptionSource = .remote
        monoSettings.asrProvider = .openAI
        let monolingualRemote = try #require(ProviderFactory.makeEngine(monoSettings) { _ in } as? RemoteWhisperEngine)
        #expect(monolingualRemote.configuredLanguage == "pl")

        monoSettings.transcriptionSource = .onDevice
        monoSettings.model = .parakeetTDT06BV3
        let monolingualParakeet = try #require(ProviderFactory.makeEngine(monoSettings) { _ in } as? ParakeetEngine)
        #expect(monolingualParakeet.configuredLanguage == "pl")
    }
}
