import FluidAudio
import Foundation

/// On-device Parakeet Ultra and TDT 0.6B v3 through FluidAudio and Core ML.
///
/// Plainsay already captures exactly the input this model expects: mono
/// Float32 PCM at 16 kHz. The manager stays resident between dictations, while
/// decoder state is deliberately fresh for every utterance so one dictation
/// cannot leak linguistic context into the next.
public actor ParakeetEngine: TranscriptionEngine {
    public typealias LoadState = SpeechModelLoadState

    public enum Model: Sendable {
        case ultra
        case v3

        var deviceModel: OnDeviceModel { self == .ultra ? .parakeetUltra : .parakeetTDT06BV3 }
        var version: AsrModelVersion { self == .ultra ? .ultra : .v3 }
        var repo: Repo { self == .ultra ? .parakeetUltra : .parakeetV3 }
    }

    private var manager: AsrManager?
    nonisolated let model: Model
    nonisolated let configuredLanguage: String?
    private let modelCache: URL?
    /// Every language the speaker listed, not just the primary. The hint
    /// below can only carry one, but judging whether a transcript came out
    /// in a language they never speak needs the whole set — otherwise a
    /// Polish word from someone whose list starts with English reads as
    /// foreign when it is exactly what they said.
    private let spokenLanguages: [String]
    private let usesPolishEnglishProfile: Bool
    private var state: LoadState = .idle
    private let onStateChange: @Sendable (LoadState) -> Void
    private var activeTranscriptions = 0
    private var shutdownRequested = false
    private var activeLoadID: UUID?
    private var preparation: Task<Void, Error>?
    private var acceptsFluidProgress = false
    private var progressPresentation = ProgressPresentation()

    public init(
        model: Model = .v3,
        language: String? = nil,
        spokenLanguages: [String] = [],
        modelCache: URL? = nil,
        onStateChange: @escaping @Sendable (LoadState) -> Void = { _ in }
    ) {
        self.model = model
        self.configuredLanguage = language
        self.modelCache = modelCache
        let languages = spokenLanguages.isEmpty ? [language].compactMap { $0 } : spokenLanguages
        self.spokenLanguages = languages
        self.usesPolishEnglishProfile = DictationTuning.usesPolishEnglishProfile(languages)
        self.onStateChange = onStateChange
    }

    public var loadState: LoadState { state }

    public var isReady: Bool {
        if case .ready = state { return true }
        return false
    }

    private func setState(_ newState: LoadState) {
        state = newState
        onStateChange(newState)
    }

    /// ModelHub reserves the first half of its progress range for downloads.
    /// Callbacks arrive asynchronously, so ignore fractions below the high-water mark.
    struct ProgressPresentation: Sendable {
        private var highestDownload = 0.0
        private(set) var hasBegunLoading = false

        mutating func state(
            fractionCompleted: Double,
            isCompiling: Bool
        ) -> LoadState? {
            guard !hasBegunLoading else { return nil }
            if isCompiling {
                hasBegunLoading = true
                return .loading(progress: nil)
            }
            let progress = LoadState.clampedProgress(fractionCompleted * 2)
            guard progress > highestDownload else { return nil }
            highestDownload = progress
            return .downloading(progress: progress)
        }
    }

    private func receiveFluidProgress(
        fractionCompleted: Double,
        isCompiling: Bool,
        loadID: UUID
    ) {
        guard activeLoadID == loadID, acceptsFluidProgress else { return }
        guard let state = progressPresentation.state(
            fractionCompleted: fractionCompleted,
            isCompiling: isCompiling
        ) else { return }
        setState(state)
    }

    public func prepare() async throws {
        guard !shutdownRequested else { throw CancellationError() }
        try Task.checkCancellation()
        if manager != nil { return }
        if let preparation {
            try await preparation.value
            try Task.checkCancellation()
            return
        }

        let task = Task { try await load() }
        preparation = task
        defer { preparation = nil }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
    }

    private func load() async throws {
        try Task.checkCancellation()
        #if !arch(arm64)
        let message = Localization.coreString(
            "engine.parakeetNeedsAppleSilicon", fallback: "NVIDIA Parakeet requires a Mac with Apple silicon."
        )
        setState(.failed(message))
        throw TranscriptionError.failed(message)
        #else
        let loadID = UUID()
        activeLoadID = loadID
        acceptsFluidProgress = true
        progressPresentation = ProgressPresentation()
        setState(.downloading(progress: 0))

        do {
            let repo = model.repo
            let modelDirectory = Self.modelDirectory(for: model, cacheRoot: modelCache)
            if modelCache != nil {
                guard FileManager.default.fileExists(atPath: modelDirectory.path) else {
                    throw TranscriptionError.failed("Missing cached Parakeet model at \(modelDirectory.path)")
                }
            } else {
                try await FluidSpeechModelCache.downloadIfNeeded(
                    model: model.deviceModel, repo: repo, directory: modelDirectory,
                    progressHandler: { [weak self] progress in
                        let fraction = progress.fractionCompleted
                        let isCompiling: Bool
                        if case .compiling = progress.phase { isCompiling = true } else { isCompiling = false }
                        Task { [weak self] in
                            await self?.receiveFluidProgress(
                                fractionCompleted: fraction,
                                isCompiling: isCompiling,
                                loadID: loadID
                            )
                        }
                    }
                )
            }
            try Task.checkCancellation()
            guard activeLoadID == loadID else { throw CancellationError() }

            // Download is complete; ignore any delayed FluidAudio download
            // callbacks and transition to `.loading` before integrity hashing
            // and Core ML compilation (`AsrModels.load`). Otherwise the UI
            // stays in `.downloading` throughout compilation and the download
            // watchdog can falsely report a stalled download.
            acceptsFluidProgress = false
            setState(.loading(progress: nil))

            try ModelIntegrity.verifyOrDiscard(
                model: model.deviceModel.rawValue,
                in: modelDirectory,
                requireAllPins: model == .ultra
            )
            try Task.checkCancellation()
            guard !shutdownRequested, activeLoadID == loadID else { throw CancellationError() }

            // The local loader never downloads during a recovery attempt.
            // These variants have no auxiliary CTC head to load.
            guard !FileManager.default.fileExists(
                atPath: modelDirectory.appending(path: ModelNames.ASR.ctcHeadFile).path
            ) else {
                try FileManager.default.removeItem(at: modelDirectory)
                throw ModelIntegrityError.verificationFailed(
                    model: model.deviceModel.rawValue, problems: ["unexpected CTC head"]
                )
            }
            let models = try AsrModels.loadLocal(from: modelDirectory, version: model.version)
            try Task.checkCancellation()
            guard activeLoadID == loadID else { throw CancellationError() }

            // FluidAudio recommends disabling mel-context carry-over for v3
            // multilingual recordings longer than a single model window. It
            // prevents later Polish chunks drifting toward English.
            let manager = AsrManager(
                config: DictationTuning.parakeetConfig(usesPolishEnglishProfile: usesPolishEnglishProfile)
            )
            try await manager.loadModels(models)

            // Model selection may have changed while FluidAudio was compiling
            // on the Neural Engine. Do not resurrect a superseded engine.
            guard !Task.isCancelled, !shutdownRequested, activeLoadID == loadID else {
                await manager.cleanup()
                if activeLoadID == loadID {
                    activeLoadID = nil
                    setState(.idle)
                }
                throw CancellationError()
            }
            self.manager = manager
            activeLoadID = nil
            setState(.ready)
        } catch let error where error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
            if activeLoadID == loadID {
                activeLoadID = nil
                acceptsFluidProgress = false
                setState(.idle)
            }
            throw CancellationError()
        } catch {
            if activeLoadID == loadID {
                activeLoadID = nil
                acceptsFluidProgress = false
                setState(.failed(error.localizedDescription))
            }
            throw TranscriptionError.failed(error.localizedDescription)
        }
        #endif
    }

    public func transcribe(samples: [Float], prompt: String?) async throws -> String {
        guard !samples.isEmpty else { return "" }
        guard !shutdownRequested, let manager else {
            throw TranscriptionError.modelNotLoaded
        }

        activeTranscriptions += 1

        do {
            let decoderLayers = await manager.decoderLayerCount
            var decoderState = try TdtDecoderState(decoderLayers: decoderLayers)
            let input = usesPolishEnglishProfile ? DictationTuning.parakeetAudio(samples) : samples
            let result = try await manager.transcribe(
                input,
                decoderState: &decoderState,
                language: Self.languageHint(from: configuredLanguage)
            )

            // Parakeet has no prompt input. The same vocabulary still reaches
            // Plainsay's cleanup stage, which repairs uncommon spellings.
            _ = prompt
            let transcript = normalizeTranscript(result.text)

            // Parakeet cannot be forced to a language and reports no detected
            // one, so unlike Whisper there is no retry to make here. Logging it
            // is what turns "it sometimes comes out Czech" from an anecdote
            // into something that can be counted — and the language hint is no
            // help: FluidAudio's filter partitions by Unicode script only, so
            // for two Latin-script languages it rules out nothing.
            if LanguageEvidence.isOutsideSpokenLanguages(transcript, spokenLanguages: spokenLanguages) {
                let evidence = LanguageEvidence.languages(in: transcript).sorted().joined(separator: ",")
                let spoken = spokenLanguages.joined(separator: ",")
                Log.model.error(
                    "transcript shows letters exclusive to \(evidence, privacy: .public), outside spoken languages \(spoken, privacy: .public)"
                )
            }

            await finishTranscription()
            return transcript
        } catch is CancellationError {
            await finishTranscription()
            throw CancellationError()
        } catch {
            await finishTranscription()
            throw TranscriptionError.failed(error.localizedDescription)
        }
    }

    public func shutdown() async {
        shutdownRequested = true
        preparation?.cancel()
        activeLoadID = nil
        acceptsFluidProgress = false
        progressPresentation = ProgressPresentation()
        guard activeTranscriptions == 0 else { return }
        await releaseManager()
    }

    private func finishTranscription() async {
        activeTranscriptions -= 1
        if activeTranscriptions == 0, shutdownRequested {
            await releaseManager()
        }
    }

    private func releaseManager() async {
        // Clear the stored reference before awaiting so concurrent shutdown
        // calls cannot clean up the same FluidAudio manager twice.
        let manager = manager
        self.manager = nil
        if let manager {
            await manager.cleanup()
        }
        setState(.idle)
    }

    static func modelDirectory(for model: Model, cacheRoot: URL?) -> URL {
        cacheRoot?.appending(path: model.repo.folderName)
            ?? AsrModels.defaultCacheDirectory(for: model.version)
    }

    /// Nil keeps automatic multilingual decoding, which is the right default
    /// for Polish/English code-switching.
    private static func languageHint(from code: String?) -> Language? {
        guard let primary = code?
            .lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
        else { return nil }
        return Language(rawValue: String(primary))
    }
}
