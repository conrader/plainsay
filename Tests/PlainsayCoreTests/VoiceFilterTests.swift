import FluidAudio
import Foundation
import Testing
@testable import PlainsayCore

@Suite("Voice filter settings")
@MainActor
struct VoiceFilterSettingsTests {
    @Test("Off and unenrolled by default")
    func defaultsToOff() {
        let settings = PlainsaySettings(
            defaults: UserDefaults(suiteName: "plainsay.voice.\(UUID().uuidString)")!
        )
        #expect(settings.voiceFilterEnabled == false)
        #expect(settings.voiceEmbedding == nil)
    }

    @Test("An enrolled embedding persists across relaunch")
    func embeddingPersists() {
        let suiteName = "plainsay.voice.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let settings = PlainsaySettings(defaults: defaults)

        let embedding: [Float] = (0..<256).map { Float($0) / 256 }
        settings.voiceEmbedding = embedding
        settings.voiceFilterEnabled = true

        let reloaded = PlainsaySettings(defaults: defaults)
        #expect(reloaded.voiceEmbedding == embedding)
        #expect(reloaded.voiceFilterEnabled == true)
    }
}

@Suite("Voice enrollment recorder lifecycle")
@MainActor
struct VoiceEnrollmentRecorderLifecycleTests {
    final class SpyRecorder: AudioRecording {
        var isRecording = false
        var normalizedLevel: Float = 0
        var elapsed: TimeInterval = 0
        var startCount = 0
        var stopCount = 0
        var cancelCount = 0
        var startError: (any Error)?
        var stopSamples: [Float] = []

        func start() throws {
            startCount += 1
            if let startError { throw startError }
            isRecording = true
        }

        func stop() -> [Float] {
            stopCount += 1
            isRecording = false
            return stopSamples
        }

        func cancel() {
            cancelCount += 1
            isRecording = false
        }

        func peek() -> [Float] { stopSamples }
    }

    @MainActor
    final class FactoryBox {
        var calls = 0
        var lastCreated: SpyRecorder?
        weak var weakRecorder: SpyRecorder?
        var nextStartError: (any Error)?

        func make(retainStrongly: Bool = false) -> SpyRecorder {
            calls += 1
            let recorder = SpyRecorder()
            recorder.startError = nextStartError
            weakRecorder = recorder
            if retainStrongly {
                lastCreated = recorder
            }
            return recorder
        }
    }

    @Test("Default VoiceEnrollment() does not eagerly allocate a recorder")
    func defaultInitDefersAllocation() async throws {
        let enrollment = VoiceEnrollment()
        #expect(!enrollment.hasActiveRecorder)
        #expect(!enrollment.isRecording)

        enrollment.cancel()
        #expect(!enrollment.hasActiveRecorder)

        let embedding = try await enrollment.stopAndExtractEmbedding()
        #expect(embedding == nil)
        #expect(!enrollment.hasActiveRecorder)
    }

    @Test("Factory is not invoked on init, idle cancel, or refused microphone")
    func factoryNotInvokedUntilStartAuthorized() async throws {
        let box = FactoryBox()
        let enrollment = VoiceEnrollment(
            makeRecorder: { box.make() },
            requestMicrophone: { false }
        )

        #expect(box.calls == 0)
        #expect(!enrollment.hasActiveRecorder)

        enrollment.cancel()
        #expect(box.calls == 0)

        let embedding = try await enrollment.stopAndExtractEmbedding()
        #expect(embedding == nil)
        #expect(box.calls == 0)

        await #expect(throws: AudioRecorderError.self) {
            try await enrollment.start()
        }
        #expect(box.calls == 0)
        #expect(!enrollment.isRecording)
        #expect(!enrollment.hasActiveRecorder)
    }

    @Test("Starting creates the recorder on demand; cancel and restart recreate cleanly")
    func startCancelRestartLifecycle() async throws {
        let box = FactoryBox()
        let enrollment = VoiceEnrollment(
            makeRecorder: { box.make(retainStrongly: true) },
            requestMicrophone: { true }
        )

        #expect(box.calls == 0)

        // First start creates and retains a recorder.
        try await enrollment.start()
        #expect(box.calls == 1)
        #expect(enrollment.isRecording)
        #expect(enrollment.hasActiveRecorder)
        let first = try #require(box.lastCreated)
        #expect(first.startCount == 1)
        #expect(first.isRecording)

        // Cancel stops and releases the lazily created recorder.
        box.lastCreated = nil
        enrollment.cancel()
        #expect(!enrollment.isRecording)
        #expect(!enrollment.hasActiveRecorder)
        #expect(first.cancelCount == 1)
        #expect(!first.isRecording)

        // Restart allocates a fresh recorder cleanly.
        try await enrollment.start()
        #expect(box.calls == 2)
        #expect(enrollment.isRecording)
        #expect(enrollment.hasActiveRecorder)
        let second = try #require(box.lastCreated)
        #expect(second !== first)
        #expect(second.startCount == 1)

        enrollment.cancel()
        #expect(!enrollment.hasActiveRecorder)
        #expect(second.cancelCount == 1)
    }

    @Test("Lazily created recorder is deallocated after cancel and stop")
    func lazyRecorderIsReleasedAfterCancelAndStop() async throws {
        let box = FactoryBox()
        let enrollment = VoiceEnrollment(
            makeRecorder: { box.make() },
            requestMicrophone: { true }
        )

        try await enrollment.start()
        #expect(box.weakRecorder != nil)
        enrollment.cancel()
        #expect(!enrollment.hasActiveRecorder)
        #expect(box.weakRecorder == nil)

        try await enrollment.start()
        #expect(box.weakRecorder != nil)
        let embedding = try await enrollment.stopAndExtractEmbedding()
        #expect(embedding == nil)
        #expect(!enrollment.hasActiveRecorder)
        #expect(!enrollment.isRecording)
        #expect(box.weakRecorder == nil)
    }

    @Test("Failed start releases the lazily created recorder")
    func failedStartReleasesLazyRecorder() async {
        let box = FactoryBox()
        box.nextStartError = AudioRecorderError.noInputDevice
        let enrollment = VoiceEnrollment(
            makeRecorder: { box.make() },
            requestMicrophone: { true }
        )

        await #expect(throws: AudioRecorderError.self) {
            try await enrollment.start()
        }
        #expect(!enrollment.isRecording)
        #expect(!enrollment.hasActiveRecorder)
        #expect(box.weakRecorder == nil)
    }

    @Test("Cancel during microphone prompt prevents allocating or starting a recorder")
    func cancelDuringMicPromptSkipsAllocation() async throws {
        @MainActor
        final class PromptGate {
            var continuation: CheckedContinuation<Bool, Never>?
        }

        let box = FactoryBox()
        let gate = PromptGate()
        let enrollment = VoiceEnrollment(
            makeRecorder: { box.make() },
            requestMicrophone: {
                await withCheckedContinuation { continuation in
                    gate.continuation = continuation
                }
            }
        )

        let startTask = Task { try await enrollment.start() }
        // Yield until `start()` suspends inside `requestMicrophone()`.
        while gate.continuation == nil {
            await Task.yield()
        }

        enrollment.cancel()
        gate.continuation?.resume(returning: true)
        try await startTask.value

        #expect(box.calls == 0)
        #expect(!enrollment.isRecording)
        #expect(!enrollment.hasActiveRecorder)
    }

    @Test("Injected recorder stays attached and works identically across cycles")
    func injectedRecorderPreservedAcrossCycles() async throws {
        let injected = SpyRecorder()
        let enrollment = VoiceEnrollment(
            recorder: injected,
            requestMicrophone: { true }
        )

        #expect(enrollment.hasActiveRecorder)

        try await enrollment.start()
        #expect(enrollment.isRecording)
        #expect(injected.startCount == 1)

        enrollment.cancel()
        #expect(!enrollment.isRecording)
        #expect(injected.cancelCount == 1)
        #expect(enrollment.hasActiveRecorder)

        try await enrollment.start()
        #expect(enrollment.isRecording)
        #expect(injected.startCount == 2)

        let embedding = try await enrollment.stopAndExtractEmbedding()
        #expect(embedding == nil)
        #expect(!enrollment.isRecording)
        #expect(injected.stopCount == 1)
        #expect(enrollment.hasActiveRecorder)
    }

    @Test("Cancelling the start task during microphone prompt prevents allocating or starting a recorder")
    func taskCancelDuringMicPromptSkipsAllocation() async {
        @MainActor
        final class PromptGate {
            var continuation: CheckedContinuation<Bool, Never>?
        }

        let box = FactoryBox()
        let gate = PromptGate()
        let enrollment = VoiceEnrollment(
            makeRecorder: { box.make() },
            requestMicrophone: {
                await withCheckedContinuation { continuation in
                    gate.continuation = continuation
                }
            }
        )

        let startTask = Task { try await enrollment.start() }
        while gate.continuation == nil {
            await Task.yield()
        }

        startTask.cancel()
        gate.continuation?.resume(returning: true)
        await #expect(throws: CancellationError.self) {
            try await startTask.value
        }

        #expect(box.calls == 0)
        #expect(!enrollment.isRecording)
        #expect(!enrollment.hasActiveRecorder)
    }
}

@Suite("Voice filter engine lifecycle")
struct VoiceFilterEngineLifecycleTests {
    private actor DownloadGate {
        var calls = 0
        private var startWaiter: CheckedContinuation<Void, Never>?
        private var finishContinuation: CheckedContinuation<Void, any Error>?
        private var savedProgress: (@Sendable (DownloadPhase, Double) -> Void)?

        func run(_ onProgress: @escaping @Sendable (DownloadPhase, Double) -> Void) async throws {
            calls += 1
            savedProgress = onProgress
            startWaiter?.resume()
            startWaiter = nil
            try await withCheckedThrowingContinuation { finishContinuation = $0 }
        }

        func waitUntilStarted(callCount: Int = 1) async {
            if calls >= callCount { return }
            await withCheckedContinuation { startWaiter = $0 }
        }

        func emit(_ phase: DownloadPhase, _ fraction: Double) {
            savedProgress?(phase, fraction)
        }

        func complete() {
            finishContinuation?.resume()
            finishContinuation = nil
        }

        func fail(_ error: any Error) {
            finishContinuation?.resume(throwing: error)
            finishContinuation = nil
        }
    }

    @Test("Concurrent prepare() calls coalesce and ignore stale progress after ready")
    func concurrentPrepareCoalescesAndIgnoresLateProgress() async throws {
        let gate = DownloadGate()
        let engine = VoiceFilterEngine(testDownload: { onProgress in
            try await gate.run(onProgress)
        })

        let first = Task { try await engine.prepare() }
        await gate.waitUntilStarted()
        let second = Task { try await engine.prepare() }

        await gate.emit(.downloading(completedFiles: 1, totalFiles: 2), 0.5)
        await gate.emit(.compiling(modelName: "diarizer"), 0.9)
        await gate.complete()

        try await first.value
        try await second.value
        #expect(await gate.calls == 1)
        #expect(await engine.isReady)

        // A late download progress callback arriving after ready must not regress state.
        await gate.emit(.downloading(completedFiles: 2, totalFiles: 2), 0.95)
        try await Task.sleep(for: .milliseconds(20))
        #expect(await engine.isReady)
        #expect(await engine.loadState == .ready)
    }

    @Test("shutdown() during in-flight prepare() stays idle and allows a subsequent prepare()")
    func shutdownDuringPrepareStaysIdle() async throws {
        let gate = DownloadGate()
        let engine = VoiceFilterEngine(testDownload: { onProgress in
            try await gate.run(onProgress)
        })

        let task = Task { try await engine.prepare() }
        await gate.waitUntilStarted(callCount: 1)

        await engine.shutdown()
        await gate.complete()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(await !engine.isReady)
        #expect(await engine.loadState == .idle)

        // A fresh prepare() after shutdown() must succeed cleanly.
        let retry = Task { try await engine.prepare() }
        await gate.waitUntilStarted(callCount: 2)
        await gate.complete()
        try await retry.value
        #expect(await engine.isReady)
        #expect(await engine.loadState == .ready)
    }
}
