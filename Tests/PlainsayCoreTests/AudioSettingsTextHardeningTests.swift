import AVFoundation
import Foundation
import Testing
@testable import PlainsayCore

@Suite("Audio, settings, and text hardening", .serialized)
struct AudioSettingsTextHardeningTests {
    // MARK: - AudioSampleSink

    @Test("AudioSampleSink safely clamps non-finite, negative, and overflowing capacities")
    func sinkCapacitySanitization() {
        let invalidConfigs: [(Double, Double)] = [
            (.nan, 16_000),
            (10, .nan),
            (.infinity, 16_000),
            (10, .infinity),
            (-.infinity, 16_000),
            (-5, -16_000),
            (-1, 16_000),
            (1, -16_000),
            (1e300, 16_000),
        ]
        for (seconds, rate) in invalidConfigs {
            let sink = AudioSampleSink(seconds: seconds, sampleRate: rate)
            #expect(sink.capacity == 0)
            #expect(sink.isAtCapacity)
            #expect(sink.drain().isEmpty)
        }
    }

    @Test("AudioSampleSink keeps level and normalizedLevel finite when input contains NaN or Infinity")
    func sinkNonFiniteSamplesProduceZeroLevel() {
        for dirty in [[Float.nan, 0.2], [Float.infinity, 0.2], [-Float.infinity, 0.2]] {
            let sink = AudioSampleSink(seconds: 1, sampleRate: 100)
            dirty.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }
            #expect(sink.count == dirty.count)
            #expect(sink.level == 0)
            #expect(sink.normalizedLevel == 0)
            #expect(sink.level.isFinite)
            #expect(sink.normalizedLevel.isFinite)
        }
    }

    // MARK: - AudioTapProcessor

    @Test("AudioTapProcessor drains oversized downsampling and upsampling buffers without dropping samples")
    func tapProcessorDrainsOversizedBuffers() throws {
        let targetFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: whisperSampleRate,
            channels: 1,
            interleaved: false
        ))

        // 1. Oversized downsampling: 48kHz -> 16kHz with small maxInputFrames=512
        // (outputBuffer capacity = 1536), feeding 32,768 input frames (~10,922 output frames).
        let format48k = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let downSink = AudioSampleSink(seconds: 5, sampleRate: whisperSampleRate)
        let downProcessor = try #require(AudioTapProcessor(
            inputFormat: format48k,
            targetFormat: targetFormat,
            sink: downSink,
            maxInputFrames: 512
        ))
        let big48k = try #require(AVAudioPCMBuffer(pcmFormat: format48k, frameCapacity: 32_768))
        big48k.frameLength = 32_768
        if let channel = big48k.floatChannelData?[0] {
            for i in 0..<Int(big48k.frameLength) {
                channel[i] = sin(2 * .pi * 440 * Float(i) / 48_000) * 0.5
            }
        }
        downProcessor.process(big48k)
        // Before looping, output was truncated at a single frameCapacity (1536 frames).
        #expect(downSink.count > 1_536 * 4)
        // Flushing at stop drains the final resampler tail without losing samples.
        downProcessor.finish()
        let expectedDown = Int((32_768.0 * 16_000.0) / 48_000.0)
        #expect(abs(downSink.count - expectedDown) <= 256)

        // 2. Oversized upsampling: 8kHz -> 16kHz with maxInputFrames=512
        // (outputBuffer capacity = 2048), feeding 8,192 input frames (~16,384 output frames).
        let format8k = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 8_000,
            channels: 1,
            interleaved: false
        ))
        let upSink = AudioSampleSink(seconds: 5, sampleRate: whisperSampleRate)
        let upProcessor = try #require(AudioTapProcessor(
            inputFormat: format8k,
            targetFormat: targetFormat,
            sink: upSink,
            maxInputFrames: 512
        ))
        let big8k = try #require(AVAudioPCMBuffer(pcmFormat: format8k, frameCapacity: 8_192))
        big8k.frameLength = 8_192
        if let channel = big8k.floatChannelData?[0] {
            for i in 0..<Int(big8k.frameLength) {
                channel[i] = sin(2 * .pi * 440 * Float(i) / 8_000) * 0.5
            }
        }
        upProcessor.process(big8k)
        #expect(upSink.count > 2_048 * 4)

        // 3. Zero-frame input buffer is safely ignored before finishing.
        let empty = try #require(AVAudioPCMBuffer(pcmFormat: format8k, frameCapacity: 64))
        empty.frameLength = 0
        let countBeforeEmpty = upSink.count
        upProcessor.process(empty)
        #expect(upSink.count == countBeforeEmpty)

        upProcessor.finish()
        let expectedUp = 16_384
        #expect(abs(upSink.count - expectedUp) <= 256)
    }

    @Test("AudioTapProcessor rejects overflowing frame capacities instead of trapping")
    func tapProcessorRejectsOverflowingCapacity() throws {
        let format8k = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 8_000,
            channels: 1,
            interleaved: false
        ))
        let targetFormat = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: whisperSampleRate,
            channels: 1,
            interleaved: false
        ))
        let sink = AudioSampleSink(seconds: 1, sampleRate: whisperSampleRate)
        let processor = AudioTapProcessor(
            inputFormat: format8k,
            targetFormat: targetFormat,
            sink: sink,
            maxInputFrames: AVAudioFrameCount.max
        )
        #expect(processor == nil)
    }

    // MARK: - PlainsaySettings & PolishingReadiness

    @Test("Whitespace-only API keys are treated as missing across settings, readiness, and ProviderFactory")
    @MainActor
    func whitespaceAPIKeysAreMissingEverywhere() {
        let defaults = UserDefaults(suiteName: "plainsay.hardening.keys.\(UUID().uuidString)")!
        let settings = PlainsaySettings(defaults: defaults)
        settings.cleanupEnabled = true
        settings.cleanupProvider = .gemini
        settings.cleanupKeyLookup = { _ in "   \n\t " }

        #expect(!settings.hasAPIKey(for: .gemini))
        #expect(!settings.hasGeminiKey)
        #expect(!settings.cleanupIsConfigured)
        #expect(ProviderFactory.polishingReadiness(settings) == .missingKey(.gemini))
        #expect(ProviderFactory.makeCleaner(settings) is NoCleanup)

        // Setting a real padded key succeeds everywhere.
        settings.cleanupKeyLookup = { _ in "  real-key\n" }
        settings.refreshCredentialPresence()
        #expect(settings.hasAPIKey(for: .gemini))
        #expect(settings.hasGeminiKey)
        #expect(settings.cleanupIsConfigured)
        #expect(ProviderFactory.polishingReadiness(settings) == .ready)
        #expect(ProviderFactory.makeCleaner(settings) is GeminiCleanupService)
    }

    @Test("Blank translation targets do not clobber lastTranslationTarget or persist as active")
    @MainActor
    func blankTranslationTargetsNormalized() {
        let suite = "plainsay.hardening.translate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = PlainsaySettings(defaults: defaults)

        settings.translationTargetLanguage = "de"
        #expect(settings.lastTranslationTarget == "de")

        settings.translationTargetLanguage = "   \n "
        #expect(settings.translationTargetLanguage == nil)
        #expect(settings.lastTranslationTarget == "de")

        let reloaded = PlainsaySettings(defaults: defaults)
        #expect(reloaded.translationTargetLanguage == nil)
        #expect(reloaded.lastTranslationTarget == "de")

        // Corrupted empty defaults fall back cleanly.
        defaults.set("   ", forKey: "translationTargetLanguage")
        defaults.set("   ", forKey: "lastTranslationTarget")
        let fromCorrupt = PlainsaySettings(defaults: defaults)
        #expect(fromCorrupt.translationTargetLanguage == nil)
        #expect(fromCorrupt.lastTranslationTarget == "en")
    }

    // MARK: - CleanupPrompt

    @Test("Translation prompt always uses canonical English language names regardless of UI locale")
    @MainActor
    func translationPromptUsesCanonicalEnglishNames() {
        Localization.setOverride("pl")
        defer { Localization.setOverride(nil) }

        let germanPrompt = CleanupPrompt.systemInstruction(
            dictionaryHint: nil,
            style: CleanupStyle(translateTo: "de")
        )
        #expect(germanPrompt.contains("Translate the result into German."))
        #expect(!germanPrompt.lowercased().contains("niemiecki"))

        let polishPrompt = CleanupPrompt.systemInstruction(
            dictionaryHint: nil,
            style: CleanupStyle(translateTo: "pl-PL")
        )
        #expect(polishPrompt.contains("Translate the result into Polish."))
        #expect(!polishPrompt.lowercased().contains("polski"))
    }

    @Test("Whitespace-only translateTo and dictionaryHint are ignored cleanly")
    func cleanupPromptIgnoresBlankTargetsAndHints() {
        let prompt = CleanupPrompt.systemInstruction(
            dictionaryHint: "   \n ",
            style: CleanupStyle(translateTo: "   ")
        )
        #expect(prompt.contains("translate, or editorialize"))
        #expect(!prompt.contains("Translate the result into"))
        #expect(!prompt.contains("The speaker uses these terms"))
    }

    // MARK: - GeminiCleanupService

    @Test("GeminiCleanupService rejects extra URL-breaking characters in model names")
    func geminiRejectsExtraMalformedModelNames() async {
        for badModel in ["gemini:evil", "gemini%2Fother", #"gemini\bad"#, "gemini\u{00}null"] {
            let service = GeminiCleanupService(
                apiKey: "test-key",
                model: badModel,
                session: MockURLProtocol.session()
            )
            await #expect(throws: CleanupError.invalidEndpoint(badModel)) {
                try await service.clean("hello", dictionary: TermDictionary(), style: .plain)
            }
        }
    }

    @Test("GeminiCleanupService allocates sufficient maxOutputTokens, clamps huge inputs, and trims API keys")
    func geminiAllocatesSufficientMaxOutputTokens() async throws {
        MockURLProtocol.respond(host: geminiHost, json: """
        {"candidates":[{"content":{"parts":[{"text":"ok"}]}}]}
        """)
        MockURLProtocol.reset(host: geminiHost)

        let longInput = String(repeating: "zażółć gęślą jaźń ", count: 250) // > 4000 chars
        let service = GeminiCleanupService(apiKey: "  test-key\n", session: MockURLProtocol.session())
        _ = try await service.clean(longInput, dictionary: TermDictionary(), style: .plain)

        let req = try #require(MockURLProtocol.lastRequest(for: geminiHost))
        #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "test-key")

        let body = try #require(MockURLProtocol.lastBody(for: geminiHost))
        let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let config = try #require(root["generationConfig"] as? [String: Any])
        let maxTokens = try #require(config["maxOutputTokens"] as? Int)
        let trimmedCount = longInput.trimmingCharacters(in: .whitespacesAndNewlines).count
        #expect(maxTokens >= trimmedCount)
        #expect(maxTokens <= GeminiCleanupService.maxOutputTokensCeiling)

        // Very long inputs clamp cleanly to the safe model output ceiling instead of risking HTTP 400.
        MockURLProtocol.reset(host: geminiHost)
        let hugeInput = String(repeating: "a", count: 50_000)
        _ = try await service.clean(hugeInput, dictionary: TermDictionary(), style: .plain)
        let hugeBody = try #require(MockURLProtocol.lastBody(for: geminiHost))
        let hugeRoot = try #require(try JSONSerialization.jsonObject(with: hugeBody) as? [String: Any])
        let hugeConfig = try #require(hugeRoot["generationConfig"] as? [String: Any])
        #expect((hugeConfig["maxOutputTokens"] as? Int) == GeminiCleanupService.maxOutputTokensCeiling)
    }

    // MARK: - VoiceEditDiff & StructuredDetails

    @Test("VoiceEditDiff keeps NFD diacritics and multi-scalar emoji intact without false diffs")
    func voiceEditDiffPreservesGraphemeClusters() {
        let nfdPolish = "Czes\u{0301}c\u{0301}"
        let nfcPolish = "Cześć"
        #expect(VoiceEditDiff.tokens(nfdPolish) == [nfdPolish])

        // Canonically equivalent NFD vs NFC text should show no changes.
        let normalizedDiff = VoiceEditDiff(original: nfdPolish, replacement: nfcPolish)
        #expect(!normalizedDiff.before.contains { $0.changed })
        #expect(!normalizedDiff.after.contains { $0.changed })

        // Flags, skin-tone modifiers, variation selectors, ZWJ families, and keycaps stay intact.
        let emojiSample = "Hi 🇵🇱 👋🏽 ❤️ 👨‍👩‍👧‍👦 1️⃣!"
        let tokens = VoiceEditDiff.tokens(emojiSample)
        #expect(tokens == ["Hi", " ", "🇵🇱", " ", "👋🏽", " ", "❤️", " ", "👨‍👩‍👧‍👦", " ", "1️⃣", "!"])
        #expect(tokens.joined() == emojiSample)
    }

    @Test("StructuredDetails strips enclosing parentheses, quotes, and colons from URLs while keeping balanced Wikipedia parens")
    func structuredDetailsTrimsEnclosingURLPunctuation() {
        let text = """
        See (https://plainsay.app/docs), "https://plainsay.app/about", \
        https://plainsay.app/home: details, and \
        (https://en.wikipedia.org/wiki/Swift_(programming_language)).
        """
        let ns = text as NSString
        let spans = StructuredDetails.spans(in: text)
        #expect(spans.map(\.kind) == [.url, .url, .url, .url])
        #expect(spans.map(\.value) == [
            "https://plainsay.app/docs",
            "https://plainsay.app/about",
            "https://plainsay.app/home",
            "https://en.wikipedia.org/wiki/Swift_(programming_language)",
        ])
        for span in spans {
            #expect(ns.substring(with: span.range) == span.value)
        }

        // Wrapping or unwrapping a URL in parentheses does not trigger a false VoiceEditReview alert.
        let review = VoiceEditReview(
            original: "Visit https://plainsay.app/docs for details.",
            replacement: "Visit (https://plainsay.app/docs) for details."
        )
        #expect(!review.needsAttention)
    }

    // MARK: - DictionaryProposals

    @Test("Alphanumeric identifiers in transcripts are rejected as whole tokens, not split into fake words")
    func dictionaryProposerRejectsAlphanumericIdentifiersInText() {
        func record(_ text: String) -> TranscriptRecord {
            TranscriptRecord(text: text, rawText: text, outcome: .inserted, durationSeconds: 4, targetApp: nil)
        }

        let history = [
            record("We upgraded to Sonoma14 and tested GPT4Turbo today."),
            record("Does Sonoma14 work well with GPT4Turbo?"),
        ]
        #expect(DictionaryProposer.propose(from: history).isEmpty)
    }

    @Test("DictionaryProposer folds Polish ł/Ł, curly apostrophes, and hyphen variants consistently")
    func dictionaryProposerPolishFoldingAndCurlyApostrophes() {
        func record(_ text: String) -> TranscriptRecord {
            TranscriptRecord(text: text, rawText: text, outcome: .inserted, durationSeconds: 4, targetApp: nil)
        }

        // Existing Polish term with ł suppresses unaccented variant.
        let wroclawHistory = [
            record("Meeting in Wroclaw tomorrow."),
            record("Flying to Wroclaw tonight."),
        ]
        #expect(DictionaryProposer.propose(
            from: wroclawHistory,
            existing: TermDictionary(terms: ["Wrocław"])
        ).isEmpty)

        // Mixed ł/l variants across dictations combine into a single proposal.
        let mixedPolish = [
            record("Meeting in Wrocław tomorrow."),
            record("Flying to Wroclaw tonight."),
        ]
        let polishProposals = DictionaryProposer.propose(from: mixedPolish)
        #expect(polishProposals.map(\.term) == ["Wrocław"])
        #expect(polishProposals.first?.occurrences == 2)

        // Curly apostrophes in names and single-quoted terms work identically to ASCII apostrophes.
        let curlyHistory = [
            record("Ask ‘OpenRouter’ and O’Brien about it."),
            record("Tell O’Brien that OpenRouter responded."),
        ]
        #expect(Set(DictionaryProposer.propose(from: curlyHistory).map(\.term)) == ["OpenRouter", "O’Brien"])
    }

    // MARK: - RememberCorrectionOffer

    @Test("RememberCorrectionOffer suppresses redundant offers for an already-enabled identical rule")
    func rememberCorrectionOfferSuppressesDuplicateEnabledRule() {
        let enabledRule = ReplacementRule(from: "jason", to: "JSON", isEnabled: true)
        let enabledSet = ReplacementRuleSet(rules: [enabledRule])
        let command = DictationCorrectionCommand.replace("jason", "JSON")

        // Already enabled with identical target: do not nag again.
        #expect(RememberCorrectionOffer.make(
            command: command,
            matched: "Jason",
            applied: true,
            isUndo: false,
            rules: enabledSet,
            vocabulary: []
        ) == nil)

        // Same rule but disabled: still offer so the user can re-enable it.
        let disabledSet = ReplacementRuleSet(rules: [ReplacementRule(from: "jason", to: "JSON", isEnabled: false)])
        #expect(RememberCorrectionOffer.make(
            command: command,
            matched: "jason",
            applied: true,
            isUndo: false,
            rules: disabledSet,
            vocabulary: []
        ) == .remember(from: "jason", to: "JSON", warning: nil))

        // Enabled rule with a different target: still offer to update it.
        let differentTargetSet = ReplacementRuleSet(rules: [ReplacementRule(from: "jason", to: "Jason", isEnabled: true)])
        #expect(RememberCorrectionOffer.make(
            command: command,
            matched: "jason",
            applied: true,
            isUndo: false,
            rules: differentTargetSet,
            vocabulary: []
        ) == .remember(from: "jason", to: "JSON", warning: nil))
    }
}
