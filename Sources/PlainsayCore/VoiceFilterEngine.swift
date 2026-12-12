#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import FluidAudio
import Foundation

/// Optional pre-transcription filter: keeps only the audio attributed to one
/// enrolled speaker, so a second voice in the room never reaches the
/// transcription engine — or, for remote/Cloud sources, never leaves this
/// Mac at all.
///
/// Runs through FluidAudio's diarizer, the same library Parakeet uses. It is
/// a separate model download from either transcription engine, since voice
/// filtering works the same way regardless of which one is selected.
public actor VoiceFilterEngine {
    public typealias LoadState = SpeechModelLoadState

    private var diarizer: DiarizerManager?
    private var loaded = false
    private var state: LoadState = .idle
    private let onStateChange: @Sendable (LoadState) -> Void
    private var activeLoadID: UUID?
    private var acceptsProgress = false
    private var hasBegunLoading = false
    private var prepareTask: Task<Void, any Error>?
    private let testDownload: (@Sendable (@escaping @Sendable (DownloadPhase, Double) -> Void) async throws -> Void)?

    public init(onStateChange: @escaping @Sendable (LoadState) -> Void = { _ in }) {
        self.onStateChange = onStateChange
        self.testDownload = nil
    }

    init(
        onStateChange: @escaping @Sendable (LoadState) -> Void = { _ in },
        testDownload: @escaping @Sendable (@escaping @Sendable (DownloadPhase, Double) -> Void) async throws -> Void
    ) {
        self.onStateChange = onStateChange
        self.testDownload = testDownload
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

    public func prepare() async throws {
        if loaded { return }
        try Task.checkCancellation()
        if let inFlight = prepareTask {
            return try await inFlight.value
        }

        let loadID = UUID()
        activeLoadID = loadID
        acceptsProgress = true
        hasBegunLoading = false
        setState(.downloading(progress: 0))

        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.runPrepare(loadID: loadID)
        }
        prepareTask = task
        defer {
            if activeLoadID == loadID {
                prepareTask = nil
            }
        }
        return try await task.value
    }

    private func runPrepare(loadID: UUID) async throws {
        defer {
            if activeLoadID == loadID {
                acceptsProgress = false
            }
        }
        do {
            if let testDownload {
                try await testDownload { [weak self] phase, fraction in
                    Task { [weak self] in
                        await self?.reportDownloadProgress(
                            phase: phase,
                            fractionCompleted: fraction,
                            loadID: loadID
                        )
                    }
                }
                guard activeLoadID == loadID else { throw CancellationError() }
                try Task.checkCancellation()
                acceptsProgress = false
                hasBegunLoading = true
                setState(.loading(progress: nil))
                loaded = true
                setState(.ready)
                return
            }

            // The diarizer shares FluidAudio's process-wide model registry.
            FluidSpeechModelCache.configureRegistry()
            let models = try await DiarizerModels.downloadIfNeeded(
                progressHandler: { [weak self] progress in
                    Task { [weak self] in
                        await self?.reportDownloadProgress(
                            phase: progress.phase,
                            fractionCompleted: progress.fractionCompleted,
                            loadID: loadID
                        )
                    }
                }
            )
            guard activeLoadID == loadID else { throw CancellationError() }
            try Task.checkCancellation()
            acceptsProgress = false
            hasBegunLoading = true
            setState(.loading(progress: nil))
            let manager = DiarizerManager()
            manager.initialize(models: models)
            guard activeLoadID == loadID else {
                manager.cleanup()
                throw CancellationError()
            }
            diarizer = manager
            loaded = true
            setState(.ready)
        } catch is CancellationError {
            if activeLoadID == loadID {
                setState(.idle)
            }
            throw CancellationError()
        } catch {
            if activeLoadID == loadID {
                setState(.failed(error.localizedDescription))
            }
            throw error
        }
    }

    private func reportDownloadProgress(
        phase: DownloadPhase,
        fractionCompleted: Double,
        loadID: UUID
    ) {
        guard activeLoadID == loadID, acceptsProgress else { return }
        switch phase {
        case .downloading, .listing:
            guard !hasBegunLoading else { return }
            setState(.downloading(progress: LoadState.clampedProgress(fractionCompleted)))
        case .compiling:
            hasBegunLoading = true
            setState(.loading(progress: nil))
        }
    }

    /// Extracts a voice embedding from an enrollment recording of one person
    /// speaking alone. A few seconds of natural speech is enough.
    public func enroll(samples: [Float]) throws -> [Float] {
        guard let diarizer else { throw VoiceFilterError.notReady }
        guard Self.hasPositiveEnergy(samples) else { throw VoiceFilterError.sampleTooShort }
        let embedding = try diarizer.extractSpeakerEmbedding(from: samples)
        guard Self.hasPositiveEnergy(embedding) else { throw VoiceFilterError.sampleTooShort }
        return embedding
    }

    /// Removes the stretches of `samples` attributed to a speaker other than
    /// the one matching `embedding`.
    ///
    /// Falls back to the untouched recording when diarization finds no
    /// segment within `threshold` of the enrolled voice at all — occasionally
    /// transcribing a stray second voice is a smaller loss than silently
    /// discarding the whole dictation because a match was uncertain.
    public func filtered(
        samples: [Float],
        matching embedding: [Float],
        threshold: Float = 0.6
    ) throws -> [Float] {
        try filter(samples: samples, matching: embedding, threshold: threshold).samples
    }

    /// `filtered`, plus which stretches were removed, for the log.
    public func filter(
        samples: [Float],
        matching embedding: [Float],
        threshold: Float = 0.6
    ) throws -> VoiceFilterOutcome {
        guard let diarizer else { throw VoiceFilterError.notReady }
        let result = try diarizer.performCompleteDiarization(samples)
        return Self.filtering(
            samples, segments: result.segments, matching: embedding, threshold: threshold
        )
    }

    /// FluidAudio's `DiarizerConfig.chunkDuration` default, which
    /// `DiarizerManager()` uses.
    static let diarizerChunkSeconds: Double = 10
    /// Less speech than this from an unmatched speaker is kept: too little to
    /// tell a second person from the user's own voice gone astray.
    static let minimumOtherSpeakerSeconds: Double = 3

    static func removingOtherSpeakers(
        from samples: [Float],
        segments: [TimedSpeakerSegment],
        matching embedding: [Float],
        threshold: Float
    ) -> [Float] {
        filtering(samples, segments: segments, matching: embedding, threshold: threshold).samples
    }

    /// Returns whether every value is finite and the vector has positive
    /// squared energy, avoiding division by zero or overflow in cosine distance.
    static func hasPositiveEnergy(_ values: [Float]) -> Bool {
        guard !values.isEmpty else { return false }
        var sumOfSquares = 0.0
        for value in values {
            guard value.isFinite else { return false }
            sumOfSquares += Double(value) * Double(value)
        }
        return sumOfSquares.isFinite && sumOfSquares > 0
    }

    /// The decision behind `filter`, apart from the diarizer so it can be
    /// tested without a model.
    ///
    /// The diarizer works in 10 s windows and gives each window's speaker its
    /// own embedding, so a recording's last window — often a few seconds of
    /// speech padded out with silence — carries the weakest one. Matching each
    /// segment's embedding against the enrollment dropped that whole window
    /// whenever it missed the threshold — the likeliest reading of a 37 s
    /// dictation that came back cut off mid-sentence (2026-10-08), since its
    /// last 7 s were exactly such a window. So a speaker is matched by the identity
    /// the diarizer gave it across the recording: one confident match vouches
    /// for every segment carrying that speaker's id.
    ///
    /// And only audio positively attributed to someone else is removed.
    /// Anything the diarizer left unattributed — speech under its 1 s minimum,
    /// a window whose embedding failed validation, the pauses between
    /// segments — stays, because a second voice it could not even pick out is
    /// a smaller loss than the user's own words.
    ///
    /// Nor is every new speaker id evidence of a second person. The diarizer
    /// mints one for any 1 s of speech that misses its existing speakers, and
    /// a closing phrase in the padded last window does exactly that: a 43.54 s
    /// dictation (2026-10-08 17:43) kept 42.21 s and lost its last words. So a
    /// speaker is removed only when there is real evidence it is someone else
    /// — at least `minimumOtherSpeakerSeconds` of speech, and not first heard
    /// in the recording's padded last window.
    static func filtering(
        _ samples: [Float],
        segments: [TimedSpeakerSegment],
        matching embedding: [Float],
        threshold: Float
    ) -> VoiceFilterOutcome {
        let untouched = VoiceFilterOutcome(samples: samples, removed: [], matchedEnrolledSpeaker: false)
        guard !samples.isEmpty,
              !segments.isEmpty,
              threshold.isFinite,
              threshold > 0,
              hasPositiveEnergy(embedding)
        else { return untouched }
        func range(of segment: TimedSpeakerSegment) -> Range<Int>? {
            guard segment.startTimeSeconds.isFinite, segment.endTimeSeconds.isFinite else { return nil }
            let startDouble = Double(segment.startTimeSeconds) * whisperSampleRate
            let endDouble = Double(segment.endTimeSeconds) * whisperSampleRate
            guard startDouble.isFinite, endDouble.isFinite else { return nil }
            let maxCount = Double(samples.count)
            let start = Int(min(max(0, startDouble), maxCount))
            let end = Int(min(max(0, endDouble), maxCount))
            return start < end ? start..<end : nil
        }

        let enrolledIDs = Set(
            segments
                .filter { segment in
                    guard range(of: segment) != nil, segment.embedding.count == embedding.count,
                          hasPositiveEnergy(segment.embedding)
                    else { return false }
                    let distance = SpeakerUtilities.cosineDistance(segment.embedding, embedding)
                    return distance.isFinite && distance < threshold
                }
                .map(\.speakerId)
        )
        guard !enrolledIDs.isEmpty else { return untouched }

        let otherSegments = segments.filter { !enrolledIDs.contains($0.speakerId) }
        // The diarizer's last window starts at the last multiple of its
        // chunk; when the recording ends inside it, the rest is zero padding.
        let chunk = Int(diarizerChunkSeconds * whisperSampleRate)
        let lastWindowStart = samples.isEmpty ? 0 : (samples.count - 1) / chunk * chunk
        let lastWindowIsPadded = samples.count % chunk != 0
        let removableIDs = Set(otherSegments.map(\.speakerId)).filter { id in
            let ranges = otherSegments.filter { $0.speakerId == id }.compactMap(range(of:))
            let seconds = Double(ranges.reduce(0) { $0 + $1.count }) / whisperSampleRate
            guard seconds >= minimumOtherSpeakerSeconds else { return false }
            let bornInPaddedTail = lastWindowIsPadded && ranges.allSatisfy { $0.lowerBound >= lastWindowStart }
            return !bornInPaddedTail
        }

        var keep = [Bool](repeating: true, count: samples.count)
        for segment in otherSegments where removableIDs.contains(segment.speakerId) {
            guard let range = range(of: segment) else { continue }
            keep.replaceSubrange(range, with: repeatElement(false, count: range.count))
        }
        // Overlapping speech still has the user in it.
        for segment in segments where enrolledIDs.contains(segment.speakerId) {
            guard let range = range(of: segment) else { continue }
            keep.replaceSubrange(range, with: repeatElement(true, count: range.count))
        }

        var kept: [Float] = []
        kept.reserveCapacity(samples.count)
        var removed: [Range<Double>] = []
        var removedStart: Int?
        for (index, sample) in samples.enumerated() {
            if keep[index] {
                kept.append(sample)
                if let start = removedStart {
                    removed.append(Double(start) / whisperSampleRate..<Double(index) / whisperSampleRate)
                    removedStart = nil
                }
            } else if removedStart == nil {
                removedStart = index
            }
        }
        if let start = removedStart {
            removed.append(Double(start) / whisperSampleRate..<Double(samples.count) / whisperSampleRate)
        }
        return kept.isEmpty ? untouched : VoiceFilterOutcome(samples: kept, removed: removed, matchedEnrolledSpeaker: true)
    }

    public func shutdown() {
        activeLoadID = nil
        acceptsProgress = false
        hasBegunLoading = false
        prepareTask?.cancel()
        prepareTask = nil
        diarizer?.cleanup()
        diarizer = nil
        loaded = false
        setState(.idle)
    }
}

/// What the voice filter kept, and which stretches of the recording it
/// removed — the ranges are what make a lost ending diagnosable from the log.
public struct VoiceFilterOutcome: Sendable {
    public let samples: [Float]
    /// Removed stretches in seconds from the start of the recording, in order.
    public let removed: [Range<Double>]
    /// A confirmed match may keep every sample. An interactive fallback can
    /// also keep every sample, but is never sufficient for unattended ASR.
    public let matchedEnrolledSpeaker: Bool

    /// "20.00-25.00s, 41.00-43.54s", or "none".
    public static func describe(_ ranges: [Range<Double>]) -> String {
        guard !ranges.isEmpty else { return "none" }
        return ranges
            .map { String(format: "%.2f-%.2fs", $0.lowerBound, $0.upperBound) }
            .joined(separator: ", ")
    }
}

/// Hidden diagnostic: with `defaults write <bundle id> PlainsayDebugSaveAudio
/// -bool YES`, the last dictation's captured and filtered audio are written to
/// ~/Library/Application Support/Plainsay/debug/, overwriting the previous
/// pair, so a lost ending can be listened to rather than guessed at.
enum VoiceFilterDebugAudio {
    static let defaultsKey = "PlainsayDebugSaveAudio"

    /// Pure gate, so the private-session rule is testable without writing
    /// to the real Application Support directory.
    static func shouldSave(policy: DictationSessionPolicy, defaults: UserDefaults = .standard) -> Bool {
        policy.writesDebugAudio && defaults.bool(forKey: defaultsKey)
    }

    static func saveIfEnabled(
        captured: [Float], filtered: [Float], policy: DictationSessionPolicy, defaults: UserDefaults = .standard
    ) {
        guard shouldSave(policy: policy, defaults: defaults) else { return }
        Task.detached(priority: .utility) {
            let directory = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Plainsay/debug", isDirectory: true)
            do {
                try writeDebugAudio(captured: captured, filtered: filtered, to: directory)
            } catch {
                Log.pipeline.error("debug audio not saved: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    static func writeDebugAudio(captured: [Float], filtered: [Float], to directory: URL) throws {
        PrivateFiles.makePrivateDirectory(at: directory)
        guard PrivateFiles.restrictToOwner(directory, isDirectory: true) else {
            throw POSIXError(.EACCES)
        }
        let capturedURL = directory.appendingPathComponent("last-captured.wav")
        let filteredURL = directory.appendingPathComponent("last-filtered.wav")
        try writePrivateAtomically(WAVEncoder.encode(samples: captured), to: capturedURL, in: directory)
        try writePrivateAtomically(WAVEncoder.encode(samples: filtered), to: filteredURL, in: directory)
    }

    private static func writePrivateAtomically(_ data: Data, to destinationURL: URL, in directory: URL) throws {
        var existingInfo = stat()
        if lstat(destinationURL.path, &existingInfo) == 0,
           (Int(existingInfo.st_mode) & Int(S_IFMT)) == Int(S_IFLNK) {
            throw POSIXError(.ELOOP)
        }

        let stageURL = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        do {
            let fd = open(stageURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var closed = false
            defer {
                if !closed { _ = close(fd) }
            }
            try data.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let count = write(fd, baseAddress.advanced(by: written), rawBuffer.count - written)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    written += count
                }
            }
            closed = true
            if close(fd) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if rename(stageURL.path, destinationURL.path) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            PrivateFiles.protectWrittenFile(destinationURL)
        } catch {
            try? FileManager.default.removeItem(at: stageURL)
            throw error
        }
    }
}

public enum VoiceFilterError: LocalizedError {
    case notReady
    case sampleTooShort

    public var errorDescription: String? {
        switch self {
        case .notReady:
            Localization.coreString("voiceFilter.notReady", fallback: "Voice filter model is not loaded yet.")
        case .sampleTooShort:
            Localization.coreString(
                "voiceFilter.sampleTooShort", fallback: "That recording was too short to learn a voice from."
            )
        }
    }
}

/// Records and enrolls a voice sample, independent of the main dictation
/// pipeline — enrollment happens from Settings or the Setup Assistant, never
/// while the hotkey is in use, so it owns its own recorder rather than
/// sharing `DictationCoordinator`'s.
@MainActor
@Observable
public final class VoiceEnrollment {
    private enum RecorderStorage {
        case lazy(factory: @MainActor @Sendable () -> any AudioRecording, active: (any AudioRecording)?)
        case injected(any AudioRecording)
    }

    @ObservationIgnored private var recorderStorage: RecorderStorage
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var startGeneration: UInt64 = 0
    private let filterEngine: VoiceFilterEngine
    public private(set) var isRecording = false
    public private(set) var loadState: SpeechModelLoadState = .idle
    /// Phase markers for the voice-filter download, so the same watchdog that
    /// covers the transcription model can say how long this one has been
    /// going and whether it has stopped moving. Without it the only thing on
    /// screen is an indeterminate bar, which cannot be told apart from a hang.
    public private(set) var loadTiming: SpeechModelLoadTiming?
    private var pollTask: Task<Void, Never>?
    private let now: @MainActor @Sendable () -> Date
    /// Injected so tests can exercise a refusal without a real TCC prompt —
    /// a test run that raises the system microphone dialog is a test run
    /// nobody can leave unattended.
    private let requestMicrophone: @MainActor @Sendable () async -> Bool

    /// Shorter than this isn't enough audio to extract a reliable embedding.
    public static let minimumSampleDuration: TimeInterval = 2.0

    /// True while the voice-filter model is downloading or being prepared, so
    /// surfaces outside Settings — the menu bar above all — can say that
    /// something is in flight instead of looking inert.
    public var isPreparingModel: Bool {
        switch loadState {
        case .downloading, .loading: true
        case .idle, .ready, .failed: false
        }
    }

    /// Creates an enrollment coordinator whose capture recorder is allocated on
    /// demand when `start()` runs, and released again once recording stops or
    /// cancels. This keeps `AppModel.shared` from eagerly allocating a second
    /// 10-minute `AudioSampleSink` buffer at launch when enrollment isn't used.
    public init(
        makeRecorder: @escaping @MainActor @Sendable () -> any AudioRecording = { AudioRecorder() },
        now: @escaping @MainActor @Sendable () -> Date = { Date() },
        requestMicrophone: @escaping @MainActor @Sendable () async -> Bool = {
            await AudioRecorder.requestMicrophoneAccess()
        }
    ) {
        self.recorderStorage = .lazy(factory: makeRecorder, active: nil)
        self.filterEngine = VoiceFilterEngine()
        self.now = now
        self.requestMicrophone = requestMicrophone
    }

    /// Creates an enrollment coordinator backed by an externally owned recorder
    /// (typically a test double). Unlike the default lazy factory, an injected
    /// recorder is retained across start/stop/cancel cycles.
    public init(
        recorder: any AudioRecording,
        now: @escaping @MainActor @Sendable () -> Date = { Date() },
        requestMicrophone: @escaping @MainActor @Sendable () async -> Bool = {
            await AudioRecorder.requestMicrophoneAccess()
        }
    ) {
        self.recorderStorage = .injected(recorder)
        self.filterEngine = VoiceFilterEngine()
        self.now = now
        self.requestMicrophone = requestMicrophone
    }

    /// Exposed to tests to verify whether a capture recorder is currently held.
    var hasActiveRecorder: Bool { activeRecorder != nil }

    private var activeRecorder: (any AudioRecording)? {
        switch recorderStorage {
        case .lazy(_, let active): active
        case .injected(let recorder): recorder
        }
    }

    private func acquireRecorder() -> any AudioRecording {
        switch recorderStorage {
        case .injected(let recorder):
            return recorder
        case .lazy(_, let active?):
            return active
        case .lazy(let factory, nil):
            let created = factory()
            recorderStorage = .lazy(factory: factory, active: created)
            return created
        }
    }

    private func releaseRecorderIfOwned() {
        // Only drop recorders created by our lazy factory; an explicitly
        // injected recorder stays attached across cancel/restart cycles.
        if case .lazy(let factory, _) = recorderStorage {
            recorderStorage = .lazy(factory: factory, active: nil)
        }
    }

    public func prepare() async throws {
        startPolling()
        do {
            try await filterEngine.prepare()
        } catch {
            // The engine records `.failed` before it throws, but the poll may
            // not have read it yet. Publish the terminal state here, or the
            // last non-terminal sample is what stays on screen: a progress bar
            // that animates forever over a load that already gave up.
            await syncLoadState()
            throw error
        }
        await syncLoadState()
    }

    /// `VoiceFilterEngine` reports state through a callback closure, which
    /// would need to capture `self` before this object finishes
    /// initializing. Polling its actor-isolated state sidesteps that rather
    /// than fighting Swift's initialization checker over it.
    ///
    /// The poll deliberately outlives the `prepare()` call that started it and
    /// stops only when the load is terminal. Cancelling the caller — closing
    /// Settings, switching tabs — does not stop the actor's download, so
    /// stopping the poll with it would freeze the last sampled fraction on
    /// screen while the real work carried on invisibly.
    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.syncLoadState()
                switch self.loadState {
                case .ready, .failed:
                    return
                case .idle, .downloading, .loading:
                    break
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func syncLoadState() async {
        let previous = loadState
        let state = await filterEngine.loadState
        loadState = state
        loadTiming = SpeechModelLoadTiming.advanced(
            current: loadTiming,
            from: previous,
            to: state,
            now: now()
        )
    }

    /// Asks macOS for the microphone, then records.
    ///
    /// `recorder.start()` only reads the authorization status and throws, so
    /// going straight to it meant the button in Settings could report
    /// "Microphone access denied" on a Mac that had never been asked — and,
    /// because `requestAccess` is also what registers an app in Privacy &
    /// Security › Microphone, left nothing there to switch on either
    /// (conrader/plainsay#49).
    public func start() async throws {
        guard !isRecording, !isStarting else { return }
        isStarting = true
        let generation = startGeneration
        defer { isStarting = false }

        guard await requestMicrophone() else { throw AudioRecorderError.microphoneDenied }
        // If `cancel()` or `stopAndExtractEmbedding()` ran while awaiting
        // microphone authorization, do not allocate or start a recorder.
        guard generation == startGeneration else { return }
        try Task.checkCancellation()

        let recorder = acquireRecorder()
        do {
            try recorder.start()
        } catch {
            if !isRecording { releaseRecorderIfOwned() }
            throw error
        }
        isRecording = true
    }

    /// Stops recording and returns a voice embedding, or nil if too little
    /// audio was captured to enroll from.
    public func stopAndExtractEmbedding() async throws -> [Float]? {
        startGeneration &+= 1
        isRecording = false
        let samples = activeRecorder?.stop() ?? []
        releaseRecorderIfOwned()
        guard Double(samples.count) / whisperSampleRate >= Self.minimumSampleDuration,
              VoiceFilterEngine.hasPositiveEnergy(samples) else {
            return nil
        }
        do {
            let embedding = try await filterEngine.enroll(samples: samples)
            return VoiceFilterEngine.hasPositiveEnergy(embedding) ? embedding : nil
        } catch VoiceFilterError.sampleTooShort {
            return nil
        }
    }

    /// Stops the recording. It does not stop the model load: `prepare()` runs
    /// on an actor that has no cancellation point, so claiming the load ended
    /// would be a second untruth on top of the frozen bar this replaced. The
    /// poll keeps running until the load is genuinely terminal.
    public func cancel() {
        startGeneration &+= 1
        isRecording = false
        activeRecorder?.cancel()
        releaseRecorderIfOwned()
    }
}
