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
