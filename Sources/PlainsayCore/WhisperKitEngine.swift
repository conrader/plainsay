import Foundation
// WhisperKit 1.1 predates Swift 6 sendability annotations. The entire
// instance is owned and used by this actor, so importing its declarations as
// pre-concurrency accurately describes the isolation boundary.
@preconcurrency import WhisperKit

/// On-device Whisper via WhisperKit (CoreML, Apple Neural Engine + GPU).
public actor WhisperKitEngine: TranscriptionEngine {
    public typealias LoadState = SpeechModelLoadState
    /// Matches WhisperKit's `TextDecoder` prompt cap (`(Constants.maxTokenContext / 2) - 1`).
    static let maxPromptTokens = 223

    private var kit: WhisperKit?
    private let model: OnDeviceModel
    private let spokenLanguages: [String]
    private let modelCache: URL?
    private var state: LoadState = .idle
    private let onStateChange: @Sendable (LoadState) -> Void
    private var activeTranscriptions = 0
    private var shutdownRequested = false
    private var activeLoadID: UUID?
    private var isDownloading = false

    /// - Parameters:
    ///   - spokenLanguages: Whisper codes (`["pl", "en"]`) the user actually
    ///     speaks, most-used first, or empty to auto-detect across every
    ///     language Whisper knows. Detection still runs first either way; a
    ///     non-empty list only triggers a forced retry when the detected
    ///     language falls outside it.
    ///   - onStateChange: progress reporting for the menu bar and settings UI.
    public init(
        model: OnDeviceModel = .largeV3Turbo,
        spokenLanguages: [String] = [],
        modelCache: URL? = nil,
        onStateChange: @escaping @Sendable (LoadState) -> Void = { _ in }
    ) {
        self.model = model
        self.spokenLanguages = spokenLanguages
        self.modelCache = modelCache
        self.onStateChange = onStateChange
    }

    public var loadState: LoadState { state }

    public var isReady: Bool {
        if case .ready = state { return true }
        return false
    }

    private func setState(_ new: LoadState) {
        state = new
        onStateChange(new)
    }

    private func reportDownloadProgress(_ progress: Double, loadID: UUID) {
        guard activeLoadID == loadID, isDownloading else { return }
        setState(.downloading(progress: LoadState.clampedProgress(progress)))
    }

    public func prepare() async throws {
        if kit != nil { return }
        guard !shutdownRequested else { throw CancellationError() }
        try Task.checkCancellation()

        guard let modelID = model.whisperKitModelID else {
            let message = Localization.coreFormat(
                "engine.notWhisperKitModel", fallback: "%@ is not a WhisperKit model.", model.displayName
            )
            setState(.failed(message))
            throw TranscriptionError.failed(message)
        }

        let loadID = UUID()
        activeLoadID = loadID
        isDownloading = true
        setState(.downloading(progress: 0))
        do {
            let modelFolder: URL
            if let modelCache {
                modelFolder = modelCache.appending(path: modelID)
                guard FileManager.default.fileExists(atPath: modelFolder.path) else {
                    throw TranscriptionError.failed("Missing cached Whisper model at \(modelFolder.path)")
                }
            } else {
                modelFolder = try await WhisperKit.download(
                    variant: modelID,
                    progressCallback: { [weak self] progress in
                        let fraction = progress.fractionCompleted
                        Task { [weak self] in
                            await self?.reportDownloadProgress(fraction, loadID: loadID)
                        }
                    }
                )
            }
            try Task.checkCancellation()
            guard activeLoadID == loadID else { throw CancellationError() }

            isDownloading = false
            setState(.loading(progress: nil))

            // Between the download and the load, because after the load is too
            // late: `WhisperKit(config)` compiles and runs this code. WhisperKit
            // itself never hashes a file it just fetched (#27).
            try ModelIntegrity.verifyOrDiscard(model: modelID, in: modelFolder)
            try Task.checkCancellation()
            guard !shutdownRequested, activeLoadID == loadID else { throw CancellationError() }

            let config = WhisperKitConfig(
                model: modelID,
                modelFolder: modelFolder.path,
                tokenizerFolder: modelCache?.appending(path: "whisper-large-v3-tokenizer"),
                verbose: false,
                logLevel: .error,
                prewarm: true,
                load: true,
                download: false
            )
            let loadedKit = try await WhisperKit(config)
            guard !Task.isCancelled, !shutdownRequested, activeLoadID == loadID else {
                await loadedKit.unloadModels()
                if activeLoadID == loadID {
                    activeLoadID = nil
                    setState(.idle)
                }
                throw CancellationError()
            }
            kit = loadedKit
            activeLoadID = nil
            setState(.ready)
        } catch let error where error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
            if activeLoadID == loadID {
                activeLoadID = nil
                isDownloading = false
                setState(.idle)
            }
            throw CancellationError()
        } catch {
            if activeLoadID == loadID {
                activeLoadID = nil
                isDownloading = false
                setState(.failed(error.localizedDescription))
            }
            throw TranscriptionError.failed(error.localizedDescription)
        }
    }

    public func shutdown() async {
        shutdownRequested = true
        activeLoadID = nil
        isDownloading = false
        guard activeTranscriptions == 0 else { return }
        await releaseKit()
    }

    private func finishTranscription() async {
        activeTranscriptions -= 1
        if activeTranscriptions == 0, shutdownRequested {
            await releaseKit()
        }
    }

    private func releaseKit() async {
        let kit = kit
        self.kit = nil
        if let kit {
            await kit.unloadModels()
        }
        setState(.idle)
    }

    public func transcribe(samples: [Float], prompt: String?) async throws -> String {
        guard !samples.isEmpty else { return "" }
        guard !shutdownRequested, kit != nil else {
            throw TranscriptionError.modelNotLoaded
        }

        activeTranscriptions += 1
        do {
            let input = DictationTuning.whisperAudio(samples)
            let prompt = DictationTuning.whisperPrompt(dictionaryPrompt: prompt)
            let text = try await Self.executeTranscribe(
                samples: samples,
                spokenLanguages: spokenLanguages,
                isEnglishOnly: model.isEnglishOnly
            ) { relaxed, forceLanguage in
                try await self.run(
                    samples: input,
                    prompt: prompt,
                    relaxed: relaxed,
                    forceLanguage: forceLanguage
                )
            }
            await finishTranscription()
            return text
        } catch {
            await finishTranscription()
            throw error
        }
    }

    static func executeTranscribe(
        isolation: isolated (any Actor)? = #isolation,
        samples: [Float],
        spokenLanguages: [String],
        isEnglishOnly: Bool,
        runPass: (_ relaxed: Bool, _ forceLanguage: String?) async throws -> (text: String, languages: [String])
    ) async throws -> String {
        var result = try await runPass(false, nil)
        var usedRelaxed = false

        if result.text.isEmpty, Self.hasSignal(samples, threshold: DictationTuning.whisperAudiblePeak) {
            // An empty result on audio that clearly contained speech is a
            // decoder suppression, not silence. Retrying with the silence
            // heuristics off costs a second in the rare failure case and
            // saves the dictation.
            Log.model.info("empty transcript despite audible input — retrying with silence detection off")
            usedRelaxed = true
            result = try await runPass(true, nil)
        }

        if !result.text.isEmpty,
           let forced = Self.languageToForce(
               detectedLanguages: result.languages,
               text: result.text,
               spokenLanguages: spokenLanguages,
               isEnglishOnly: isEnglishOnly
           ) {
            // Whisper auto-detection occasionally lands on a language the
            // user never speaks (a few misheard syllables read as Russian,
            // say). Retrying forced to a language they actually use is worth
            // the extra pass — silently keeping a wrong-language transcript
            // is worse. Keep `usedRelaxed` so an audible clip that required
            // relaxed decoding does not re-trigger silence suppression.
            let detectedSummary = result.languages.joined(separator: ",")
            Log.model.info("detected \(detectedSummary), outside spoken-languages list — retrying forced to \(forced)")
            try Task.checkCancellation()
            do {
                let retried = try await runPass(usedRelaxed, forced)
                try Task.checkCancellation()
                if !retried.text.isEmpty { return retried.text }
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                Log.model.warning("Forced-language retry failed; keeping the previous transcript: \(error, privacy: .private)")
            }
        }

        return result.text
    }

    /// The language to force-retry with, or nil if the result is acceptable.
    ///
    /// Two independent signals, because they fail in different ways. Whisper's
    /// own detected chunk languages catch a clip (or any chunk of a long clip)
    /// read wholesale as Russian. But it can also report the right language and
    /// still write the wrong one — a Polish word coming back as Czech, both of
    /// them Latin-script Slavic — and then the only evidence is in the text
    /// itself. English-only models always decode as `"en"` regardless of
    /// `forcedLanguage`, so retrying them would only duplicate the first pass.
    static func languageToForce(
        detectedLanguages: [String],
        text: String,
        spokenLanguages: [String],
        isEnglishOnly: Bool
    ) -> String? {
        guard !isEnglishOnly, let primary = spokenLanguages.first else { return nil }
        let allowed = Set(spokenLanguages.map(SupportedLanguage.primaryCode))
        let detected = detectedLanguages.isEmpty ? ["en"] : detectedLanguages
        if detected.contains(where: { !allowed.contains(SupportedLanguage.primaryCode($0)) }) {
            return primary
        }
        if LanguageEvidence.isOutsideSpokenLanguages(text, spokenLanguages: spokenLanguages) {
            return primary
        }
        return nil
    }

    /// Strips special tokens and caps the prompt from the front so WhisperKit's
    /// internal `.suffix(maxPromptLen)` trim cannot discard the prose lead-in
    /// or highest-priority profile vocabulary terms.
    static func boundedPromptTokens(
        _ tokens: [Int],
        specialTokenBegin: Int,
        maxTokens: Int = maxPromptTokens
    ) -> [Int] {
        guard maxTokens > 0 else { return [] }
        var filtered: [Int] = []
        filtered.reserveCapacity(min(tokens.count, maxTokens))
        for token in tokens where token < specialTokenBegin {
            filtered.append(token)
            if filtered.count == maxTokens { break }
        }
        return filtered
    }

    /// True when the audio is loud enough that a human would hear speech.
    static func hasSignal(_ samples: [Float], threshold: Float = DictationTuning.whisperAudiblePeak) -> Bool {
        var peak: Float = 0
        for sample in samples where abs(sample) > peak { peak = abs(sample) }
        return peak > threshold
    }

    private func run(
        samples: [Float],
        prompt: String?,
        relaxed: Bool,
        forceLanguage: String?
    ) async throws -> (text: String, languages: [String]) {
        guard let kit else { throw TranscriptionError.modelNotLoaded }

        var options = DictationTuning.whisperOptions(
            sampleCount: samples.count, relaxed: relaxed, forcedLanguage: forceLanguage, englishOnly: model.isEnglishOnly
        )

        if let prompt, let tokenizer = kit.tokenizer {
            // Special tokens in a prompt confuse the decoder; keep text only.
            let tokens = Self.boundedPromptTokens(
                tokenizer.encode(text: " " + prompt),
                specialTokenBegin: tokenizer.specialTokens.specialTokenBegin
            )
            if !tokens.isEmpty {
                options.promptTokens = tokens
            }
        }

        do {
            let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
            let joined = results.map(\.text).joined(separator: " ")
            let detected: [String]
            if let forceLanguage {
                detected = [forceLanguage]
            } else {
                let languages = results.map(\.language).filter { !$0.isEmpty }
                detected = languages.isEmpty ? ["en"] : languages
            }
            return (normalizeTranscript(joined), detected)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TranscriptionError.failed(error.localizedDescription)
        }
    }
}
