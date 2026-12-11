import FluidAudio
import Foundation

public actor CohereEngine: TranscriptionEngine {
    public enum Model: Sendable {
        case transcribe2Nano
        case transcribe2

        var deviceModel: OnDeviceModel { self == .transcribe2Nano ? .cohereTranscribe2Nano : .cohereTranscribe2 }
        var checkpoint: CohereAsrConfig.Model { self == .transcribe2Nano ? .transcribe2Nano : .transcribe2 }
    }

    nonisolated let model: Model
    nonisolated let configuredLanguage: CohereAsrConfig.Language?
    private let spokenLanguages: [String]
    private let modelCache: URL?
    private let onStateChange: @Sendable (SpeechModelLoadState) -> Void
    private let pipeline = CoherePipeline()
    private var models: CoherePipeline.LoadedModels?
    private var activeLoadID: UUID?
    private var preparation: Task<Void, Error>?
    private var shutdownRequested = false
    public private(set) var loadState: SpeechModelLoadState = .idle

    public init(
        model: Model,
        language: String? = nil,
        spokenLanguages: [String] = [],
        modelCache: URL? = nil,
        onStateChange: @escaping @Sendable (SpeechModelLoadState) -> Void = { _ in }
    ) {
        self.model = model
        let languages = spokenLanguages.isEmpty ? [language].compactMap { $0 } : spokenLanguages
        self.spokenLanguages = languages
        let primaryCodes = Set(languages.map(SupportedLanguage.primaryCode).filter { !$0.isEmpty })
        configuredLanguage = language.flatMap {
            let code = SupportedLanguage.primaryCode($0)
            guard primaryCodes == [code] else { return nil }
            return CohereAsrConfig.Language(rawValue: code)
        }
        self.modelCache = modelCache
        self.onStateChange = onStateChange
    }

    public func prepare() async throws {
        guard !shutdownRequested else { throw CancellationError() }
        try Task.checkCancellation()
        if models != nil { return }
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
        guard model.deviceModel.isSupportedOnCurrentHardware else {
            let message = Localization.coreString(
                "engine.cohereNeedsAppleSilicon", fallback: "Cohere Transcribe requires a Mac with Apple silicon."
            )
            setState(.failed(message))
            throw TranscriptionError.failed(message)
        }

        let repo = model.checkpoint.repo
        let directory = modelCache?.appending(path: repo.folderName)
            ?? MLModelConfigurationUtils.defaultModelsDirectory(for: repo)
        let loadID = UUID()
        activeLoadID = loadID
        defer { activeLoadID = nil }
        setState(.downloading(progress: 0))
        do {
            try Task.checkCancellation()
            if modelCache == nil {
                let progressHandler: ProgressHandler = { [weak self] progress in
                    let fraction = progress.fractionCompleted
                    Task { await self?.receiveDownloadProgress(fraction, loadID: loadID) }
                }
                try await FluidSpeechModelCache.downloadIfNeeded(
                    model: model.deviceModel, repo: repo, directory: directory, progressHandler: progressHandler
                )
            }
            try Task.checkCancellation()
            setState(.loading(progress: nil))
            try ModelIntegrity.verifyOrDiscard(model: model.deviceModel.rawValue, in: directory, requireAllPins: true)
            try Task.checkCancellation()

            let loaded = try await CoherePipeline.loadModels(
                encoderDir: directory, decoderDir: directory, vocabDir: directory,
                model: model.checkpoint, decoderVariant: .v4, wordTimestamps: false
            )
            try Task.checkCancellation()
            guard !shutdownRequested else { throw CancellationError() }
            models = loaded
            setState(.ready)
        } catch {
            if shutdownRequested || Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                if !shutdownRequested { setState(.idle) }
                throw CancellationError()
            }
            setState(.failed(error.localizedDescription))
            throw TranscriptionError.failed(error.localizedDescription)
        }
    }

    private func receiveDownloadProgress(_ fraction: Double, loadID: UUID) {
        guard activeLoadID == loadID, case let .downloading(previous) = loadState else { return }
        let progress = SpeechModelLoadState.clampedProgress(fraction)
        guard progress > previous else { return }
        setState(.downloading(progress: progress))
    }

    private func setState(_ state: SpeechModelLoadState) {
        loadState = state
        onStateChange(state)
    }

    public func transcribe(samples: [Float], prompt: String?) async throws -> String {
        guard !samples.isEmpty else { return "" }
        guard !shutdownRequested, let models else { throw TranscriptionError.modelNotLoaded }
        try Task.checkCancellation()

        do {
            // transcribeLong runs a single window for clips up to 35 seconds.
            // Longer clips are sliced at pauses, including with auto-detection.
            let result = try await pipeline.transcribeLong(
                audio: samples, models: models, language: configuredLanguage, transcriptMode: .verbatim,
                chunking: .pauseAligned(maxSeconds: 20)
            )
            try Task.checkCancellation()
            guard !shutdownRequested else { throw CancellationError() }
            let transcript = normalizeTranscript(result.text)
            if LanguageEvidence.isOutsideSpokenLanguages(transcript, spokenLanguages: spokenLanguages) {
                let evidence = LanguageEvidence.languages(in: transcript).sorted().joined(separator: ",")
                let spoken = spokenLanguages.joined(separator: ",")
                Log.model.error(
                    "transcript shows letters exclusive to \(evidence, privacy: .public), outside spoken languages \(spoken, privacy: .public)"
                )
            }
            return transcript
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TranscriptionError.failed(error.localizedDescription)
        }
    }

    public func shutdown() async {
        shutdownRequested = true
        preparation?.cancel()
        models = nil
        setState(.idle)
    }
}
