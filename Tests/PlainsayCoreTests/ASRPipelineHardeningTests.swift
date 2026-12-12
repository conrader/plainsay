import AppKit
import Foundation
import os
import Testing
@testable import PlainsayCore

private final class HardeningTokenStore: CloudTokenStoring, @unchecked Sendable {
    var token: String?
}

@MainActor
private final class SequencePasteTarget: DictationPasteTargeting {
    let bundleIdentifier: String?
    let decision: PasteTargetDecision
    private let onReacquire: @MainActor () -> Void

    init(
        bundleIdentifier: String? = "com.example.editor",
        decision: PasteTargetDecision = .paste,
        onReacquire: @escaping @MainActor () -> Void
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.decision = decision
        self.onReacquire = onReacquire
    }

    func reacquire() async -> PasteTargetDecision {
        onReacquire()
        return decision
    }
}

@MainActor
private final class SequenceInserter: TextInserting {
    private(set) var inserted: [String] = []
    private(set) var copied: [String] = []
    private let onInsert: @MainActor () -> Void

    init(onInsert: @escaping @MainActor () -> Void) {
        self.onInsert = onInsert
    }

    func insert(_ text: String, keepOnClipboard: Bool) async -> TextInsertionOutcome {
        await insert(text, keepOnClipboard: keepOnClipboard, concealed: false)
    }

    func insert(_ text: String, keepOnClipboard: Bool, concealed: Bool) async -> TextInsertionOutcome {
        onInsert()
        inserted.append(text)
        return .inserted
    }

    func copyToClipboard(_ text: String) {
        copyToClipboard(text, concealed: false)
    }

    func copyToClipboard(_ text: String, concealed: Bool) {
        copied.append(text)
    }
}

@Suite("ASR & dictation pipeline hardening", .serialized)
struct ASRPipelineHardeningTests {
    // MARK: - WhisperKitEngine

    @Test("Forced-language retry preserves relaxed decoding after an empty normal pass")
    func forcedLanguageRetryPreservesRelaxedDecoding() async throws {
        struct PassCall: Equatable {
            let relaxed: Bool
            let forceLanguage: String?
        }

        let audible = [Float](repeating: 0.25, count: 16_000)
        var calls: [PassCall] = []

        let transcript = try await WhisperKitEngine.executeTranscribe(
            samples: audible,
            spokenLanguages: ["pl", "en"],
            isEnglishOnly: false
        ) { relaxed, forceLanguage in
            calls.append(PassCall(relaxed: relaxed, forceLanguage: forceLanguage))
            switch calls.count {
            case 1:
                // Normal decoding suppresses an audible utterance.
                return ("", ["en"])
            case 2:
                // Relaxed decoding recovers text, but in an unconfigured language.
                return ("привет мир", ["ru"])
            case 3:
                // Forced retry must keep relaxed=true; otherwise silence suppression returns empty.
                return (relaxed ? "cześć świat" : "", [forceLanguage ?? "pl"])
            default:
                Issue.record("Unexpected extra decode pass")
                return ("", ["pl"])
            }
        }

        #expect(transcript == "cześć świat")
        #expect(calls == [
            PassCall(relaxed: false, forceLanguage: nil),
            PassCall(relaxed: true, forceLanguage: nil),
            PassCall(relaxed: true, forceLanguage: "pl"),
        ])
    }

    @Test("A failed forced retry preserves the prior transcript, including relaxed decoding", arguments: [true, false])
    func failedForcedRetry(relaxed: Bool) async throws {
        var calls = 0
        let text = try await WhisperKitEngine.executeTranscribe(
            samples: [0.25], spokenLanguages: ["pl"], isEnglishOnly: false
        ) { isRelaxed, forced in
            calls += 1
            if relaxed && !isRelaxed { return ("", []) }
            if forced == nil { return ("привет мир", ["ru"]) }
            #expect(forced == "pl")
            #expect(isRelaxed == relaxed)
            throw TranscriptionError.failed("decoder error")
        }
        #expect(calls == (relaxed ? 3 : 2))
        #expect(text == "привет мир")
    }

    @Test("Forced retry propagates both explicit cancellation and a cancelled decoder task", arguments: [true, false])
    func forcedRetryCancellation(explicit: Bool) async {
        let task = Task {
            try await WhisperKitEngine.executeTranscribe(
                samples: [0.25], spokenLanguages: ["pl"], isEnglishOnly: false
            ) { _, forced in
                guard let forced else { return ("привет мир", ["ru"]) }
                #expect(forced == "pl")
                if explicit { throw CancellationError() }
                withUnsafeCurrentTask { $0?.cancel() }
                throw TranscriptionError.failed("decoder stopped")
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("English-only Whisper models never run a redundant forced-language retry pass")
    func englishOnlyModelSkipsLanguageForceRetry() async throws {
        let audible = [Float](repeating: 0.25, count: 16_000)
        var passCount = 0

        let transcript = try await WhisperKitEngine.executeTranscribe(
            samples: audible,
            spokenLanguages: ["pl"],
            isEnglishOnly: true
        ) { _, _ in
            passCount += 1
            return ("Hello world", ["en"])
        }

        #expect(transcript == "Hello world")
        #expect(passCount == 1)
    }

    @Test("Multi-chunk audio detects a wrong language on a later chunk and forces retry")
    func multiChunkWrongLanguageTriggersRetry() async throws {
        let audible = [Float](repeating: 0.25, count: 16_000)
        var forcedLanguages: [String?] = []

        let transcript = try await WhisperKitEngine.executeTranscribe(
            samples: audible,
            spokenLanguages: ["en", "pl"],
            isEnglishOnly: false
        ) { _, forceLanguage in
            forcedLanguages.append(forceLanguage)
            if forceLanguage == nil {
                return ("First chunk ok привет", ["en", "ru"])
            }
            return ("First chunk ok second chunk ok", ["en"])
        }

        #expect(transcript == "First chunk ok second chunk ok")
        #expect(forcedLanguages == [nil, "en"])
    }

    @Test("Prompt token bounding strips special tokens and keeps leading priority tokens")
    func boundedPromptTokensKeepsLeadingTokens() {
        let specialBegin = 50_257
        let raw = [10, specialBegin, 11, specialBegin + 5] + Array(100..<400)
        let bounded = WhisperKitEngine.boundedPromptTokens(
            raw,
            specialTokenBegin: specialBegin,
            maxTokens: WhisperKitEngine.maxPromptTokens
        )

        #expect(bounded.count == WhisperKitEngine.maxPromptTokens)
        #expect(bounded.prefix(4) == [10, 11, 100, 101])
        #expect(bounded.allSatisfy { $0 < specialBegin })
    }

    @Test("WhisperKitEngine returns empty immediately for empty audio and rejects prepare after shutdown")
    func whisperEmptyAudioAndShutdown() async throws {
        let engine = WhisperKitEngine(model: .largeV3Turbo, spokenLanguages: ["en"])
        #expect(try await engine.transcribe(samples: [], prompt: nil) == "")

        await engine.shutdown()
        do {
            try await engine.prepare()
            Issue.record("Expected CancellationError after shutdown")
        } catch is CancellationError {
            // Expected
        }
    }

    // MARK: - ParakeetEngine

    @Test("Parakeet variants use distinct directories and preserve the v3 cache path")
    func parakeetVariantsUseSeparateCaches() {
        let root = URL(fileURLWithPath: "/tmp/plainsay-model-cache")
        let ultra = ParakeetEngine.modelDirectory(for: .ultra, cacheRoot: root)
        let v3 = ParakeetEngine.modelDirectory(for: .v3, cacheRoot: root)

        #expect(v3 == root.appending(path: "parakeet-tdt-0.6b-v3"))
        #expect(ultra == root.appending(path: "parakeet-ultra"))
    }

    // MARK: - TermDictionary

    @Test("Polish ł/Ł and non-decomposing Latin stroke letters fold to ASCII for dictionary matching")
    func polishAndLatinStrokeLettersFold() {
        #expect(TermDictionary.foldedKey("Paweł") == "pawel")
        #expect(TermDictionary.foldedKey("Łódź") == "lodz")
        #expect(TermDictionary.foldedKey("Łukasz") == "lukasz")
        #expect(TermDictionary.foldedKey("Wrocław") == "wroclaw")
        #expect(TermDictionary.foldedKey("Øresund") == "oresund")
        #expect(TermDictionary.foldedKey("Đakovo") == "dakovo")
        #expect(TermDictionary.foldedKey("Işık") == "isik")

        let dictionary = TermDictionary(terms: ["Paweł", "Rafał", "Łódź", "Łukasz", "Wrocław"])
        // Short 4-5 char Polish names have 0 fuzzy edit budget and must match via folding.
        #expect(dictionary.applyCorrections(to: "Spotkanie z Pawel i Rafal w Lodz") == "Spotkanie z Paweł i Rafał w Łódź")
        // Longer Polish names keep their full fuzzy edit budget for genuine ASR typos.
        #expect(dictionary.applyCorrections(to: "Lukash mieszka w Wroclaf") == "Łukasz mieszka w Wrocław")
    }

    // MARK: - DictationCoordinator

    @MainActor
    private func makeCoordinator(
        label: String,
        directory: URL? = nil,
        recorder: FakeRecorder = FakeRecorder(),
        engine: any TranscriptionEngine = FakeEngine(),
        inserter: any TextInserting = FakeInserter(),
        capturePasteTarget: (@MainActor @Sendable () -> (any DictationPasteTargeting)?)? = nil,
        injectedSource: TranscriptionSource = .onDevice
    ) -> (coordinator: DictationCoordinator, settings: PlainsaySettings, history: TranscriptHistory) {
        let base = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsay-hardening-\(label)-\(UUID().uuidString)", isDirectory: true)
        let settings = PlainsaySettings(
            defaults: UserDefaults(suiteName: "plainsay.hardening.\(label).\(UUID().uuidString)")!
        )
        settings.playFeedbackSounds = false
        settings.hotkeyMode = .holdOnly
        let history = TranscriptHistory(directory: base.appendingPathComponent("history", isDirectory: true))
        let pending = PendingAudioStore(directory: base.appendingPathComponent("pending", isDirectory: true))
        let cloud = PlainsayCloudClient(
            baseURL: "https://cloud.invalid.plainsay.tests",
            tokenStore: HardeningTokenStore()
        )
        let coordinator = DictationCoordinator(
            settings: settings,
            history: history,
            pendingAudio: pending,
            cloud: cloud,
            recorder: recorder,
            outputMute: FakeOutputMute(),
            inserter: inserter,
            makeEngine: { _, _, _ in engine },
            makeCleaner: { _ in NoCleanup() },
            microphoneAuthorized: { true },
            capturePasteTarget: capturePasteTarget,
            usesInjectedEngine: true,
            injectedSource: injectedSource
        )
        return (coordinator, settings, history)
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("Insertion anchor captures after paste-target reacquire and is skipped when private or target lost")
    @MainActor
    func insertionAnchorOrderingAndGating() async throws {
        @MainActor
        final class AnchorProbe {
            var events: [String] = []
            var decision: PasteTargetDecision = .paste
        }

        let probe = AnchorProbe()
        let engine = FakeEngine()
        engine.transcript = "ship it"
        let inserter = SequenceInserter { probe.events.append("insert") }

        let (coordinator, _, _) = makeCoordinator(
            label: "anchor-order",
            engine: engine,
            inserter: inserter,
            capturePasteTarget: {
                SequencePasteTarget(decision: probe.decision) {
                    probe.events.append("reacquire")
                }
            }
        )
        coordinator.captureInsertionAnchorOverride = {
            probe.events.append("captureAnchor")
            return nil
        }
        await coordinator.reloadModel()

        // 1. Standard paste: reacquire -> captureAnchor -> insert.
        coordinator.handleHotkeyEdge(.down(at: 0))
        coordinator.handleHotkeyEdge(.up(at: 1))
        try await waitUntil { !coordinator.mayStillWriteHistory && !coordinator.phase.isBusy }
        #expect(probe.events == ["reacquire", "captureAnchor", "insert"])

        // 2. Target unavailable: reacquire returns keepOnClipboard -> never captures anchor or inserts.
        probe.events.removeAll()
        probe.decision = .keepOnClipboard(.notFrontmost)
        coordinator.handleHotkeyEdge(.down(at: 2))
        coordinator.handleHotkeyEdge(.up(at: 3))
        try await waitUntil { !coordinator.mayStillWriteHistory && !coordinator.phase.isBusy }
        #expect(probe.events == ["reacquire"])
        #expect(inserter.copied == ["ship it"])

        // 3. Private dictation: never captures an AX insertion anchor.
        probe.events.removeAll()
        probe.decision = .paste
        #expect(coordinator.armPrivateNextDictation() == nil)
        coordinator.handleHotkeyEdge(.down(at: 4))
        coordinator.handleHotkeyEdge(.up(at: 5))
        try await waitUntil { !coordinator.mayStillWriteHistory && !coordinator.phase.isBusy }
        #expect(probe.events == ["reacquire", "insert"])
    }

    @Test("Interrupted paste never recopies over the user and preserves normal or private recovery", arguments: [true, false])
    @MainActor
    func interruptedPasteRecovery(isPrivate: Bool) async throws {
        let engine = FakeEngine()
        engine.transcript = "ship it"
        let inserter = FakeInserter()
        inserter.outcome = .interrupted(clipboardKept: false)
        let (coordinator, settings, history) = makeCoordinator(label: "interrupted", engine: engine, inserter: inserter)
        await coordinator.reloadModel()
        if isPrivate { #expect(coordinator.armPrivateNextDictation() == nil) }
        coordinator.handleHotkeyEdge(.down(at: 0))
        coordinator.handleHotkeyEdge(.up(at: 1))
        try await waitUntil { !coordinator.mayStillWriteHistory && !coordinator.phase.isBusy }
        #expect(inserter.copied.isEmpty)
        #expect(coordinator.lastErrorMessage != nil)
        #expect(coordinator.privateDictation.ephemeral.hasText == isPrivate)
        if isPrivate {
            #expect(history.records.isEmpty)
            #expect(coordinator.copyableLastDictation == nil)
            coordinator.copyLastDictation()
            #expect(inserter.copied.isEmpty)
        } else {
            #expect(history.records.first?.outcome == .insertionUnverified)
            #expect(coordinator.lastDictation?.text == "ship it")
            settings.historyEnabled = false
            #expect(coordinator.applyHistoryPolicy())
            #expect(coordinator.copyableLastDictation == nil)
            #expect(coordinator.lastTranscript == nil)
        }
    }

    @Test("Interrupted standard paste with History off preserves the newer copy until explicit recovery")
    @MainActor
    func interruptedPasteWithoutHistory() async throws {
        @MainActor
        final class ConcurrentCopyInserter: TextInserting, InsertionPasteboard {
            var changeCount = 0
            var contents = "original"
            var pasteEvents = 0

            func insert(_ text: String, keepOnClipboard: Bool) async -> TextInsertionOutcome {
                await PasteboardTextInserter().insert(
                    text, keepOnClipboard: keepOnClipboard, concealed: false,
                    pasteboard: self, isTrusted: { true }, certaintyProbe: { .confirmed },
                    captureSnapshot: { _ in PasteboardSnapshot(items: []) },
                    sendPaste: { pasteEvents += 1 },
                    sleep: { _ in copyToClipboard("newer copy") }
                )
            }

            func copyToClipboard(_ text: String) {
                writeDictation(text, concealed: false)
            }

            func writeDictation(_ text: String, concealed: Bool) {
                #expect(!concealed)
                contents = text
                changeCount += 1
            }

            func restoreSnapshot(_ snapshot: PasteboardSnapshot) {
                Issue.record("Must not restore over a newer copy")
            }
        }

        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let engine = FakeEngine()
        engine.transcript = "ship it"
        let inserter = ConcurrentCopyInserter()
        defer { try? FileManager.default.removeItem(at: base) }
        let (coordinator, settings, history) = makeCoordinator(
            label: "interrupted-no-history", directory: base, engine: engine, inserter: inserter
        )
        settings.historyEnabled = false
        #expect(coordinator.applyHistoryPolicy())
        await coordinator.reloadModel()
        coordinator.handleHotkeyEdge(.down(at: 0))
        coordinator.handleHotkeyEdge(.up(at: 1))
        try await waitUntil { !coordinator.mayStillWriteHistory && !coordinator.phase.isBusy }

        #expect(coordinator.lastErrorMessage != nil)
        #expect(inserter.contents == "newer copy")
        #expect(coordinator.copyableLastDictation == "ship it")
        coordinator.copyLastDictation()
        #expect(inserter.contents == "ship it")
        #expect(inserter.pasteEvents == 0)
        #expect(history.records.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("history/history.json").path))
        #expect(coordinator.clearAllStoredDictations())
        #expect(coordinator.copyableLastDictation == nil)
    }

    @Test("Duplicate endRecording before pipeline starts cannot corrupt sessionPolicy or engine work count")
    @MainActor
    func duplicateEndRecordingDoesNotCorruptWorkUnit() async throws {
        let engine = FakeEngine()
        engine.transcript = "secret note"
        let inserter = FakeInserter()
        let (coordinator, _, history) = makeCoordinator(
            label: "double-end-recording",
            engine: engine,
            inserter: inserter
        )
        await coordinator.reloadModel()

        #expect(coordinator.armPrivateNextDictation() == nil)
        coordinator.handleHotkeyEdge(.down(at: 0))
        #expect(coordinator.phase == .recording)
        #expect(coordinator.sessionPolicy.privacy == .privateLocal)

        // End recording twice synchronously before the async pipeline Task begins.
        coordinator.endRecording()
        #expect(coordinator.phase == .transcribing)
        coordinator.endRecording()

        // Policy must remain private until the queued pipeline finishes, and no .tooShort record may appear.
        #expect(coordinator.sessionPolicy.privacy == .privateLocal)
        #expect(coordinator.mayStillWriteHistory)

        try await waitUntil { !coordinator.mayStillWriteHistory && !coordinator.phase.isBusy }
        #expect(inserter.inserted == ["secret note"])
        #expect(history.records.isEmpty)
        #expect(coordinator.sessionPolicy == .standard)
    }

    @Test("Voice filter reload recovers from failure and ignores delayed callbacks from disabled instances")
    @MainActor
    func voiceFilterReloadRecoveryAndGenerationGuard() async throws {
        struct SimulatedFailure: LocalizedError {
            var errorDescription: String? { "offline" }
        }

        let (coordinator, settings, _) = makeCoordinator(label: "voice-filter-lifecycle")
        settings.voiceFilterEnabled = true

        let attempt = OSAllocatedUnfairLock(initialState: 0)
        let hold = TestHold()
        coordinator.makeVoiceFilter = { onStateChange in
            let current = attempt.withLock { count -> Int in
                count += 1
                return count
            }
            if current == 1 {
                return VoiceFilterEngine(onStateChange: onStateChange) { _ in
                    throw SimulatedFailure()
                }
            }
            if current == 2 {
                return VoiceFilterEngine(onStateChange: onStateChange) { report in
                    report(.downloading(completedFiles: 1, totalFiles: 2), 0.5)
                    await hold.wait()
                    report(.compiling(modelName: "diarizer"), 1.0)
                }
            }
            return VoiceFilterEngine(onStateChange: onStateChange) { report in
                report(.downloading(completedFiles: 2, totalFiles: 2), 1.0)
            }
        }

        // 1. First load fails -> engine slot is cleared so retry is possible, and failed state is not clobbered by shutdown().
        await coordinator.reloadVoiceFilterIfNeeded()
        for _ in 0..<10 { await Task.yield() }
        #expect(coordinator.voiceFilter == nil)
        if case .failed = coordinator.voiceFilterState {
            // Expected
        } else {
            Issue.record("Expected failed voiceFilterState, got \(coordinator.voiceFilterState)")
        }

        // 2. Retry starts a second load; disabling mid-load supersedes it and ignores late callbacks.
        let secondLoad = Task { await coordinator.reloadVoiceFilterIfNeeded() }
        try await hold.waitUntilEntered()
        settings.voiceFilterEnabled = false
        await coordinator.reloadVoiceFilterIfNeeded()
        #expect(coordinator.voiceFilter == nil)
        #expect(coordinator.voiceFilterState == .idle)

        hold.release()
        await secondLoad.value
        for _ in 0..<10 { await Task.yield() }
        #expect(coordinator.voiceFilter == nil)
        #expect(coordinator.voiceFilterState == .idle)

        // 3. Re-enabling loads cleanly to .ready.
        settings.voiceFilterEnabled = true
        await coordinator.reloadVoiceFilterIfNeeded()
        for _ in 0..<10 { await Task.yield() }
        #expect(coordinator.voiceFilter != nil)
        #expect(coordinator.voiceFilterState == .ready)
    }

    @Test("Live preview never runs when the prepared engine is not on-device")
    @MainActor
    func livePreviewBlockedForNonOnDevicePreparedSource() async throws {
        let engine = FakeEngine()
        engine.transcript = "cloud text"
        let (coordinator, settings, _) = makeCoordinator(
            label: "live-preview-cloud",
            engine: engine,
            injectedSource: .cloud
        )
        settings.livePreviewEnabled = true
        settings.transcriptionSource = .cloud
        await coordinator.reloadModel()

        // Simulate setting flipped to .onDevice before reloadModel() runs: preparedSource is still .cloud.
        settings.transcriptionSource = .onDevice

        let previousInterval = DictationCoordinator.previewInterval
        DictationCoordinator.previewInterval = .milliseconds(10)
        defer { DictationCoordinator.previewInterval = previousInterval }

        coordinator.handleHotkeyEdge(.down(at: 0))
        try await Task.sleep(for: .milliseconds(60))
        #expect(engine.receivedSampleCount == 0)
        #expect(coordinator.livePreviewText.isEmpty)
        #expect(coordinator.cancelDictation())
    }

    // MARK: - Permissions

    @Test("Overlapping prompt activations restore the original activation policy only once all complete")
    @MainActor
    func overlappingPromptActivationsRestoreOriginalPolicy() {
        let coordinator = Permission.PromptActivationCoordinator()
        var currentPolicy: NSApplication.ActivationPolicy = .accessory
        var policyWrites: [NSApplication.ActivationPolicy] = []
        var activateCount = 0

        coordinator.enter(
            readPolicy: { currentPolicy },
            setPolicy: {
                currentPolicy = $0
                policyWrites.append($0)
            },
            activate: { activateCount += 1 }
        )
        #expect(currentPolicy == .regular)
        #expect(activateCount == 1)

        // Second overlapping request observes .regular currently active, but must not overwrite saved .accessory.
        coordinator.enter(
            readPolicy: { currentPolicy },
            setPolicy: {
                currentPolicy = $0
                policyWrites.append($0)
            },
            activate: { activateCount += 1 }
        )
        #expect(currentPolicy == .regular)
        #expect(activateCount == 2)

        // First finishes: still one prompt active, so stay .regular.
        coordinator.leave {
            currentPolicy = $0
            policyWrites.append($0)
        }
        #expect(currentPolicy == .regular)

        // Second finishes: restores original .accessory, not .regular.
        coordinator.leave {
            currentPolicy = $0
            policyWrites.append($0)
        }
        #expect(currentPolicy == .accessory)
        #expect(policyWrites == [.regular, .accessory])
    }

    @Test("PermissionStatus.init clears canStillPrompt for already-granted permissions just like refresh()")
    @MainActor
    func permissionStatusInitMatchesRefreshForGrantedPermissions() {
        let status = PermissionStatus(
            isGranted: { $0 == .accessibility },
            canStillPrompt: { _ in true }
        )
        #expect(status.isGranted(.accessibility))
        #expect(!status.canStillPrompt(.accessibility))
        #expect(status.canStillPrompt(.microphone))
        #expect(status.canStillPrompt(.inputMonitoring))
    }
}
