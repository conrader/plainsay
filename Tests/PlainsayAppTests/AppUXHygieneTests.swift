import Foundation
import PlainsayCore
import Testing
@testable import PlainsayApp

@Suite("App UX hygiene")
struct AppUXHygieneTests {
    @Test("Setup credential changes only reload the engine when the persisted source already matches the draft")
    func setupCredentialReloadRespectsDraftIsolation() {
        // First-run setup defaults to `.onDevice`: saving a BYOK key or signing
        // into Cloud before clicking Continue must not trigger loading the
        // default local speech model.
        #expect(!SetupAssistantView.shouldReloadModelOnCredentialChange(
            draftSource: .remote,
            persistedSource: .onDevice
        ))
        #expect(!SetupAssistantView.shouldReloadModelOnCredentialChange(
            draftSource: .cloud,
            persistedSource: .onDevice
        ))
        // Switching between Cloud and BYOK while still a draft must not reload either.
        #expect(!SetupAssistantView.shouldReloadModelOnCredentialChange(
            draftSource: .remote,
            persistedSource: .cloud
        ))
        #expect(!SetupAssistantView.shouldReloadModelOnCredentialChange(
            draftSource: .cloud,
            persistedSource: .remote
        ))

        // Re-running setup when the source is already committed reloads immediately.
        #expect(SetupAssistantView.shouldReloadModelOnCredentialChange(
            draftSource: .remote,
            persistedSource: .remote
        ))
        #expect(SetupAssistantView.shouldReloadModelOnCredentialChange(
            draftSource: .cloud,
            persistedSource: .cloud
        ))
    }

    @Test("Cancelling an in-flight correction apply does not show CancellationError or steal app focus")
    @MainActor
    func correctionApplyCancellationThrowingDoesNotMutateOrActivate() async throws {
        let (coordinator, settings) = try makeCoordinatorAndSettings()
        let dictation = LastDictation(text: "buy apples today", target: StubReplacementTarget())
        let gate = AsyncGate()
        var activateCount = 0

        let model = DictationCorrectionModel(
            dictation: dictation,
            coordinator: coordinator,
            settings: settings,
            applyAction: { _, _ in
                await gate.enterAndWait()
                throw CancellationError()
            },
            isCurrentDictation: { true },
            activateApp: { activateCount += 1 }
        )

        // Uses the synchronous local DictationCorrectionCommand replace path (no network/model).
        model.instruction = "Change apples to oranges"
        model.preview()
        #expect(model.canApply)

        model.apply()
        let applyTask = try #require(model.activeWork)
        #expect(model.busy)
        await gate.waitUntilEntered()

        model.cancel()
        #expect(!model.busy)
        #expect(model.activeWork == nil)
        gate.release()

        await applyTask.value

        #expect(!model.busy)
        #expect(model.message == nil)
        #expect(activateCount == 0)
        #expect(model.remember.stage == .hidden)
    }

    @Test("Cancelling an in-flight correction apply right as it finishes does not overwrite state or present a stale offer")
    @MainActor
    func correctionApplyCancellationReturningDoesNotMutateOrOffer() async throws {
        let (coordinator, settings) = try makeCoordinatorAndSettings()
        let dictation = LastDictation(text: "buy apples today", target: StubReplacementTarget())
        let gate = AsyncGate()
        var activateCount = 0

        let model = DictationCorrectionModel(
            dictation: dictation,
            coordinator: coordinator,
            settings: settings,
            applyAction: { _, _ in
                await gate.enterAndWait()
            },
            isCurrentDictation: { true },
            activateApp: { activateCount += 1 }
        )

        model.instruction = "Change apples to oranges"
        model.preview()
        #expect(model.canApply)

        model.apply()
        let applyTask = try #require(model.activeWork)
        await gate.waitUntilEntered()

        model.cancel()
        #expect(model.activeWork == nil)
        gate.release()

        await applyTask.value

        #expect(!model.busy)
        #expect(model.message == nil)
        #expect(activateCount == 0)
        #expect(model.remember.stage == .hidden)
    }

    @Test("A real error during correction apply surfaces the message and reactivates the app")
    @MainActor
    func correctionApplyErrorSurfacesMessageAndActivates() async throws {
        let (coordinator, settings) = try makeCoordinatorAndSettings()
        let dictation = LastDictation(text: "buy apples today", target: StubReplacementTarget())
        var activateCount = 0

        let model = DictationCorrectionModel(
            dictation: dictation,
            coordinator: coordinator,
            settings: settings,
            applyAction: { _, _ in
                throw DictationCorrectionError.stale
            },
            isCurrentDictation: { true },
            activateApp: { activateCount += 1 }
        )

        model.instruction = "Change apples to oranges"
        model.preview()
        #expect(model.canApply)

        model.apply()
        #expect(await waitUntil { !model.busy && model.message != nil })

        #expect(model.message == DictationCorrectionError.stale.localizedDescription)
        #expect(activateCount == 1)
        #expect(model.remember.stage == .hidden)
    }

    @Test("Successful correction apply clears preview and updates status without stealing focus")
    @MainActor
    func correctionApplySuccessUpdatesState() async throws {
        let (coordinator, settings) = try makeCoordinatorAndSettings()
        let dictation = LastDictation(text: "buy apples today", target: StubReplacementTarget())
        var activateCount = 0

        let model = DictationCorrectionModel(
            dictation: dictation,
            coordinator: coordinator,
            settings: settings,
            applyAction: { _, _ in },
            isCurrentDictation: { true },
            activateApp: { activateCount += 1 }
        )

        model.instruction = "Change apples to oranges"
        model.preview()
        #expect(model.canApply)

        model.apply()
        #expect(await waitUntil { !model.busy && model.proposal == nil })

        #expect(model.message == "Corrected in the original app.")
        #expect(model.review == nil)
        #expect(activateCount == 0)
    }

    @Test("Editing a correction target requires fresh Vocabulary consent")
    @MainActor
    func editingCorrectionTargetClearsVocabularyConsent() throws {
        let (_, settings) = try makeCoordinatorAndSettings()
        let originalVocabulary = settings.dictionary.terms
        let model = RememberCorrectionModel(settings: settings)
        model.present(.remember(from: "appleseed", to: "orchard", warning: nil))
        model.beginEditing()
        #expect(model.showsVocabularyOption)
        model.addToVocabulary = true

        model.to = "grove"
        #expect(!model.addToVocabulary)
        model.save()

        #expect(settings.replacementRules.rules.map(\.to) == ["grove"])
        #expect(settings.dictionary.terms == originalVocabulary)
    }

    @Test("APIKeyField ignores empty or whitespace-only drafts on submit so Return cannot wipe Keychain")
    func apiKeyFieldValidatedKeyRejectsWhitespaceAndTrims() {
        #expect(APIKeyField.validatedKey(for: "") == nil)
        #expect(APIKeyField.validatedKey(for: "   ") == nil)
        #expect(APIKeyField.validatedKey(for: "\t\n  \r\n") == nil)
        #expect(APIKeyField.validatedKey(for: "  sk-test-123\n") == "sk-test-123")
    }

    @Test("Calling toggleRecording while busy or preview while capturing does not report a stale dictation")
    @MainActor
    func correctionBusyAndCaptureGuardsDoNotSetStaleError() async throws {
        let (coordinator, settings) = try makeCoordinatorAndSettings()
        let dictation = LastDictation(text: "buy apples today", target: StubReplacementTarget())
        let model = DictationCorrectionModel(
            dictation: dictation,
            coordinator: coordinator,
            settings: settings,
            isCurrentDictation: { true }
        )

        model.busy = true
        model.toggleRecording()
        #expect(model.message == nil)
        #expect(!model.ownsCapture)

        model.busy = false
        model.ownsCapture = true
        model.instruction = "Change apples to oranges"
        model.preview()
        #expect(model.message == nil)
        #expect(model.proposal == nil)
    }

    @Test("Cancelling voice enrollment during model preparation never starts the microphone")
    @MainActor
    func voiceEnrollmentCancelDuringPrepareNeverStartsMic() async throws {
        let session = VoiceEnrollmentSession()
        let prepareGate = AsyncGate()
        var startCount = 0
        var cancelCount = 0
        var enrolled: [Float]?

        session.record(
            sampleSeconds: 1,
            prepare: { await prepareGate.enterAndWait() },
            start: { startCount += 1 },
            sleepOneSecond: {},
            stopAndExtract: { [0.1, 0.2] },
            cancelEnrollment: { cancelCount += 1 },
            onEnrolled: { enrolled = $0 }
        )

        let task = try #require(session.recordTask)
        await prepareGate.waitUntilEntered()

        // Simulate view disappearing while model download/prepare is still in flight.
        session.cancel { cancelCount += 1 }
        #expect(!session.isActive)
        #expect(cancelCount == 1)

        // Prepare eventually finishes on the actor after the view closed.
        prepareGate.release()
        await task.value

        #expect(startCount == 0)
        #expect(cancelCount == 1)
        #expect(enrolled == nil)
        #expect(session.errorMessage == nil)
    }

    @Test("Restarting voice enrollment while an earlier run is preparing does not cancel the new run")
    @MainActor
    func voiceEnrollmentRestartDoesNotLetSupersededTaskCancelNewRun() async throws {
        let session = VoiceEnrollmentSession()
        let firstPrepareGate = AsyncGate()
        var prepareCalls = 0
        var startCalls = 0
        var cancelCalls = 0
        var enrolled: [Float]?

        session.record(
            sampleSeconds: 1,
            prepare: {
                prepareCalls += 1
                await firstPrepareGate.enterAndWait()
            },
            start: { startCalls += 1 },
            sleepOneSecond: {},
            stopAndExtract: { [1.0] },
            cancelEnrollment: { cancelCalls += 1 },
            onEnrolled: { enrolled = $0 }
        )
        let firstTask = try #require(session.recordTask)
        await firstPrepareGate.waitUntilEntered()

        // Start a second run before the first run's prepare() completes.
        session.record(
            sampleSeconds: 1,
            prepare: { prepareCalls += 1 },
            start: { startCalls += 1 },
            sleepOneSecond: {},
            stopAndExtract: { [0.5, 0.6] },
            cancelEnrollment: { cancelCalls += 1 },
            onEnrolled: { enrolled = $0 }
        )
        let secondTask = try #require(session.recordTask)

        // Release the superseded first task; its cancellation must not call cancelEnrollment().
        firstPrepareGate.release()
        await firstTask.value
        await secondTask.value

        #expect(prepareCalls == 2)
        #expect(startCalls == 1)
        #expect(cancelCalls == 0)
        #expect(enrolled == [0.5, 0.6])
        #expect(!session.isActive)
    }

    @Test("Cancelling voice enrollment while start() is awaiting mic access cancels capture once start() resolves")
    @MainActor
    func voiceEnrollmentCancelDuringStartStopsMicAfterStartResolves() async throws {
        let session = VoiceEnrollmentSession()
        let startGate = AsyncGate()
        var cancelCount = 0
        var sleepCount = 0
        var enrolled: [Float]?

        session.record(
            sampleSeconds: 1,
            prepare: {},
            start: { await startGate.enterAndWait() },
            sleepOneSecond: { sleepCount += 1 },
            stopAndExtract: { [0.1] },
            cancelEnrollment: { cancelCount += 1 },
            onEnrolled: { enrolled = $0 }
        )

        let task = try #require(session.recordTask)
        await startGate.waitUntilEntered()

        session.cancel { cancelCount += 1 }
        #expect(!session.isActive)
        #expect(cancelCount == 1)

        // Mic permission resolves and start() finishes after cancel: capture must be stopped immediately.
        startGate.release()
        await task.value

        #expect(cancelCount == 2)
        #expect(sleepCount == 0)
        #expect(enrolled == nil)
    }

    @Test("Disappearing from an idle voice enrollment view does not cancel another window's recording")
    @MainActor
    func voiceEnrollmentIdleCancelDoesNotAbortSharedRecorder() {
        let idleSession = VoiceEnrollmentSession()
        var cancelCount = 0

        idleSession.cancel { cancelCount += 1 }

        #expect(cancelCount == 0)
        #expect(!idleSession.isActive)
    }
}

@MainActor
private final class StubReplacementTarget: DictationReplacementTarget {
    let replacedText = ""
    func replace(with text: String) async throws {}
}

@MainActor
private final class AsyncGate {
    private var entered = false
    private var released = false
    private var entryContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func enterAndWait() async {
        entered = true
        entryContinuation?.resume()
        entryContinuation = nil
        if released { return }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            entryContinuation = continuation
        }
    }

    func release() {
        released = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private struct InMemoryTestTokenStore: CloudTokenStoring {
    var token: String? {
        get { nil }
        nonmutating set {}
    }
}

@MainActor
private func makeCoordinatorAndSettings() throws -> (DictationCoordinator, PlainsaySettings) {
    let suite = "plainsay.app-ux-tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    let settings = PlainsaySettings(defaults: defaults)
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("plainsay-app-ux-tests-\(UUID().uuidString)", isDirectory: true)
    let coordinator = DictationCoordinator(
        settings: settings,
        history: TranscriptHistory(directory: tmp.appendingPathComponent("history", isDirectory: true)),
        pendingAudio: PendingAudioStore(directory: tmp.appendingPathComponent("pending", isDirectory: true)),
        cloud: PlainsayCloudClient(tokenStore: InMemoryTestTokenStore())
    )
    return (coordinator, settings)
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(2),
    _ condition: () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() && ContinuousClock.now < deadline {
        await Task.yield()
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}
