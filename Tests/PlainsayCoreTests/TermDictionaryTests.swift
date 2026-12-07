import Foundation
import Testing
@testable import PlainsayCore

@Suite("Vocabulary")
struct TermDictionaryTests {
    @Test("Blank and duplicate terms are dropped, first spelling wins")
    func normalization() {
        let dictionary = TermDictionary(terms: [
            "  Claude Code  ", "", "   ", "claude code", "WhisperKit",
        ])

        #expect(dictionary.normalizedTerms == ["Claude Code", "WhisperKit"])
    }

    @Test("An empty vocabulary produces no prompt at all")
    func emptyProducesNoPrompt() {
        #expect(TermDictionary().asrPrompt() == nil)
        #expect(TermDictionary(terms: ["  "]).cleanupHint() == nil)
    }

    @Test("The ASR prompt reads as prose, not a label the decoder can echo")
    func asrPromptShape() throws {
        // Not "Glossary: Anthropic, Gemini." — a colon-led label line is
        // exactly the shape of a speaker-label line in the subtitle data
        // Whisper trained on, and it was observed pasting a garbled version
        // of "Glossary" onto real dictations as a fake name/prefix.
        let prompt = try #require(TermDictionary(terms: ["Anthropic", "Gemini"]).asrPrompt())

        #expect(prompt == "This recording may mention Anthropic and Gemini.")
        #expect(!prompt.contains(":"))
    }

    @Test("Three or more terms join with a serial comma, not just 'and'")
    func asrPromptJoinsThreeOrMore() throws {
        let prompt = try #require(TermDictionary(terms: ["Anthropic", "Gemini", "OpenRouter"]).asrPrompt())

        #expect(prompt == "This recording may mention Anthropic, Gemini, and OpenRouter.")
    }

    @Test("A single term reads as a plain sentence")
    func asrPromptSingleTerm() throws {
        #expect(TermDictionary(terms: ["Plainsay"]).asrPrompt() == "This recording may mention Plainsay.")
    }

    @Test("The ASR prompt is capped so it cannot crowd out the audio context")
    func asrPromptIsTruncated() throws {
        let many = (0..<500).map { "Term\($0)" }
        let prompt = try #require(TermDictionary(terms: many).asrPrompt(maxCharacters: 100))

        #expect(prompt.count <= 140)
        #expect(prompt.contains("Term0, Term1"))
    }

    @Test("The cleanup hint lists every term")
    func cleanupHint() throws {
        let hint = try #require(TermDictionary(terms: ["Plainsay", "Whisper"]).cleanupHint())

        #expect(hint == "Plainsay, Whisper")
    }

    @Test("An empty dictionary or empty text leaves the transcript untouched")
    func correctionsNoOpWhenNothingToDo() {
        #expect(TermDictionary().applyCorrections(to: "hello there") == "hello there")
        #expect(TermDictionary(terms: ["Plainsay"]).applyCorrections(to: "") == "")
    }

    @Test("A correctly-spelled term gets re-cased to the dictionary's spelling")
    func correctionsFixCasing() {
        let dictionary = TermDictionary(terms: ["Plainsay"])

        #expect(dictionary.applyCorrections(to: "I love plainsay so much") == "I love Plainsay so much")
    }

    @Test("A one-word term the model split into two words gets merged back")
    func correctionsMergeSplitWord() {
        // Parakeet has no decoder prompt, so a made-up word like "Plainsay"
        // reliably comes out as two real words instead.
        let dictionary = TermDictionary(terms: ["Plainsay"])

        #expect(dictionary.applyCorrections(to: "I use plain say daily.") == "I use Plainsay daily.")
    }

    @Test("A multi-word term still merges across a wider window")
    func correctionsMergeMultiWordTerm() {
        let dictionary = TermDictionary(terms: ["Plainsay Cloud"])

        #expect(
            dictionary.applyCorrections(to: "I subscribed to plain say cloud yesterday")
                == "I subscribed to Plainsay Cloud yesterday"
        )
    }

    @Test("A close phonetic mishearing within tolerance is corrected")
    func correctionsFixCloseMishearing() {
        let dictionary = TermDictionary(terms: ["Anthropic"])

        #expect(dictionary.applyCorrections(to: "I asked Anthropik about it") == "I asked Anthropic about it")
    }

    @Test("An unrelated word is left alone rather than over-corrected")
    func correctionsDoNotOverfire() {
        let dictionary = TermDictionary(terms: ["Anthropic"])

        #expect(dictionary.applyCorrections(to: "I saw an octopus today") == "I saw an octopus today")
    }

    @Test("A short term only ever matches an exact fold, never fuzzily")
    func correctionsRequireExactMatchForShortTerms() {
        // "AI" is one edit away from "hi" — fuzzy-matching a two-letter term
        // would rewrite ordinary words throughout a transcript.
        let dictionary = TermDictionary(terms: ["AI"])

        #expect(dictionary.applyCorrections(to: "hi there") == "hi there")
    }

    @Test("A short term never swallows the ordinary words around it")
    func correctionsLeaveRealWordsAlone() {
        // The reverse of what this used to assert. "Vised" sits two edits
        // from both "revised" and "advised", and a two-edit budget on a
        // five-letter term rewrote those real words every time they were
        // spoken — silently, and with no way for the speaker to tell the
        // dictionary had done it. Biasing the decoder and giving the editing
        // model the term are the paths that can use context to tell the
        // difference; blind string distance cannot.
        let dictionary = TermDictionary(terms: ["Vised"])

        #expect(dictionary.applyCorrections(to: "I opened revised and typed a command") == "I opened revised and typed a command")
        #expect(dictionary.applyCorrections(to: "I opened advised and typed a command") == "I opened advised and typed a command")
        // The term itself is still normalised to the dictionary's spelling.
        #expect(dictionary.applyCorrections(to: "I opened vised today") == "I opened Vised today")
    }

    @Test("An exact match wins over a longer term that merely qualifies")
    func correctionsPreferTheClosestMatch() {
        // Scoring every candidate rather than taking the first acceptable
        // one: "Plainsay" is spelled correctly here, so a longer term that
        // happens to clear the threshold must not claim it.
        let dictionary = TermDictionary(terms: ["Plainsay Cloud", "Plainsay"])

        #expect(dictionary.applyCorrections(to: "I use Plainsay daily") == "I use Plainsay daily")
    }

    @Test("The more specific term still wins when the speaker said all of it")
    func correctionsPreferTheLongerTermOnATie() {
        let dictionary = TermDictionary(terms: ["Plainsay", "Plainsay Cloud"])

        #expect(
            dictionary.applyCorrections(to: "I subscribed to plain say cloud yesterday")
                == "I subscribed to Plainsay Cloud yesterday"
        )
    }

    @Test("A long term still tolerates a genuine mishearing")
    func correctionsStillFixLongerTerms() {
        let dictionary = TermDictionary(terms: ["OpenRouter", "WhisperKit"])

        #expect(dictionary.applyCorrections(to: "I used OpenRouterr today") == "I used OpenRouter today")
        #expect(dictionary.applyCorrections(to: "I used WisperKit today") == "I used WhisperKit today")
    }

    @Test("Length-difference pruning preserves exact and fuzzy edit-distance boundaries")
    func correctionsExactVsFuzzyAndLengthPruning() {
        // 5-char key: 0 edits allowed; 6-char key: 1 edit; 12-char key: 2 edits.
        let dictionary = TermDictionary(terms: ["Swift", "Quartz", "PlainsayCore"])

        // 5-char exact vs 1-edit
        #expect(dictionary.applyCorrections(to: "swift") == "Swift")
        #expect(dictionary.applyCorrections(to: "swiftt") == "swiftt")

        // 6-char: 1 insertion/deletion allowed, 2 rejected
        #expect(dictionary.applyCorrections(to: "Quart") == "Quartz")
        #expect(dictionary.applyCorrections(to: "Quartzz") == "Quartz")
        #expect(dictionary.applyCorrections(to: "Quartzzz") == "Quartzzz")

        // 12-char: 2-char length difference allowed, 3 rejected
        #expect(dictionary.applyCorrections(to: "PlainsayCo") == "PlainsayCore")
        #expect(dictionary.applyCorrections(to: "PlainsayCoreXX") == "PlainsayCore")
        #expect(dictionary.applyCorrections(to: "PlainsayCoreXXX") == "PlainsayCoreXXX")
    }

    @Test("Overlapping multi-word windows pick fewest edits first, then longest key")
    func correctionsOverlappingMultiWordWindows() {
        let dictionary = TermDictionary(terms: [
            "Plainsay",
            "Plainsay Cloud",
            "Plainsay Cloud Pro",
            "Cloud Sync",
        ])

        #expect(
            dictionary.applyCorrections(to: "We upgraded plain say cloud pro and cloud sync today.")
                == "We upgraded Plainsay Cloud Pro and Cloud Sync today."
        )
        #expect(
            dictionary.applyCorrections(to: "We use plain say cloud with Cloud Sync.")
                == "We use Plainsay Cloud with Cloud Sync."
        )
        #expect(
            dictionary.applyCorrections(to: "Only Plainsay ran.")
                == "Only Plainsay ran."
        )
    }

    @Test("Unicode diacritics and decomposed forms fold and match identically")
    func correctionsUnicodeAndDiacritics() {
        let dictionary = TermDictionary(terms: ["Zürich", "Crème Brûlée", "Café"])

        // Plain ASCII transcript matches diacritic term via foldedKey
        #expect(dictionary.applyCorrections(to: "Flight to zurich tonight") == "Flight to Zürich tonight")
        // Decomposed NFD input matches NFC dictionary entry
        let nfdCreme = "I ordered cre\u{0300}me bru\u{0302}le\u{0301}e for dessert"
        #expect(dictionary.applyCorrections(to: nfdCreme) == "I ordered Crème Brûlée for dessert")
        // Short 4-char diacritic term requires exact folded match (no fuzzy)
        #expect(dictionary.applyCorrections(to: "Meet at cafe") == "Meet at Café")
        #expect(dictionary.applyCorrections(to: "Meet at cafee") == "Meet at cafee")
    }

    @Test("Large term lists remain deterministic and preserve equal-length tie order")
    func correctionsLargeTermListDeterminism() {
        var terms = (0..<120).map { "ProjectAlpha\($0)" }
        terms.append(contentsOf: ["BetaOne", "BetaTwo", "OpenRouter Cloud", "OpenRouter"])
        let dictionary = TermDictionary(terms: terms)

        let input = "Testing project alpha42 with open router cloud, open router, and betatwo."
        let first = dictionary.applyCorrections(to: input)
        #expect(first == "Testing ProjectAlpha42 with OpenRouter Cloud, OpenRouter, and BetaTwo.")

        for _ in 0..<5 {
            #expect(dictionary.applyCorrections(to: input) == first)
        }

        // Equal-length, equal-distance tie: earliest candidate in normalizedTerms wins.
        let tieDictionary = TermDictionary(terms: ["AlphaOne", "AlphaAne"])
        #expect(tieDictionary.applyCorrections(to: "AlphaXne") == "AlphaOne")
    }

    @Test("Leading punctuation and quotes are preserved when a term opens the transcript")
    func correctionsPreserveLeadingPunctuation() {
        let dictionary = TermDictionary(terms: ["Plainsay", "Plainsay Cloud", "Anthropic", "WhisperKit"])

        #expect(dictionary.applyCorrections(to: "\"Plainsay\" is fast.") == "\"Plainsay\" is fast.")
        #expect(dictionary.applyCorrections(to: "\"plain say\" is fast.") == "\"Plainsay\" is fast.")
        #expect(dictionary.applyCorrections(to: "\"Plainsay Cloud\" works.") == "\"Plainsay Cloud\" works.")
        #expect(dictionary.applyCorrections(to: "(Anthropic) announced it.") == "(Anthropic) announced it.")
        #expect(dictionary.applyCorrections(to: "- WhisperKit") == "- WhisperKit")
    }

    @Test("Multi-word matching never bridges sentence, clause, or line boundaries")
    func correctionsRespectPunctuationBoundaries() {
        let dictionary = TermDictionary(terms: ["Plainsay", "Node.js", "O'Brien", "a.b.c"])

        // Must not merge across sentence/clause/line boundaries.
        #expect(dictionary.applyCorrections(to: "The text is plain. Say it again.") == "The text is plain. Say it again.")
        #expect(dictionary.applyCorrections(to: "It is plain, say, five minutes.") == "It is plain, say, five minutes.")
        #expect(dictionary.applyCorrections(to: "plain\nSay") == "plain\nSay")
        #expect(dictionary.applyCorrections(to: "plain (say)") == "plain (say)")

        // Still bridges horizontal whitespace and word-internal joiners.
        #expect(dictionary.applyCorrections(to: "Use plain-say daily.") == "Use Plainsay daily.")
        #expect(dictionary.applyCorrections(to: "Built with node.js and o'brien.") == "Built with Node.js and O'Brien.")
        #expect(dictionary.applyCorrections(to: "Check A.B.C now.") == "Check a.b.c now.")
    }
}

@Suite("Transcript normalization")
struct TranscriptNormalizationTests {
    @Test("Whisper's sound annotations are stripped")
    func stripsAnnotations() {
        #expect(normalizeTranscript("[BLANK_AUDIO]") == "")
        #expect(normalizeTranscript("(upbeat music)") == "")
        #expect(normalizeTranscript("♪ la la ♪") == "")
        #expect(normalizeTranscript("  [INAUDIBLE] hello there ") == "hello there")
    }

    @Test("Collapses the whitespace left behind by stripping")
    func collapsesWhitespace() {
        #expect(normalizeTranscript("hello   [noise]   world") == "hello world")
    }

    @Test("Real speech that looks like a hallucination is kept")
    func doesNotEatRealSpeech() {
        // Whisper hallucinates these on silence, but people also dictate them,
        // and losing a real dictation is the worse failure.
        #expect(normalizeTranscript("Thank you.") == "Thank you.")
        #expect(normalizeTranscript("you") == "you")
    }
}

@Suite("Signal detection")
struct SignalDetectionTests {
    @Test("Digital silence has no signal")
    func silenceHasNoSignal() {
        #expect(!WhisperKitEngine.hasSignal([Float](repeating: 0, count: 16_000)))
    }

    @Test("Quiet but audible speech counts as signal")
    func quietSpeechHasSignal() {
        // 0.11 peak is what a real close-mic dictation measured at, and it was
        // being dropped as silence before the retry existed.
        var samples = [Float](repeating: 0.001, count: 16_000)
        samples[8_000] = 0.1136
        #expect(WhisperKitEngine.hasSignal(samples))
    }

    @Test("Room tone alone does not count as signal")
    func roomToneIsNotSignal() {
        #expect(!WhisperKitEngine.hasSignal([Float](repeating: 0.005, count: 16_000)))
    }
}

@Suite("Default vocabulary")
@MainActor
struct DefaultVocabularyTests {
    @Test("A fresh install already knows its own name")
    func plainsayIsSeededByDefault() {
        // Whisper mishears made-up words, and "Plainsay" is one — seeded so
        // a new user's first dictation of the app's own name spells correctly
        // without them having to notice and add it themselves.
        let defaults = UserDefaults(suiteName: "plainsay.tests.\(UUID().uuidString)")!
        let settings = PlainsaySettings(defaults: defaults)

        #expect(settings.dictionary.normalizedTerms.contains("Plainsay"))
    }

    @Test("An existing dictionary, even an empty one, is never overwritten")
    func existingDictionaryIsRespected() {
        let defaults = UserDefaults(suiteName: "plainsay.tests.\(UUID().uuidString)")!
        // Simulate a returning user who already saved an empty dictionary —
        // decode() must not treat that key as absent and fall back to seeding.
        let first = PlainsaySettings(defaults: defaults)
        first.dictionary = TermDictionary(terms: [])

        let second = PlainsaySettings(defaults: defaults)
        #expect(second.dictionary.normalizedTerms.isEmpty)
    }
}
