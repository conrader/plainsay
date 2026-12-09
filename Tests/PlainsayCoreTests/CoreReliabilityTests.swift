import Foundation
import Testing
@testable import PlainsayCore

private final class ReliabilityUnsignedTokenStore: CloudTokenStoring, @unchecked Sendable {
    var token: String?
}

@MainActor
private final class WeakPasteTargetBox {
    weak var target: FakePasteTarget?
}

@Suite("Core reliability — Coordinator lifecycle", .serialized)
@MainActor
struct CoordinatorReliabilityTests {
    private func temporaryDirectory(_ label: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsay-reliability-\(label)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func isolatedSettings(_ label: String) -> PlainsaySettings {
        let settings = PlainsaySettings(
            defaults: UserDefaults(suiteName: "plainsay.reliability.\(label).\(UUID().uuidString)")!
        )
        settings.playFeedbackSounds = false
        settings.hotkeyMode = .holdOnly
        return settings
    }

    private func offlineCloudClient() -> PlainsayCloudClient {
        PlainsayCloudClient(
            baseURL: "https://cloud.invalid.plainsay.tests",
            tokenStore: ReliabilityUnsignedTokenStore()
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for coordinator condition")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("Pressing the hotkey during tail grace does not cancel tail completion or deadlock recording")
    func hotkeyPressDuringTailGraceDoesNotDeadlockRecording() async throws {
        let recorder = FakeRecorder()
        recorder.duration = 1.0
        recorder.endsMidWord = true
        let engine = FakeEngine()
        engine.transcript = "hello world"
        let inserter = FakeInserter()

        let coordinator = DictationCoordinator(
            settings: isolatedSettings("tail-grace-hotkey"),
            history: TranscriptHistory(directory: temporaryDirectory("tail-history")),
            pendingAudio: PendingAudioStore(directory: temporaryDirectory("tail-pending")),
            cloud: offlineCloudClient(),
            recorder: recorder,
            outputMute: FakeOutputMute(),
            inserter: inserter,
            makeEngine: { _, _, _ in engine },
            makeCleaner: { _ in NoCleanup() },
            microphoneAuthorized: { true },
            usesInjectedEngine: true
        )
        coordinator.maximumTailGrace = .milliseconds(120)
        coordinator.tailPollInterval = .milliseconds(15)
        await coordinator.reloadModel()

        // Start recording, then release mid-word to enter tail grace.
        coordinator.handleHotkeyEdge(.down(at: 0))
        #expect(coordinator.phase == .recording)
        #expect(recorder.isRecording)

        coordinator.handleHotkeyEdge(.up(at: 1.0))
        // Still recording while waiting out the tail grace window.
        #expect(coordinator.phase == .recording)
        #expect(recorder.isRecording)

        // A stray or eager hotkey press during tail grace must be rejected
        // without cancelling the active tail task.
        coordinator.handleHotkeyEdge(.down(at: 1.02))
        coordinator.handleHotkeyEdge(.up(at: 1.04))

        try await waitUntil { inserter.inserted == ["hello world"] && coordinator.phase == .idle }

        #expect(inserter.inserted == ["hello world"])
        #expect(!recorder.isRecording)
        #expect(coordinator.phase == .idle)
        #expect(!coordinator.mayStillWriteHistory)

        // Proves activeEngineWork returned to 0 and model reloads are not blocked.
        await coordinator.reloadModel()
        #expect(coordinator.modelState == .ready)
    }

    @Test("stop() cancels tail grace, resets level, and releases the captured paste target")
    func stopCancelsTailGraceResetsLevelAndReleasesPasteTarget() async throws {
        let recorder = FakeRecorder()
        recorder.duration = 1.0
        recorder.normalizedLevel = 0.75
        recorder.endsMidWord = true
        let engine = FakeEngine()
        engine.transcript = "should not transcribe"
        let inserter = FakeInserter()
        let box = WeakPasteTargetBox()

        let coordinator = DictationCoordinator(
            settings: isolatedSettings("stop-cleanup"),
            history: TranscriptHistory(directory: temporaryDirectory("stop-history")),
            pendingAudio: PendingAudioStore(directory: temporaryDirectory("stop-pending")),
            cloud: offlineCloudClient(),
            recorder: recorder,
            outputMute: FakeOutputMute(),
            inserter: inserter,
            makeEngine: { _, _, _ in engine },
            makeCleaner: { _ in NoCleanup() },
            microphoneAuthorized: { true },
            capturePasteTarget: {
                let target = FakePasteTarget(bundleIdentifier: "com.example.notes")
                box.target = target
                return target
            },
            usesInjectedEngine: true
        )
        coordinator.maximumTailGrace = .milliseconds(250)
        coordinator.tailPollInterval = .milliseconds(15)
        await coordinator.reloadModel()

        coordinator.handleHotkeyEdge(.down(at: 0))
        try await waitUntil { coordinator.level > 0 }
        #expect(box.target != nil)

        // Enter tail grace, then stop the coordinator before tail grace expires.
        coordinator.handleHotkeyEdge(.up(at: 1.0))
        #expect(coordinator.phase == .recording)

        coordinator.stop()

        #expect(coordinator.phase == .idle)
        #expect(coordinator.level == 0)
        #expect(!recorder.isRecording)
        #expect(!coordinator.mayStillWriteHistory)
        #expect(box.target == nil)

        // Wait past the grace window and confirm the cancelled tail task never fired.
        try await Task.sleep(for: .milliseconds(150))
        #expect(inserter.inserted.isEmpty)
        #expect(engine.receivedSampleCount == 0)
    }

    @Test("Too-short and failed dictations release the captured paste target")
    func earlyExitPathsReleasePasteTarget() async throws {
        let recorder = FakeRecorder()
        let engine = FakeEngine()
        let inserter = FakeInserter()
        let box = WeakPasteTargetBox()

        let coordinator = DictationCoordinator(
            settings: isolatedSettings("early-exit-target"),
            history: TranscriptHistory(directory: temporaryDirectory("early-exit-history")),
            pendingAudio: PendingAudioStore(directory: temporaryDirectory("early-exit-pending")),
            cloud: offlineCloudClient(),
            recorder: recorder,
            outputMute: FakeOutputMute(),
            inserter: inserter,
            makeEngine: { _, _, _ in engine },
            makeCleaner: { _ in NoCleanup() },
            microphoneAuthorized: { true },
            capturePasteTarget: {
                let target = FakePasteTarget(bundleIdentifier: "com.example.editor")
                box.target = target
                return target
            },
            usesInjectedEngine: true
        )
        await coordinator.reloadModel()

        // 1. Too-short recording exits early in endRecording().
        recorder.duration = 0.05
        coordinator.handleHotkeyEdge(.down(at: 0))
        #expect(box.target != nil)
        coordinator.handleHotkeyEdge(.up(at: 0.05))
        #expect(coordinator.phase == .idle)
        #expect(box.target == nil)

        // 2. Transcription failure exits early in runPipeline().
        recorder.duration = 1.0
        engine.error = TranscriptionError.failed("simulated failure")
        coordinator.handleHotkeyEdge(.down(at: 1.0))
        #expect(box.target != nil)
        coordinator.handleHotkeyEdge(.up(at: 2.0))

        try await waitUntil {
            !coordinator.mayStillWriteHistory
                && coordinator.phase != .recording
                && coordinator.phase != .transcribing
        }
        #expect(box.target == nil)
        #expect(inserter.inserted.isEmpty)
    }

    @Test("Recording starts before paste target capture and skips target capture when start fails")
    func recordingStartsBeforePasteTargetCapture() async throws {
        final class StartOrderRecorder: AudioRecording {
            var isRecording = false
            var normalizedLevel: Float = 0
            var elapsed: TimeInterval = 0
            var shouldFailStart = false
            var onStart: (() -> Void)?
            func start() throws {
                onStart?()
                if shouldFailStart { throw AudioRecorderError.noInputDevice }
                isRecording = true
            }
            func stop() -> [Float] { isRecording = false; return [] }
            func cancel() { isRecording = false }
            func peek() -> [Float] { [] }
        }

        let recorder = StartOrderRecorder()
        let engine = FakeEngine()
        var events: [String] = []
        recorder.onStart = { events.append("recorder.start") }

        let coordinator = DictationCoordinator(
            settings: isolatedSettings("start-order"),
            history: TranscriptHistory(directory: temporaryDirectory("start-order-history")),
            pendingAudio: PendingAudioStore(directory: temporaryDirectory("start-order-pending")),
            cloud: offlineCloudClient(),
            recorder: recorder,
            outputMute: FakeOutputMute(),
            inserter: FakeInserter(),
            makeEngine: { _, _, _ in engine },
            makeCleaner: { _ in NoCleanup() },
            microphoneAuthorized: { true },
            capturePasteTarget: {
                events.append("capturePasteTarget")
                return FakePasteTarget(bundleIdentifier: "com.example.notes")
            },
            usesInjectedEngine: true
        )
        await coordinator.reloadModel()

        recorder.shouldFailStart = true
        coordinator.handleHotkeyEdge(.down(at: 0))
        #expect(events == ["recorder.start"])
        #expect(coordinator.phase != .recording)

        events.removeAll()
        recorder.shouldFailStart = false
        coordinator.handleHotkeyEdge(.down(at: 1))
        #expect(events == ["recorder.start", "capturePasteTarget"])
        #expect(coordinator.phase == .recording)
        coordinator.stop()
    }
}

@Suite("Core reliability — Pending audio corrupt files")
struct PendingAudioCorruptionTests {
    private func temporaryDirectory(_ label: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsay-pending-corrupt-\(label)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("load() returns nil instead of crashing on truncated or non-Float32-aligned .f32 files")
    func loadReturnsNilForTruncatedFiles() throws {
        let dir = temporaryDirectory("truncated")
        let store = PendingAudioStore(directory: dir)

        for byteCount in [1, 2, 3, 5, 7] {
            let url = dir.appendingPathComponent("corrupt-\(byteCount).f32")
            try Data(repeating: 0xAB, count: byteCount).write(to: url)
            #expect(store.load(url) == nil)
        }

        let validSamples: [Float] = [0.25, -0.5, 0.75]
        let validURL = try #require(store.save(validSamples))
        #expect(store.load(validURL) == validSamples)
    }

    @Test("recoverInterruptedAudio discards corrupt .f32 files and still recovers valid audio")
    @MainActor
    func recoverInterruptedAudioDiscardsCorruptAndRecoversValid() async throws {
        let pendingDir = temporaryDirectory("recover-pending")
        let store = PendingAudioStore(directory: pendingDir)

        // Write a corrupt 5-byte .f32 file that previously crashed load() on launch.
        let corruptURL = pendingDir.appendingPathComponent("corrupt.f32")
        try Data([0x01, 0x02, 0x03, 0x04, 0x05]).write(to: corruptURL)

        // Write a valid 1-second recording beside it.
        let validSamples = [Float](repeating: 0.1, count: Int(whisperSampleRate))
        _ = try #require(store.save(validSamples))

        let settings = PlainsaySettings(
            defaults: UserDefaults(suiteName: "plainsay.reliability.recover.\(UUID().uuidString)")!
        )
        settings.playFeedbackSounds = false
        let history = TranscriptHistory(directory: temporaryDirectory("recover-history"))
        let engine = FakeEngine()
        engine.transcript = "recovered text"

        let coordinator = DictationCoordinator(
            settings: settings,
            history: history,
            pendingAudio: store,
            cloud: PlainsayCloudClient(
                baseURL: "https://cloud.invalid.plainsay.tests",
                tokenStore: ReliabilityUnsignedTokenStore()
            ),
            recorder: FakeRecorder(),
            outputMute: FakeOutputMute(),
            inserter: FakeInserter(),
            makeEngine: { _, _, _ in engine },
            makeCleaner: { _ in NoCleanup() },
            microphoneAuthorized: { true },
            usesInjectedEngine: true
        )
        await coordinator.reloadModel()

        await coordinator.recoverInterruptedAudio()

        #expect(store.recoverable().isEmpty)
        #expect(history.records.count == 1)
        #expect(history.records.first?.text == "recovered text")
        #expect(history.records.first?.outcome == .recovered)
    }
}

@Suite("Core reliability — Remote Whisper & TextSanitizer", .serialized)
struct RemoteWhisperAndSanitizerTests {
    @Test("RemoteWhisperEngine omits empty language field while preserving non-empty language")
    func remoteWhisperOmitsEmptyLanguageField() async throws {
        let host = "remote-whisper-lang-\(UUID().uuidString).plainsay.test"
        MockURLProtocol.reset(host: host)
        MockURLProtocol.respond(host: host, json: #"{"text":"hello"}"#)

        let emptyLangEngine = RemoteWhisperEngine(
            baseURL: "https://\(host)/v1",
            apiKey: "test-key",
            model: "whisper-1",
            language: "",
            session: MockURLProtocol.session()
        )
        let first = try await emptyLangEngine.transcribe(samples: [0.1, -0.1, 0.2], prompt: nil)
        #expect(first == "hello")

        let emptyLangBody = String(decoding: try #require(MockURLProtocol.lastBody(for: host)), as: UTF8.self)
        #expect(!emptyLangBody.contains("name=\"language\""))

        MockURLProtocol.reset(host: host)
        let polishEngine = RemoteWhisperEngine(
            baseURL: "https://\(host)/v1",
            apiKey: "test-key",
            model: "whisper-1",
            language: "pl",
            session: MockURLProtocol.session()
        )
        let second = try await polishEngine.transcribe(samples: [0.1, -0.1, 0.2], prompt: nil)
        #expect(second == "hello")

        let polishBody = String(decoding: try #require(MockURLProtocol.lastBody(for: host)), as: UTF8.self)
        #expect(polishBody.contains("name=\"language\"\r\n\r\npl"))
    }

    @Test("sanitizeForInsertion keeps newlines and tabs while stripping C0/C1 control characters")
    func sanitizeForInsertionStripsControls() {
        let input = "Hello\tworld\nLine 2\u{00}\u{1B}[31m\r\u{7F}\u{85}!"
        #expect(sanitizeForInsertion(input) == "Hello\tworld\nLine 2[31m!")
        #expect(sanitizeForInsertion("Plain text ąęśćżźółń") == "Plain text ąęśćżźółń")
    }
}
