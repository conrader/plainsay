import AppKit
import AVFoundation
import Foundation
import Observation

/// Wires hotkey → audio → transcription → cleanup → insertion, and owns the
/// state the HUD renders.
@MainActor
@Observable
public final class DictationCoordinator {
    /// Anything shorter than this was a mis-tap, not a dictation.
    static let minimumDuration: TimeInterval = 0.3
    /// Holding at least this long with zero captured samples is a microphone
    /// capture failure, not a stray tap.
    static let noAudioCaptureThreshold: TimeInterval = 1.0
    /// Shortest gap between live-preview passes, and the delay before the
    /// first one.
    ///
    /// A `var`, not `let`, so tests can shrink it rather than waiting out a
    /// real cadence.
    static var previewInterval: Duration = .milliseconds(400)
    /// Longest gap the preview will back off to.
    static var previewMaximumInterval: Duration = .milliseconds(2000)

    public private(set) var phase: Phase = .idle
    /// 0...1, drives the HUD level meter.
    public private(set) var level: Float = 0
    /// Rolling window of recent levels, oldest first. The HUD draws this as a
    /// ribbon so you can see the shape of the sentence you just spoke.
    public private(set) var levelHistory: [Float] = []
    public private(set) var elapsed: TimeInterval = 0
    /// A rough, unedited preview of what's being heard while recording.
    /// Purely a HUD readout — never recorded to history and never what
    /// actually gets inserted; the final pipeline re-transcribes and cleans
    /// the complete recording from scratch once you stop.
    public private(set) var livePreviewText: String = ""

    /// How many samples the ribbon shows — about four seconds at 30fps.
    public static let levelHistoryLength = 120
    public private(set) var modelState: SpeechModelLoadState = .idle
    /// Timing for the actual engine-reported download or preparation phase.
    /// It is `nil` before loading begins and after the load becomes terminal.
    public private(set) var modelLoadTiming: SpeechModelLoadTiming?
    public private(set) var lastTranscript: String?
    public private(set) var lastDictation: LastDictation?
    /// What this work unit may do (R1): frozen at recording start, `.standard` again when it ends.
    public private(set) var sessionPolicy = DictationSessionPolicy.standard
    public let privateDictation: PrivateDictationState
    /// Privacy of the last clipboard fallback, independent of the temporary Copy action.
    public private(set) var lastClipboardResultWasPrivate = false
    /// Source of the engine actually prepared (not the setting); nil while (re)loading or failed.
    public private(set) var preparedSource: TranscriptionSource?
    public private(set) var isCapturingCorrection = false
    public private(set) var isApplyingCorrection = false
    private var correctionCompletion: ((Result<String, Error>) -> Void)?
    private var correctionGeneration = 0
    /// Survives the short HUD error so the menu remains a recovery surface.
    public internal(set) var lastErrorMessage: String?
    /// Non-nil when the hotkey event tap could not be created even though
    /// Accessibility and Input Monitoring are both granted (for example, macOS
    /// requires a process restart for a newly flipped grant to take effect).
    public internal(set) var hotkeyErrorMessage: String?
    /// In hybrid mode this changes after a quick release latches recording.
    public var recordingStyle: HotkeyRecordingStyle? {
        guard phase == .recording else { return nil }
        return machine.recordingStyle
    }

    /// Every dictation, written down before insertion is attempted.
    public let history: TranscriptHistory
    /// Captured audio, staged on disk until transcription completes.
    let pendingAudio: PendingAudioStore
    /// Subscription and credential client for the hosted plan.
    public let cloud: PlainsayCloudClient

    /// Internal only so `DictationCoordinator+Private.swift` can read the speech source.
    let settings: PlainsaySettings
    private var usage: DictationUsage
    let recorder: any AudioRecording
    let outputMute: any SystemOutputMuting
    var muteTask: Task<Void, Never>?
    private let inserter: any TextInserting
    var engine: (any TranscriptionEngine)?
    /// Recording, transcription, and crash recovery all retain the current
    /// engine. A model change waits until every such use has finished.
    private var activeEngineWork = 0
    /// Whether a work unit or correction may still write History, possibly
    /// from a rule set frozen before the last rule edit. Retired rule targets
    /// are not pruned meanwhile (`pruningRetiredTargets`). The frozen policy
    /// lives exactly as long as `activeEngineWork > 0`, and every History
    /// write happens before it ends.
    public var mayStillWriteHistory: Bool {
        activeEngineWork > 0 || isCapturingCorrection || isApplyingCorrection
    }
    private var engineIdleWaiters: [CheckedContinuation<Void, Never>] = []
    /// Reloads form a short serial queue. This prevents an old FluidAudio
    /// cleanup from racing a newer model load through its shared Core ML cache.
    private var modelReloadTask: Task<Void, Never>?
    private struct LocalReload: Equatable {
        let model: OnDeviceModel
        let languages: [String]
        let needsCloud: Bool
    }

    private var localReload: LocalReload?
    private var residentModel: OnDeviceModel?
    private var cacheRemoval: Task<Void, Error>?
    public private(set) var cacheRemovalRevision: UInt64 = 0
    public var isRemovingCachedModel: Bool { cacheRemoval != nil }

    /// Prevents model lifecycle success from dismissing an unrelated,
    /// persistent microphone, hotkey, or transcription error.
    var lastErrorCameFromModelLoad = false
    /// Distinguishes a hotkey-tap startup error so starting the tap later
    /// clears only the error it created.
    var lastErrorCameFromHotkey = false
    /// Injectable hook for unit-testing hotkey startup without touching CoreGraphics.
    var startHotkeysOverride: (@MainActor () throws -> Void)?
    /// Invalidates progress and completion from superseded model loads.
    private(set) var modelLoadGeneration: UInt64 = 0
    /// Invalidates stale token updates from overlapping Cloud credential refreshes.
    var cloudCredentialRefreshGeneration: UInt64 = 0
    /// Sink for Cloud session token updates; defaults to the shared factory
    /// slot in production and can be overridden in parallel unit tests.
    var setCloudSessionToken: @MainActor (String?) -> Void = { ProviderFactory.cloudSessionToken = $0 }
    private let makeEngine: @MainActor (OnDeviceModel, String?, @escaping @Sendable (SpeechModelLoadState) -> Void) -> any TranscriptionEngine
    let makeCleaner: @MainActor (PlainsaySettings) -> any TextCleaning
    /// Injectable so phase timing stays deterministic in lifecycle tests.
    private let modelLoadNow: @MainActor @Sendable () -> Date
    /// Keeps the real macOS authorization gate in production while allowing
    /// recorder fakes to exercise the pipeline without depending on TCC.
    private let microphoneAuthorized: @MainActor @Sendable () -> Bool
    /// Tests pass a fake engine; production resolves one from settings.
    private let usesInjectedEngine: Bool
    private let injectedSource: TranscriptionSource

    let hotkeys: HotkeyMonitor
    public var onVoiceEdit: (() -> Void)? {
        didSet { hotkeys.onVoiceEdit = onVoiceEdit }
    }
    public var onCorrectLastDictation: (() -> Void)? {
        didSet { hotkeys.onCorrectLastDictation = onCorrectLastDictation }
    }
    private var machine: HotkeyStateMachine
    private var meterTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    /// Escape claims the session synchronously, while the heavier audio-engine
    /// teardown is deferred until after the active event-tap callback returns.
    private var cancellationPending = false
    private(set) var voiceFilter: VoiceFilterEngine?
    private var voiceFilterGeneration: UInt64 = 0
    var makeVoiceFilter: @MainActor (@escaping @Sendable (SpeechModelLoadState) -> Void) -> VoiceFilterEngine = {
        VoiceFilterEngine(onStateChange: $0)
    }
    /// Independent of `modelState`: a failed or still-loading voice filter
    /// must never block dictation. It only ever gates whether filtering is
    /// applied — see `applyVoiceFilterIfNeeded`.
    public private(set) var voiceFilterState: SpeechModelLoadState = .idle
    private var resetTask: Task<Void, Never>?
    var tailTask: Task<Void, Never>?
    var maximumTailGrace: Duration = DictationCoordinator.maximumTailGrace
    var tailPollInterval: Duration = DictationCoordinator.tailPollInterval
    private var targetApp: NSRunningApplication?
    /// Where the dictation in flight is meant to land, captured when recording
    /// starts. Nil until then, and cleared the moment insertion is over.
    private var pasteTarget: (any DictationPasteTargeting)?
    /// Injectable so the target policy can be exercised without a second
    /// running application to steal focus from. Nil means "decide for
    /// yourself", which is what production and every existing test pass.
    private let capturePasteTarget: (@MainActor @Sendable () -> (any DictationPasteTargeting)?)?
    /// The target app's bundle ID, captured with `targetApp`. Selects the app
    /// profile and the mail-composer check. Injectable like the paste target.
    private(set) var targetBundleIdentifier: String?
    private let captureTargetBundleIdentifier: (@MainActor @Sendable () -> String?)?
    /// The webmail window-title read, kept at pipeline time. Injectable so
    /// email layout can be tested without reading a real window over AX.
    private let readTargetWindowTitle: (@MainActor @Sendable () -> String?)?
    var captureInsertionAnchorOverride: (@MainActor () -> DictationInsertionAnchor?)?

    public init(
        settings: PlainsaySettings = .shared,
        history: TranscriptHistory = TranscriptHistory(),
        pendingAudio: PendingAudioStore = PendingAudioStore(),
        cloud: PlainsayCloudClient = PlainsayCloudClient(),
        recorder: any AudioRecording = AudioRecorder(),
        outputMute: any SystemOutputMuting = SystemOutputMute(),
        inserter: any TextInserting = PasteboardTextInserter(),
        makeEngine: @escaping @MainActor (OnDeviceModel, String?, @escaping @Sendable (SpeechModelLoadState) -> Void) -> any TranscriptionEngine = { _, _, _ in
            // Replaced below; the real construction needs the whole settings
            // object, not just the model, now that the engine can be remote.
            WhisperKitEngine()
        },
        makeCleaner: @escaping @MainActor (PlainsaySettings) -> any TextCleaning = ProviderFactory.makeCleaner,
        modelLoadNow: @escaping @MainActor @Sendable () -> Date = { Date() },
        microphoneAuthorized: @escaping @MainActor @Sendable () -> Bool = { AudioRecorder.microphoneAuthorized() },
        capturePasteTarget: (@MainActor @Sendable () -> (any DictationPasteTargeting)?)? = nil,
        captureTargetBundleIdentifier: (@MainActor @Sendable () -> String?)? = nil,
        readTargetWindowTitle: (@MainActor @Sendable () -> String?)? = nil,
        usesInjectedEngine: Bool = false,
        injectedSource: TranscriptionSource = .onDevice,
        privateDictation: PrivateDictationState = PrivateDictationState(),
        usageStatistics: UsageStatistics? = nil
    ) {
        self.settings = settings
        self.history = history
        self.pendingAudio = pendingAudio
        self.cloud = cloud
        self.recorder = recorder
        self.outputMute = outputMute
        self.inserter = inserter
        self.makeEngine = makeEngine
        self.makeCleaner = makeCleaner
        self.modelLoadNow = modelLoadNow
        self.microphoneAuthorized = microphoneAuthorized
        self.capturePasteTarget = capturePasteTarget
        self.captureTargetBundleIdentifier = captureTargetBundleIdentifier
        self.readTargetWindowTitle = readTargetWindowTitle
        self.usesInjectedEngine = usesInjectedEngine
        self.injectedSource = injectedSource
        self.privateDictation = privateDictation
        self.usage = DictationUsage(statistics: usageStatistics)
        self.hotkeys = HotkeyMonitor(binding: settings.binding)
        self.machine = HotkeyStateMachine(mode: settings.hotkeyMode)

        hotkeys.onEdge = { [weak self] edge in
            self?.handle(edge)
        }
        hotkeys.onCancel = { [weak self] in
            self?.requestCancellationFromHotkey() ?? false
        }
        hotkeys.onTranslationToggle = { [weak self] in
            self?.toggleTranslation()
        }

        // The default `history` argument is built before settings can be
        // consulted, so it starts enabled with the default window. Reconcile
        // it here — otherwise a user who turned history off would have it
        // silently recording again after every launch.
        applyHistoryPolicy()
        privateDictation.hostedEdits.refusal = { [weak self] in self?.editingRefusal }
    }

    // MARK: - Lifecycle

    /// Starts listening and loads the speech model. Safe to call repeatedly.
    public func start(requestMicrophonePermission: Bool = true) async {
        // Retention must run before any operation that can suspend indefinitely.
        // In particular, a model that never finishes preparing must not prevent
        // old raw recordings from being bounded on disk.
        pendingAudio.prune()

        // Ask for the microphone here, at launch, while nothing is happening.
        // The System Settings Microphone pane has no "+" button, so the system
        // prompt is the *only* way this grant can ever be given — and if we
        // wait until the first hotkey press to ask, the prompt steals focus
        // mid-sentence and that dictation is lost regardless of the answer.
        // Ask unless it is already granted — not only when the status is
        // `.notDetermined`. A Mac whose TCC record reads anything else was
        // never asked by us again, and since `requestAccess` is what puts an
        // app in the Microphone list, it never appeared there to be switched
        // on by hand either (conrader/plainsay#49).
        if requestMicrophonePermission,
           AudioRecorder.shouldAskSystemForMicrophone(AVCaptureDevice.authorizationStatus(for: .audio)) {
            await Permission.microphone.request()
        }

        ensureHotkeysStarted()
        await reloadModel()
        await reloadVoiceFilterIfNeeded()
        await recoverInterruptedAudio()
    }

    /// Attempts to start the global hotkey event tap if it is not already
    /// running. Safe to call repeatedly — for example after the user grants
    /// Accessibility or Input Monitoring in System Settings without restarting.
    ///
    /// Missing permissions are not surfaced as a stuck HUD error because Setup
    /// Assistant, Settings, and the menu bar already show them directly. A tap
    /// failure *after* both permissions are granted is recorded in
    /// `hotkeyErrorMessage` so the user knows to restart Plainsay.
    public func stop() {
        correctionGeneration += 1
        finishCorrection(.failure(DictationCorrectionError.cancelled))
        lastDictation = nil
        privateDictation.ephemeral.wipe()
        // After hotkey-up, `phase` remains `.recording` for one scheduler turn
        // while the queued pipeline takes ownership of this work unit. Only
        // release it here if the recorder itself is still capturing.
        let stoppedDuringRecording = (phase == .recording && recorder.isRecording) || cancellationPending
        hotkeys.stop()
        hotkeyErrorMessage = nil
        lastErrorCameFromHotkey = false
        resetTask?.cancel()
        resetTask = nil
        tailTask?.cancel()
        tailTask = nil
        stopMetering()
        stopLivePreview()
        recorder.cancel()
        restoreOutput()
        cancellationPending = false
        machine.reset()
        phase = .idle
        if stoppedDuringRecording {
            finishEngineWork()
        } else if activeEngineWork == 0 {
            targetApp = nil
            targetBundleIdentifier = nil
            pasteTarget = nil
        }
    }

    /// Applies changed settings without a relaunch.
    public func settingsChanged() {
        hotkeys.binding = settings.binding
        machine.mode = settings.hotkeyMode
    }

    /// Clears the transcript history *and* any raw staged audio. "Clear
    /// history" in the UI should erase both — the recovery `.f32` files hold the
    /// same dictations as audio, and leaving them behind would defeat the point.
    ///
    /// Returns false if some transcript could not be deleted; the History tab
    /// shows that from `history.deletionFailed`, with a retry.
    @discardableResult
    public func clearAllStoredDictations() -> Bool {
        lastDictation = nil
        lastTranscript = nil
        let cleared = history.clear()
        pendingAudio.purgeAll()
        return cleared
    }

    /// AX read of the target window's title for the webmail check. Stays at
    /// pipeline time, so it is not part of the frozen session policy.
    func targetWindowTitle() -> String? {
        if let readTargetWindowTitle { return readTargetWindowTitle() }
        return targetApp.flatMap { FocusedWindow.title(of: $0) }
    }

    /// Turns translation on (to the last target used) or off.
    ///
    /// Gated like the feature itself: without the entitlement the chord does
    /// nothing rather than setting a preference that would never take effect
    /// and would look, from Settings, as though it should.
    public func toggleTranslation() {
        guard cloud.account?.isActive == true else {
            Log.cleanup.info("translation shortcut ignored — no active subscription")
            return
        }
        settings.translationTargetLanguage =
            settings.translationTargetLanguage == nil ? settings.lastTranslationTarget : nil
    }

    /// Clears menu-level recovery notices after the user has dealt with them.
    public func dismissLastIssue() {
        if lastInsertionNeedsManualPaste {
            history.acknowledgeInsertionIssues()
        }
        if case .error(let message) = phase, message == lastErrorMessage {
            resetTask?.cancel()
            resetTask = nil
            phase = .idle
        }
        lastErrorMessage = nil
        lastErrorCameFromModelLoad = false
        lastErrorCameFromHotkey = false
    }

    /// Loads or releases the voice filter to match `settings.voiceFilterEnabled`.
    /// Safe to call repeatedly — a no-op once the current state already
    /// matches the setting.
    public func reloadVoiceFilterIfNeeded() async {
        guard settings.voiceFilterEnabled else {
            voiceFilterGeneration &+= 1
            let filter = voiceFilter
            voiceFilter = nil
            voiceFilterState = .idle
            await filter?.shutdown()
            return
        }
        guard voiceFilter == nil else { return }

        voiceFilterGeneration &+= 1
        let generation = voiceFilterGeneration
        let filter = makeVoiceFilter { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.voiceFilterGeneration == generation else { return }
                self.voiceFilterState = state
            }
        }
        voiceFilter = filter
        do {
            try await filter.prepare()
            guard voiceFilterGeneration == generation, voiceFilter === filter else { await filter.shutdown(); return }
            voiceFilterState = .ready
        } catch {
            if voiceFilterGeneration == generation, voiceFilter === filter {
                voiceFilterGeneration &+= 1
                voiceFilter = nil
                if case .failed = voiceFilterState {} else { voiceFilterState = .failed(error.localizedDescription) }
            }
            await filter.shutdown()
            Log.model.error("voice filter failed to load: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func canRemoveCachedModel(_ model: OnDeviceModel) -> Bool {
        settings.transcriptionSource == .onDevice && model != settings.model &&
            model != residentModel && modelReloadTask == nil && !phase.isBusy && !isRemovingCachedModel
    }

    public func removeCachedModel(_ model: OnDeviceModel) async throws {
        try await removeCachedModel(model) { model, selected in
            try OnDeviceModelStorage.removeCachedModel(model, activeModel: selected)
        }
    }

    // Reserve the cache on the main actor before dispatching filesystem work.
    // Even a reload initiated outside Settings must wait for deletion to finish.
    func removeCachedModel(
        _ model: OnDeviceModel,
        remove: @escaping @Sendable (OnDeviceModel, OnDeviceModel) async throws -> Void
    ) async throws {
        guard canRemoveCachedModel(model) else { return }
        let selected = settings.model
        let removal = Task.detached(priority: .utility) { try await remove(model, selected) }
        cacheRemoval = removal
        defer {
            cacheRemoval = nil
            cacheRemovalRevision &+= 1
        }
        try await removal.value
    }

    private var requestedLocalReload: LocalReload? {
        guard (usesInjectedEngine ? injectedSource : settings.transcriptionSource) == .onDevice else { return nil }
        return LocalReload(model: settings.model, languages: settings.spokenLanguages, needsCloud: needsCloudAccount)
    }

    public func reloadModel() async {
        if let requested = requestedLocalReload, requested == localReload {
            await waitForLatestReload()
            return
        }
        // A model/language change can arrive while Core ML is still preparing
        // the previous choice. Keep that attempt's watchdog visible until its
        // cancellation really unwinds, otherwise Settings can fall back to an
        // untimed "Starting…" state indefinitely.
        await queueModelReload(preserveProgressWhileCancelling: modelLoadTiming != nil)
    }

    /// User-initiated retry keeps the stalled timer and its recovery controls
    /// visible until the old network operation has actually stopped. If that
    /// cancellation itself hangs, the watchdog can still escalate to restart.
    public func retryModel() async {
        await queueModelReload(preserveProgressWhileCancelling: true)
    }

    private func queueModelReload(preserveProgressWhileCancelling: Bool) async {
        localReload = requestedLocalReload
        preparedSource = nil
        modelLoadGeneration &+= 1
        let generation = modelLoadGeneration
        clearModelLoadError()
        if !preserveProgressWhileCancelling {
            applyModelState(.idle)
        }

        let previousReload = modelReloadTask
        // Network downloads in FluidAudio are cancellation-aware. Stop a
        // superseded choice immediately, then wait for its orderly teardown
        // before touching the shared Core ML runtime again.
        previousReload?.cancel()
        let reload = Task { @MainActor [weak self] in
            await previousReload?.value
            guard let self,
                  !Task.isCancelled,
                  generation == self.modelLoadGeneration
            else { return }
            _ = await self.cacheRemoval?.result
            guard !Task.isCancelled, generation == self.modelLoadGeneration else { return }
            if preserveProgressWhileCancelling {
                self.applyModelState(.idle)
            }
            await self.performModelReload(generation: generation)
            if generation == self.modelLoadGeneration {
                self.modelReloadTask = nil
                self.localReload = nil
            }
        }
        modelReloadTask = reload
        await waitForLatestReload()
    }

    private func waitForLatestReload() async {
        // A caller such as `start()` must not continue into crash recovery just
        // because its own generation was superseded. Follow the queue until the
        // latest requested model has either become ready or failed.
        while let reload = modelReloadTask {
            await reload.value
        }
    }

    private func performModelReload(generation: UInt64) async {
        // A settings change can arrive while recording or while the decoder is
        // suspended. Keep that dictation on its original resident model.
        await waitForEngineToBecomeIdle()
        guard !Task.isCancelled, generation == modelLoadGeneration else { return }

        let previousEngine = engine
        engine = nil
        await previousEngine?.shutdown()
        residentModel = nil
        guard !Task.isCancelled, generation == modelLoadGeneration else { return }

        let source = usesInjectedEngine ? injectedSource : settings.transcriptionSource
        if source == .cloud {
            // Source changes from Settings or a reopened setup assistant do not go
            // through `start()`. Refresh before building the Cloud engine so it
            // never starts with stale/nil credentials.
            let cloudFailure = await refreshCloudCredentialsIfNeeded(generation: generation)
            guard !Task.isCancelled, generation == modelLoadGeneration else { return }

            await loadModel(generation: generation, source: source, cloudUnavailableReason: cloudFailure)
        } else {
            // On-device and BYOK engines do not need `ProviderFactory.cloudSessionToken`.
            // Refresh Cloud credentials concurrently so slow or offline Cloud HTTP
            // calls never delay local model verification, warmup, or readiness, while
            // still ensuring Cloud cleanup/entitlement credentials are ready before
            // reload completes.
            async let credentials: String? = refreshCloudCredentialsIfNeeded(generation: generation)
            async let model: Void = loadModel(generation: generation, source: source)
            _ = await (credentials, model)
        }
    }

    private func loadModel(
        generation: UInt64,
        source: TranscriptionSource,
        cloudUnavailableReason: String? = nil
    ) async {
        let onState: @Sendable (SpeechModelLoadState) -> Void = { [weak self] state in
            Task { @MainActor in
                guard let self, self.modelLoadGeneration == generation else { return }
                self.applyReportedModelState(state)
            }
        }
        guard !Task.isCancelled, generation == modelLoadGeneration else { return }
        // Settings may have changed while waiting for the old engine to stop.
        localReload = requestedLocalReload
        residentModel = localReload?.model
        // Tests inject `makeEngine`; production goes through the factory, which
        // is the only thing that knows about remote providers.
        let engine = usesInjectedEngine
            ? makeEngine(settings.model, settings.primaryLanguage, onState)
            : ProviderFactory.makeEngine(settings, cloudUnavailableReason: cloudUnavailableReason, onState: onState)
        guard !Task.isCancelled, generation == modelLoadGeneration else { return }
        self.engine = engine
        do {
            try await engine.prepare()
            guard generation == modelLoadGeneration else {
                self.engine = nil
                await engine.shutdown()
                return
            }
            // Don't depend on the engine having reported readiness itself —
            // a successful `prepare()` is the definition of ready.
            preparedSource = source
            applyModelState(.ready)
        } catch {
            guard generation == modelLoadGeneration else {
                self.engine = nil
                await engine.shutdown()
                return
            }
            applyModelState(.failed(error.localizedDescription))
        }
    }

    /// Keeps the model-status HUD in sync with the load that prompted it. A
    /// successful load gets a brief confirmation; a failed load expands into
    /// the normal error treatment rather than leaving an endless progress bar.
    private func applyModelState(_ state: SpeechModelLoadState) {
        updateModelLoadTiming(from: modelState, to: state)
        modelState = state
        if state == .ready { clearModelLoadError() }
        guard phase == .modelLoading else { return }

        switch state {
        case .ready:
            scheduleReset(after: .seconds(1))
        case .failed(let message):
            flashError(
                Localization.coreFormat(
                    "coordinator.modelStatus.failed", fallback: "Speech model failed to load: %@", message
                ),
                isModelLoadError: true
            )
        case .idle, .downloading, .loading:
            break
        }
    }

    /// Delegates to the shared timing policy so the transcription model and
    /// the voice-filter model are measured by exactly the same rules.
    private func updateModelLoadTiming(
        from previousState: SpeechModelLoadState,
        to state: SpeechModelLoadState
    ) {
        modelLoadTiming = SpeechModelLoadTiming.advanced(
            current: modelLoadTiming,
            from: previousState,
            to: state,
            now: modelLoadNow()
        )
    }

    /// Progress callbacks cross actors through an unstructured MainActor task.
    /// A callback queued just before `prepare()` returns can therefore arrive
    /// after the coordinator has authoritatively marked the same load ready or
    /// failed. Terminal completion is sticky until the next generation resets
    /// the state to idle.
    private func applyReportedModelState(_ state: SpeechModelLoadState) {
        switch modelState {
        case .ready, .failed:
            return
        case .idle, .downloading, .loading:
            applyModelState(state)
        }
    }

    // Arm, refusal and editing gates: DictationCoordinator+Private.swift.

    /// Shows `editingRefusal` in the HUD; true means the caller must not open.
    @discardableResult
    public func refuseEditingIfPrivate() -> Bool {
        guard let message = editingRefusal else { return false }
        if !phase.isBusy { phase = .error(message); scheduleReset(after: .seconds(4)) }
        return true
    }

    // MARK: - Hotkey

    /// Feeds a press or release into the pipeline. Called by the hotkey monitor;
    /// exposed so the flow can be driven directly in tests.
    public func handleHotkeyEdge(_ edge: HotkeyEdge) {
        handle(edge)
    }

    /// Capture a command with the existing speech engine, without polishing,
    /// pasting, recording it in history, or staging it for crash recovery.
    @discardableResult
    public func beginCorrectionCapture(completion: @escaping (Result<String, Error>) -> Void) -> Bool {
        guard editingRefusal == nil, !phase.isBusy, activeEngineWork == 0, !isCapturingCorrection, !isApplyingCorrection else { return false }
        correctionGeneration += 1
        correctionCompletion = completion
        isCapturingCorrection = true
        beginRecording()
        guard phase == .recording else {
            correctionCompletion = nil
            isCapturingCorrection = false
            return false
        }
        return true
    }

    public func finishCorrectionCapture() {
        guard isCapturingCorrection, recorder.isRecording else { return }
        machine.reset()
        endRecordingAfterTail()
    }

    public func cancelCorrectionCapture() {
        guard isCapturingCorrection else { return }
        correctionGeneration += 1
        if recorder.isRecording { _ = cancelDictation() }
        finishCorrection(.failure(DictationCorrectionError.cancelled))
    }

    private func finishCorrection(_ result: Result<String, Error>) {
        let completion = correctionCompletion
        correctionCompletion = nil
        isCapturingCorrection = false
        completion?(result)
    }

    public func applyCorrection(_ proposal: DictationCorrectionProposal, to dictation: LastDictation) async throws {
        guard !phase.isBusy, !isApplyingCorrection, activeEngineWork == 0, lastDictation === dictation else {
            throw DictationCorrectionError.stale
        }
        isApplyingCorrection = true
        defer { isApplyingCorrection = false }
        try await dictation.apply(proposal)
        guard lastDictation === dictation else { return }
        lastTranscript = dictation.text
        if let id = dictation.historyID { history.updateCorrectedText(id: id, text: dictation.text) }
    }

    /// Abandons an active capture without transcribing, saving, or inserting
    /// anything. Escape reaches this through `HotkeyMonitor`; the public entry
    /// point also keeps the behavior directly testable without a system event
    /// tap or macOS privacy prompts.
    @discardableResult
    public func cancelDictation() -> Bool {
        guard stageCancellation() else { return false }
        completeStagedCancellation()
        return true
    }

    /// The active event tap must decide whether to swallow Escape before it
    /// returns the event to macOS. Claim the recording immediately, then defer
    /// AVAudioEngine teardown so a long capture cannot stall keyboard delivery.
    private func requestCancellationFromHotkey() -> Bool {
        guard stageCancellation() else { return false }
        Task { @MainActor [weak self] in
            self?.completeStagedCancellation()
        }
        return true
    }

    private func stageCancellation() -> Bool {
        guard !cancellationPending, phase == .recording, recorder.isRecording else { return false }

        resetTask?.cancel()
        stopMetering()
        stopLivePreview()
        machine.reset()
        targetApp = nil
        targetBundleIdentifier = nil
        pasteTarget = nil
        elapsed = 0
        levelHistory = []
        phase = .cancelled
        cancellationPending = true
        return true
    }

    private func completeStagedCancellation() {
        guard cancellationPending else { return }
        cancellationPending = false
        // A cancel can land while we are still listening for the tail of a
        // word. Without this the grace task would outlive the cancellation and
        // hand the abandoned audio to the pipeline.
        tailTask?.cancel()
        recorder.cancel()
        restoreOutput()
        if isCapturingCorrection {
            correctionGeneration += 1
            finishCorrection(.failure(DictationCorrectionError.cancelled))
        }
        let stillArmed = showsStillArmed
        finishEngineWork()
        if stillArmed { flashError(PrivateDictationState.stillArmedMessage) } else { scheduleReset(after: .milliseconds(900)) }
        Log.pipeline.info("dictation cancelled")
    }

    private func handle(_ edge: HotkeyEdge) {
        guard !isCapturingCorrection else { return }
        switch machine.handle(edge) {
        case .start: beginRecording()
        case .stop: endRecordingAfterTail()
        case .none: break
        }
    }

    private func beginRecording() {
        // One dictation at a time. In particular, do not start recording while
        // the previous sentence is still transcribing or being cleaned — and do
        // not cancel an active tail-grace or HUD-reset task for a rejected press.
        guard !phase.isBusy, activeEngineWork == 0, !isApplyingCorrection else {
            machine.reset()
            return
        }

        resetTask?.cancel()
        tailTask?.cancel()

        usage.begin(isPrivate: privateDictation.isArmed, isCorrection: isCapturingCorrection, language: settings.primaryLanguage)
        switch modelState {
        case .ready:
            break
        case .idle, .downloading, .loading:
            // Loading is an expected first-run state, not an error. Leave this
            // phase visible until the engine becomes ready (or fails) so the
            // HUD can show the same live progress as Settings.
            phase = .modelLoading
            machine.reset()
            return
        case .failed:
            usage.fail(.model)
            flashError(modelStatusMessage, isModelLoadError: true)
            machine.reset()
            return
        }

        // Never trigger a system prompt from the hotkey: it steals focus and
        // guarantees that the sentence being spoken is lost. The setup and
        // Settings permission buttons own that interaction.
        guard microphoneAuthorized() else {
            usage.fail(.permission)
            flashError(
                Localization.coreString("coordinator.needsMicrophone", fallback: "Plainsay needs microphone access")
            )
            machine.reset()
            return
        }

        // Re-checked at the press. A refusal records nothing and keeps the arm; it never decays into a normal dictation.
        if privateDictation.isArmed, privateRefusal != nil {
            flashError(PrivateDictationRefusal.refusedMessage)
            machine.reset()
            return
        }
        privateDictation.ephemeral.wipe()

        do {
            try recorder.start()
        } catch {
            usage.fail(.recording)
            // Nothing was recorded, so nothing captured for it may linger.
            targetApp = nil
            targetBundleIdentifier = nil
            pasteTarget = nil
            flashError(error.localizedDescription)
            machine.reset()
            return
        }

        // Captured right after audio capture starts so microphone recording
        // begins immediately on hotkey-down without waiting on Accessibility IPC.
        targetApp = NSWorkspace.shared.frontmostApplication
        if let captureTargetBundleIdentifier {
            targetBundleIdentifier = captureTargetBundleIdentifier()
        } else {
            targetBundleIdentifier = targetApp?.bundleIdentifier
        }
        // A test that wants to exercise the target policy supplies its own.
        // Otherwise nothing is captured under an injected engine, for the same
        // reason the insertion anchor is skipped there: a test process has no
        // business reading, let alone reactivating, whatever window happens to
        // be in front of the machine running the suite.
        if let capturePasteTarget {
            pasteTarget = capturePasteTarget()
        } else {
            pasteTarget = usesInjectedEngine ? nil : FrontmostPasteTarget.capture()
        }

        lastErrorMessage = nil
        lastErrorCameFromModelLoad = false
        lastErrorCameFromHotkey = false
        // Recording boundary: drop cached key presence so a key added or
        // removed outside Plainsay since the last read counts from here. No
        // Keychain read happens now; the first chip render reads lazily.
        settings.refreshCredentialPresence()
        // Frozen for the whole work unit: settings changed while recording
        // apply from the next dictation (entitlement, webmail title and the
        // Polishing provider/key stay live).
        sessionPolicy = .make(
            privacy: privateDictation.beginSession(),
            defaults: sessionDefaults(),
            profile: resolvedProfile(forCorrection: isCapturingCorrection)
        )
        if !sessionPolicy.keepsLastDictation { lastTranscript = nil; lastDictation = nil }
        phase = .recording
        beginEngineWork()
        elapsed = 0
        // Cleared here rather than on stop, so the ribbon stays frozen on the
        // sentence you just spoke while it transcribes.
        levelHistory = []
        playSound("Tink")
        muteOutputIfWanted()
        startMetering()
        startLivePreview()
    }

    func endRecording(reachedMaximumDuration: Bool = false) {
        guard phase == .recording else { return }
        stopMetering()
        stopLivePreview()
        let heldFor = recorder.elapsed
        let samples = recorder.stop()
        restoreOutput()

        if reachedMaximumDuration {
            // The matching key-up (or the next toggle press) belongs to the
            // recording that just ended. Resetting prevents it from stopping
            // or starting an unrelated future dictation.
            machine.reset()
            phase = .recordingLimitReached
            Log.pipeline.info("recording reached the 10-minute limit; processing captured audio")
        }

        let duration = Double(samples.count) / whisperSampleRate
        if isCapturingCorrection {
            if duration < Self.minimumDuration {
                phase = .idle
                finishEngineWork()
                finishCorrection(.failure(DictationCorrectionError.tooShort))
            } else {
                let generation = correctionGeneration
                phase = .transcribing
                Task { await processCorrection(samples, generation: generation) }
            }
            return
        }
        if AudioRecorder.endedMidSpeech(samples) {
            // Logged rather than shown: it is normal to trail off into the
            // last word, and a warning on every dictation would train people
            // to ignore the one that matters.
            Log.pipeline.info(
                "recording ended while speech was still audible after \(duration, format: .fixed(precision: 2), privacy: .public)s — the hotkey was released mid-sentence"
            )
        }
        guard duration >= Self.minimumDuration else {
            if samples.isEmpty, heldFor >= Self.noAudioCaptureThreshold {
                Log.pipeline.error("no audio captured after \(heldFor, format: .fixed(precision: 2), privacy: .public)s hold")
                record(text: "", raw: "", outcome: .tooShort, duration: duration)
                flashError(
                    PrivateDictationState.notice(
                        Localization.coreString(
                            "coordinator.noAudioCaptured",
                            fallback: "No audio was captured from the microphone. Check your input device and try again."
                        ),
                        stillArmed: showsStillArmed
                    )
                )
                finishEngineWork()
                return
            }
            // A stray tap. Say nothing (but P10 if still armed) — leave a trace, because
            // "I definitely spoke and nothing happened" and "the key barely
            // registered" look identical from the outside.
            Log.pipeline.info("discarded \(duration, format: .fixed(precision: 2), privacy: .public)s — below minimum")
            record(text: "", raw: "", outcome: .tooShort, duration: duration)
            if showsStillArmed { flashError(PrivateDictationState.stillArmedMessage) } else { phase = .idle }
            finishEngineWork()
            return
        }

        if !reachedMaximumDuration { phase = .transcribing }
        Task { await process(samples, stoppedAtRecordingLimit: reachedMaximumDuration) }
    }

    /// Stops capture at the recorder's exact sample boundary. Internal rather
    /// than private so the state transition can be tested synchronously,
    /// without making a test wait ten real minutes or race a timer tick.
    @discardableResult
    func enforceRecordingLimitIfNeeded() -> Bool {
        guard phase == .recording,
              recorder.isRecording,
              recorder.hasReachedMaximumDuration
        else { return false }

        tailTask?.cancel()
        endRecording(reachedMaximumDuration: true)
        return true
    }

    // MARK: - Pipeline

    private func process(_ samples: [Float], stoppedAtRecordingLimit: Bool) async {
        defer { finishEngineWork() }
        // On disk before transcription, deleted after. Whatever survives a
        // crash here is a dictation that was never turned into text.
        let staged = sessionPolicy.stagesRecoveryAudio ? pendingAudio.save(samples) : nil
        defer { pendingAudio.discard(staged) }

        await runPipeline(samples, stoppedAtRecordingLimit: stoppedAtRecordingLimit)
    }

    private func processCorrection(_ samples: [Float], generation: Int) async {
        defer {
            finishEngineWork()
            if generation != correctionGeneration, phase == .transcribing { phase = .idle }
        }
        guard generation == correctionGeneration else { return }
        do {
            guard let engine else { throw DictationCorrectionError.emptyCommand }
            let filtered = await applyVoiceFilterIfNeeded(samples)
            guard generation == correctionGeneration else { return }
            let transcript = try await engine.transcribe(samples: filtered, prompt: settings.dictionary.asrPrompt())
            guard generation == correctionGeneration else { return }
            let instruction = sanitizeForInsertion(transcript).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !instruction.isEmpty else { throw DictationCorrectionError.emptyCommand }
            phase = .idle
            targetApp = nil
            pasteTarget = nil
            finishCorrection(.success(instruction))
        } catch {
            guard generation == correctionGeneration else { return }
            phase = .idle
            targetApp = nil
            pasteTarget = nil
            finishCorrection(.failure(error))
        }
    }

    func beginEngineWork() {
        activeEngineWork += 1
    }

    func finishEngineWork() {
        guard activeEngineWork > 0 else { return }
        activeEngineWork -= 1
        guard activeEngineWork == 0 else { return }
        sessionPolicy = .standard
        targetApp = nil
        targetBundleIdentifier = nil
        pasteTarget = nil

        let waiters = engineIdleWaiters
        engineIdleWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func waitForEngineToBecomeIdle() async {
        guard activeEngineWork > 0 else { return }
        await withCheckedContinuation { continuation in
            engineIdleWaiters.append(continuation)
        }
    }

    private func runPipeline(_ samples: [Float], stoppedAtRecordingLimit: Bool) async {
        let duration = Double(samples.count) / whisperSampleRate
        let usageAttempt = usage.attempt(seconds: duration, source: preparedSource)
        defer { usageAttempt.finish() }

        guard let engine else {
            usageAttempt.fail(.model)
            record(text: "", raw: "", outcome: .modelNotReady, duration: duration)
            flashError(Localization.coreString("coordinator.modelNotLoaded", fallback: "Speech model not loaded"))
            return
        }

        // A limit-ended recording stays in its explicit notice phase while it
        // is processed. The pipeline is otherwise identical, and any actual
        // error below still replaces the notice with the normal error state.
        if !stoppedAtRecordingLimit { phase = .transcribing }
        let prompt = sessionPolicy.dictionary.asrPrompt()
        // Filtering happens on the full recording, before transcription and
        // before anything leaves this Mac for a remote/Cloud engine — a
        // second voice in the room is removed here, not redacted afterward.
        let filteredSamples = await applyVoiceFilterIfNeeded(samples)

        let started = Date()
        var transcript: String
        do {
            transcript = try await engine.transcribe(samples: filteredSamples, prompt: prompt)
        } catch {
            usageAttempt.fail(.transcription)
            Log.pipeline.error("transcription failed: \(error.localizedDescription, privacy: .public)")
            record(text: "", raw: "", outcome: .transcriptionFailed, duration: duration)
            flashError(PrivateDictationState.notice(error.localizedDescription, stillArmed: showsStillArmed))
            return
        }
        Log.pipeline.info("""
            transcribed \(duration, format: .fixed(precision: 1), privacy: .public)s audio \
            in \(Date().timeIntervalSince(started), format: .fixed(precision: 2), privacy: .public)s, \
            \(transcript.count, privacy: .public) chars
            """)

        guard !transcript.isEmpty else {
            finishSilentDictation(duration: duration)
            return
        }

        // Local, deterministic, and unconditional: engines that don't accept
        // decoder hints (Parakeet) otherwise have no path to vocabulary
        // corrections at all unless editing happens to catch them too.
        let policy = sessionPolicy
        transcript = policy.dictionary.applyCorrections(to: transcript)

        // A private session or Polishing-Off profile never builds a cleaner: no hosted object, no window-title read.
        if !stoppedAtRecordingLimit, policy.allowsCleanup { phase = .cleaning }
        let dictionary = policy.dictionary
        // The factory reads the key itself; drop cached presence so the chip
        // shown while cleaning agrees with what it just built.
        if policy.allowsCleanup { settings.refreshCredentialPresence() }
        let cleaner = policy.allowsCleanup ? makeCleaner(settings) : NoCleanup()
        let style = policy.allowsCleanup ? resolvedDictationStyle(for: policy) : .plain

        var finalText = transcript
        var usedRaw = false
        do {
            finalText = try await cleaner.clean(transcript, dictionary: dictionary, style: style)
        } catch {
            // Cleanup is best-effort: a failure must never cost the dictation.
            Log.cleanup.error("cleanup failed, using raw transcript: \(error.localizedDescription, privacy: .public)")
            usedRaw = true
            finalText = transcript
        }
        usageAttempt.polishing(attempted: !(cleaner is NoCleanup), failed: usedRaw)

        // Replacement rules: local and exact, after Polishing so the provider
        // saw the text before them, on the stage the user corrects. The set
        // frozen at recording start, not the live one.
        finalText = finalizeDictationText(finalText, rules: policy.replacementRules)
        if policy.privacy == .privateLocal, finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finishSilentDictation(duration: duration)
            return
        }
        if policy.keepsLastDictation { lastTranscript = finalText }

        // Written down *before* the paste is attempted. Insertion is the one
        // step we cannot verify, so the history has to survive its failure.
        let copyOnly = policy.output == .copyOnly
        let historyID = record(
            text: finalText,
            raw: transcript,
            // Copy only: "not pasted" is true, but nothing is left to remind about.
            outcome: copyOnly ? .insertionUnverifiedAcknowledged : usedRaw ? .insertedWithoutCleanup : .inserted,
            duration: duration
        )
        if copyOnly {
            if policy.keepsLastDictation, !finalText.isEmpty {
                lastDictation = LastDictation(text: finalText, target: nil, historyID: historyID)
            }
            copyOnlyToClipboard(finalText)
            return
        }

        let (outcome, anchor) = await insert(finalText)
        usageAttempt.insertion(outcome)
        let verifiedAnchor: DictationInsertionAnchor?
        if policy.keepsLastDictation, outcome.sentPaste, let anchor, await anchor.confirmInsertionAfterPaste(finalText) {
            verifiedAnchor = anchor
        } else {
            verifiedAnchor = nil
        }
        // Commands have a separate pipeline and can never overwrite this target.
        if policy.keepsLastDictation {
            lastDictation = finalText.isEmpty ? nil : LastDictation(text: finalText, target: verifiedAnchor, historyID: historyID)
        }
        let isPrivate = policy.privacy == .privateLocal
        if isPrivate { privateDictation.consume() }
        // Short of a confirmed paste the private text stays on the clipboard; keep one in-memory way back.
        if isPrivate, outcome != .inserted { privateDictation.ephemeral.set(finalText) }

        switch outcome {
        case .insertedUnconfirmed where isPrivate:
            saveToClipboard(historyID: historyID, reason: .nothingFocused)
        case .inserted, .insertedUnconfirmed:
            if policy.writesHistory { history.acknowledgeInsertionIssues() }
            phase = usedRaw ? .insertedRaw : .idle
            scheduleReset()
            playSound("Pop")
        case .noFocusedElement:
            saveToClipboard(historyID: historyID, reason: .nothingFocused)
        case .targetUnavailable(let loss):
            saveToClipboard(historyID: historyID, reason: .targetGone(loss))
        }
    }

    private func finishSilentDictation(duration: Double) {
        Log.pipeline.info("empty transcript — nothing inserted")
        record(text: "", raw: "", outcome: .silence, duration: duration)
        if showsStillArmed { flashError(PrivateDictationState.stillArmedMessage) } else { phase = .idle }
    }

    /// The dictation is on the clipboard and nowhere else, so say so and leave
    /// it on screen long enough to be read.
    private func saveToClipboard(historyID: UUID, reason: Phase.ClipboardFallbackReason) {
        if sessionPolicy.writesHistory { history.updateOutcome(id: historyID, to: .insertionUnverified) }
        lastClipboardResultWasPrivate = sessionPolicy.privacy == .privateLocal
        phase = .savedToClipboard(reason)
        // Longer than the normal reset: this is the one outcome that needs the
        // user to actually read and act on it before it fades.
        scheduleReset(after: .seconds(5))
        playSound("Funk")
    }

    /// Profile "Copy only": never reacquires the target, never sends ⌘V.
    private func copyOnlyToClipboard(_ text: String) {
        defer { targetApp = nil; pasteTarget = nil }
        inserter.copyToClipboard(text, concealed: sessionPolicy.concealsPasteboard)
        let line = PasteDecisionLog.copyOnlyMessage(
            targetBundleIdentifier: sessionPolicy.logsBundleIdentifiers ? targetBundleIdentifier : nil
        )
        Log.insertion.notice("\(line, privacy: .public)")
        phase = .copied
        scheduleReset()
        playSound("Pop")
    }

    @discardableResult
    private func record(text: String, raw: String, outcome: DictationOutcome, duration: Double) -> UUID {
        // One choke point for every History write of a private session.
        guard sessionPolicy.writesHistory else { return UUID() }
        let record = TranscriptRecord(
            text: text,
            rawText: raw,
            outcome: outcome,
            durationSeconds: duration,
            targetApp: targetApp?.bundleIdentifier
        )
        history.add(record)
        return record.id
    }

    /// Puts the dictation where it was aimed, or nowhere at all.
    ///
    /// This used to notice that the user had switched windows mid-dictation,
    /// log it, and paste anyway: "stealing focus back would be more surprising
    /// than a stray paste." With Cloud Polishing in the path that wait is
    /// seconds long, and the stray paste lands in whatever the user moved on
    /// to — somebody else's chat window, the wrong document. So it is the
    /// other way round now: the target is asked for its focus back, and if it
    /// will not come, the dictation waits on the clipboard rather than going
    /// somewhere nobody dictated into.
    private func insert(_ text: String) async -> (outcome: TextInsertionOutcome, anchor: DictationInsertionAnchor?) {
        defer {
            targetApp = nil
            pasteTarget = nil
        }

        let policy = sessionPolicy
        let keepOnClipboard = policy.honorsKeepOnClipboard && settings.keepOnClipboard
        let outcome: TextInsertionOutcome
        let anchor: DictationInsertionAnchor?
        if let pasteTarget, case .keepOnClipboard(let loss) = await pasteTarget.reacquire() {
            inserter.copyToClipboard(text, concealed: policy.concealsPasteboard)
            outcome = .targetUnavailable(loss)
            anchor = nil
        } else {
            // Capture *after* reacquire brings the target back to front, and only when keeping `lastDictation`.
            if policy.keepsLastDictation, !text.isEmpty {
                anchor = captureInsertionAnchorOverride.map { $0() } ?? (usesInjectedEngine ? nil : DictationInsertionAnchor.capture())
            } else {
                anchor = nil
            }
            outcome = await inserter.insert(text, keepOnClipboard: keepOnClipboard, concealed: policy.concealsPasteboard)
        }

        // The app is named because it is the first thing anyone diagnosing
        // "it did not paste" needs, and History already records the same
        // bundle identifier for the same dictation.
        let line = PasteDecisionLog.message(
            outcome: outcome,
            report: pasteTarget?.lastReport,
            targetBundleIdentifier: pasteTarget?.bundleIdentifier ?? targetApp?.bundleIdentifier,
            frontmostBundleIdentifier: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
            keepOnClipboardSetting: keepOnClipboard,
            redactsBundleIdentifiers: !policy.logsBundleIdentifiers
        )
        Log.insertion.notice("\(line, privacy: .public)")
        return (outcome, anchor)
    }

    // MARK: - HUD feed

    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.recorder.isRecording else { return }
                if self.enforceRecordingLimitIfNeeded() { return }
                let level = self.recorder.normalizedLevel
                self.level = level
                self.levelHistory.append(level)
                if self.levelHistory.count > Self.levelHistoryLength {
                    self.levelHistory.removeFirst(self.levelHistory.count - Self.levelHistoryLength)
                }
                self.elapsed = self.recorder.elapsed
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private func stopMetering() {
        meterTask?.cancel()
        meterTask = nil
        level = 0
    }

    /// Re-transcribes the growing recording every couple of seconds so the
    /// HUD can show a rough live readout. Deliberately not streaming ASR
    /// itself: each pass is a fresh full-buffer call through the same engine
    /// `stop()` will use, so a pass still in flight when recording stops
    /// simply finishes first — the engine actor serializes both, adding at
    /// most one preview pass's worth of latency to the real transcription.
    private func startLivePreview() {
        livePreviewText = ""
        guard settings.livePreviewEnabled, preparedSource == .onDevice, settings.transcriptionSource == .onDevice else { return }
        previewTask?.cancel()
        previewTask = Task { @MainActor [weak self] in
            // Paced by what the last pass actually cost, not by a fixed gap.
            //
            // Each pass re-transcribes the whole recording so far, so its cost
            // grows with the recording: a fixed interval is either too slow at
            // the start, when the clip is short and the speaker is watching
            // most closely, or a treadmill later, when passes take longer than
            // the gap between them. Waiting as long as the last pass took
            // keeps the preview at roughly half duty whatever the length.
            var interval = Self.previewInterval
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self,
                      self.phase == .recording, self.recorder.isRecording,
                      let engine = self.engine
                else { return }

                let samples = self.recorder.peek()
                guard Double(samples.count) / whisperSampleRate >= Self.minimumDuration else { continue }

                let prompt = self.sessionPolicy.dictionary.asrPrompt()
                // A preview pass can outlive capture cancellation when the
                // backend is inside non-cancellable model work. Retain engine
                // ownership for the pass itself so a model reload cannot shut
                // it down and start another Core ML load underneath it.
                let started = ContinuousClock.now
                self.beginEngineWork()
                let text = (try? await engine.transcribe(samples: samples, prompt: prompt)) ?? ""
                self.finishEngineWork()
                interval = Self.nextPreviewInterval(afterPassLasting: started.duration(to: .now))

                guard !Task.isCancelled, self.phase == .recording, !text.isEmpty else { continue }
                self.livePreviewText = text
            }
        }
    }

    private func stopLivePreview() {
        previewTask?.cancel()
        previewTask = nil
        livePreviewText = ""
    }

    private func clearModelLoadError() {
        guard lastErrorCameFromModelLoad else { return }
        lastErrorMessage = nil
        lastErrorCameFromModelLoad = false
    }

    private func flashError(_ message: String, isModelLoadError: Bool = false) {
        stopMetering()
        stopLivePreview()
        recorder.cancel()
        restoreOutput()
        lastErrorMessage = message
        lastErrorCameFromModelLoad = isModelLoadError
        lastErrorCameFromHotkey = false
        phase = .error(message)
        scheduleReset(after: .seconds(4))
    }

    private func scheduleReset(after delay: Duration = .seconds(2)) {
        resetTask?.cancel()
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, !self.phase.isBusy else { return }
            self.phase = .idle
        }
    }

    private func playSound(_ name: String) {
        guard settings.playFeedbackSounds else { return }
        NSSound(named: name)?.play()
    }
}
