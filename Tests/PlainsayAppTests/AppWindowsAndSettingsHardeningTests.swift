import AppKit
import Foundation
import PlainsayCore
import Testing
@testable import PlainsayApp

@Suite("App windows and settings hardening")
struct AppWindowsAndSettingsHardeningTests {
    @Test("Remote and Cloud show downloaded models only when present and release the local selection",
          arguments: [TranscriptionSource.remote, .cloud])
    @MainActor
    func downloadedModels(source: TranscriptionSource) async throws {
        let (coordinator, settings) = try makeCoordinatorAndSettings()
        settings.model = .baseEN
        settings.transcriptionSource = source
        let listing = ModelCacheListing()
        #expect(!listing.showsSeparateSection(for: source))
        let base = CachedOnDeviceModel(model: .baseEN, directory: URL(fileURLWithPath: "/tmp/base"), sizeBytes: 1)
        let small = CachedOnDeviceModel(model: .smallEN, directory: URL(fileURLWithPath: "/tmp/small"), sizeBytes: 2)
        await listing.refresh { [base] }
        #expect(listing.showsSeparateSection(for: source))
        #expect(coordinator.activeOnDeviceModel == nil)
        #expect(listing.bulkRemovalCandidates(coordinator: coordinator) == nil)
        await listing.refresh { [base, small] }
        #expect(listing.bulkRemovalCandidates(coordinator: coordinator) == [.baseEN, .smallEN])
        settings.transcriptionSource = .onDevice
        #expect(!listing.showsSeparateSection(for: .onDevice))
        #expect(coordinator.activeOnDeviceModel == .baseEN)
        #expect(listing.bulkRemovalCandidates(coordinator: coordinator) == nil)
        settings.model = .largeV3Turbo
        #expect(listing.bulkRemovalCandidates(coordinator: coordinator) == [.baseEN, .smallEN])
    }

    // MARK: - Window controllers

    @Test("SettingsWindowController deminiaturizes a minimized window and releases it on close")
    @MainActor
    func settingsWindowDeminiaturizesAndReleasesOnClose() throws {
        let (coordinator, settings) = try makeCoordinatorAndSettings()
        var createdWindows: [FakeManagedWindow] = []
        var activateCount = 0
        var accessoryRestoreCount = 0

        let controller = SettingsWindowController(
            settings: settings,
            coordinator: coordinator,
            permissionStatus: PermissionStatus(),
            updates: UpdateController(driver: NoOpUpdateDriver()),
            voiceEnrollment: VoiceEnrollment(),
            makeWindow: {
                let win = FakeManagedWindow()
                createdWindows.append(win)
                return win
            },
            activateApp: { activateCount += 1 },
            restoreAccessoryPolicy: { accessoryRestoreCount += 1 }
        )

        controller.show()
        #expect(createdWindows.count == 1)
        let first = createdWindows[0]
        #expect(first.delegate === controller)
        #expect(first.events == [.makeKeyAndOrderFront])
        #expect(activateCount == 1)

        // Minimizing and re-invoking Settings must deminiaturize before ordering front.
        first.isMiniaturized = true
        first.events.removeAll()
        controller.show()
        #expect(createdWindows.count == 1)
        #expect(first.events == [.deminiaturize, .makeKeyAndOrderFront])
        #expect(!first.isMiniaturized)

        // Closing tears down the retained window so reopening constructs a fresh one.
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: first))
        #expect(controller.window == nil)
        #expect(first.delegate == nil)
        #expect(accessoryRestoreCount == 1)

        controller.show()
        #expect(createdWindows.count == 2)
    }

    @Test("SetupAssistantWindowController deminiaturizes, detaches delegate on close, and persists version on finish")
    @MainActor
    func setupAssistantLifecycleAndFinish() throws {
        let (coordinator, settings) = try makeCoordinatorAndSettings()
        var createdWindows: [FakeManagedWindow] = []
        var activateCount = 0
        var accessoryRestoreCount = 0

        let controller = SetupAssistantWindowController(
            settings: settings,
            coordinator: coordinator,
            permissionStatus: PermissionStatus(),
            voiceEnrollment: VoiceEnrollment(),
            onSpeechConfirmed: { _ in },
            makeWindow: { _ in
                let win = FakeManagedWindow()
                createdWindows.append(win)
                return win
            },
            activateApp: { activateCount += 1 },
            restoreAccessoryPolicy: { accessoryRestoreCount += 1 }
        )

        #expect(!settings.onboardingWasPresented)
        controller.show()
        #expect(settings.onboardingWasPresented)
        #expect(createdWindows.count == 1)
        let first = createdWindows[0]
        #expect(first.delegate === controller)
        #expect(first.events == [.makeKeyAndOrderFront])
        #expect(activateCount == 1)

        first.isMiniaturized = true
        first.events.removeAll()
        controller.show()
        #expect(createdWindows.count == 1)
        #expect(first.events == [.deminiaturize, .makeKeyAndOrderFront])
        #expect(!first.isMiniaturized)

        controller.finish()
        #expect(settings.onboardingVersion == PlainsaySettings.currentOnboardingVersion)
        #expect(first.events.contains(.close))

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: first))
        #expect(controller.window == nil)
        #expect(first.delegate == nil)
        #expect(accessoryRestoreCount == 1)
    }

    @Test("TrayMark rejects non-positive, non-finite, and oversized heights without trapping")
    @MainActor
    func trayMarkRejectsInvalidHeights() {
        #expect(TrayMark.image(height: 0) == nil)
        #expect(TrayMark.image(height: -16) == nil)
        #expect(TrayMark.image(height: .nan) == nil)
        #expect(TrayMark.image(height: .infinity) == nil)
        #expect(TrayMark.image(height: 1e6) == nil)

        let normal = TrayMark.image(height: 16)
        #expect(normal != nil)
        #expect(normal?.isTemplate == true)
    }

    @Test("DictationCorrectionWindow deminiaturizes and cleanly replaces window when dictation changes")
    @MainActor
    func correctionWindowDeminiaturizesAndReplacesStaleWindow() throws {
        let (coordinator, settings) = try makeCoordinatorAndSettings()
        var activeDictation = LastDictation(text: "first dictation", target: StubReplacementTarget())
        var createdWindows: [FakeManagedWindow] = []
        var activateCount = 0

        let controller = DictationCorrectionWindow(
            coordinator: coordinator,
            settings: settings,
            currentDictation: { activeDictation },
            makeWindow: { _ in
                let win = FakeManagedWindow()
                createdWindows.append(win)
                return win
            },
            activateApp: { activateCount += 1 }
        )

        controller.show()
        #expect(createdWindows.count == 1)
        let firstWindow = createdWindows[0]
        let firstModel = try #require(controller.model)
        #expect(firstModel.dictation === activeDictation)

        // Minimized window must deminiaturize when reopened for the same dictation.
        firstWindow.isMiniaturized = true
        firstWindow.events.removeAll()
        controller.show()
        #expect(createdWindows.count == 1)
        #expect(firstWindow.events == [.deminiaturize, .makeKeyAndOrderFront])

        // Even if `close()` does not synchronously post `windowWillClose`, switching
        // dictations must cancel the old model, detach delegate, close the old window,
        // and open a fresh window bound to the new dictation.
        firstModel.busy = true
        let secondDictation = LastDictation(text: "second dictation", target: StubReplacementTarget())
        activeDictation = secondDictation
        controller.show()

        #expect(!firstModel.busy)
        #expect(firstWindow.delegate == nil)
        #expect(firstWindow.events.contains(.close))
        #expect(createdWindows.count == 2)
        #expect(controller.window === createdWindows[1])
        #expect(controller.model?.dictation === secondDictation)
        #expect(activateCount == 3)
    }

    // MARK: - DictationCorrectionModel

    @Test("Hosted correction reply with only control characters fails as emptyResponse instead of proposing deletion")
    @MainActor
    func correctionHostedReplyControlCharsOnlyThrowsEmptyResponse() async throws {
        let (coordinator, settings) = try makeCoordinatorAndSettings()
        let dictation = LastDictation(text: "hello world", target: StubReplacementTarget())
        let model = DictationCorrectionModel(
            dictation: dictation,
            coordinator: coordinator,
            settings: settings,
            makeEditor: { StubTextEditor(reply: "\u{0000}\u{001B}\u{0007}") },
            isCurrentDictation: { true }
        )

        model.instruction = "make it friendlier"
        model.preview()

        #expect(await waitUntil { !model.busy && model.message != nil })
        #expect(model.proposal == nil)
        #expect(model.message == CleanupError.emptyResponse.localizedDescription)
    }

    @Test("Editing instruction cancels active apply work and clears activeWork; undoPreview ignores calls while busy or capturing")
    @MainActor
    func correctionClearPreviewClearsWorkAndUndoGuardsBusy() async throws {
        let (coordinator, settings) = try makeCoordinatorAndSettings()
        let dictation = LastDictation(text: "buy apples today", target: StubReplacementTarget())
        let gate = AsyncGate()

        let model = DictationCorrectionModel(
            dictation: dictation,
            coordinator: coordinator,
            settings: settings,
            applyAction: { _, _ in
                await gate.enterAndWait()
            },
            isCurrentDictation: { true }
        )

        model.instruction = "Change apples to oranges"
        model.preview()
        model.apply()
        let work = try #require(model.activeWork)
        await gate.waitUntilEntered()

        // undoPreview while busy must not clobber instruction or cancel work.
        model.undoPreview()
        #expect(model.instruction == "Change apples to oranges")
        #expect(model.busy)

        // Mutating instruction calls clearPreview(), which cancels and clears activeWork.
        model.instruction = "Change apples to pears"
        #expect(model.activeWork == nil)
        #expect(!model.busy)
        gate.release()
        await work.value

        // undoPreview while capturing must also be a no-op.
        model.ownsCapture = true
        model.undoPreview()
        #expect(model.instruction == "Change apples to pears")
    }

    // MARK: - VoiceEditModel

    @Test("VoiceEditModel preview resets busy when validation or gate throws, and clearReview resets stale state")
    @MainActor
    func voiceEditPreviewResetsBusyOnErrorAndClearReviewResetsState() throws {
        let (_, settings) = try makeCoordinatorAndSettings()
        let model = VoiceEditModel(selection: nil, settings: settings, message: nil)
        model.original = "Some text"
        model.instruction = ""
        model.busy = true

        model.preview()
        #expect(!model.busy)
        #expect(model.activeWork == nil)
        #expect(model.message == VoiceEditError.emptyInstruction.localizedDescription)

        model.review = VoiceEditReview(original: "Budget is $125", replacement: "Budget is $150")
        model.diff = VoiceEditDiff(original: "Budget is $125", replacement: "Budget is $150")
        model.detailsReviewed = true
        model.message = "Copied."

        model.clearReview()
        #expect(model.review == nil)
        #expect(model.diff == nil)
        #expect(!model.detailsReviewed)
        #expect(model.message == nil)
    }

    @Test("VoiceEditModel replace error after model deallocation does not steal focus")
    @MainActor
    func voiceEditReplaceAfterDeallocDoesNotActivate() async throws {
        let (_, settings) = try makeCoordinatorAndSettings()
        let gate = AsyncGate()
        var activateCount = 0

        var model: VoiceEditModel? = VoiceEditModel(
            selection: nil,
            settings: settings,
            message: nil,
            capturedText: "Hello",
            replaceAction: { _ in
                await gate.enterAndWait()
                throw VoiceEditError.selectionChanged
            },
            activateApp: { activateCount += 1 }
        )

        model?.review = VoiceEditReview(original: "Hello", replacement: "Hi")
        model?.diff = VoiceEditDiff(original: "Hello", replacement: "Hi")
        model?.replace()
        let work = try #require(model?.activeWork)
        await gate.waitUntilEntered()

        // Drop the model without calling cancel(); a late failure must not call activateApp().
        model = nil
        gate.release()
        await work.value

        #expect(activateCount == 0)
    }

    // MARK: - CloudSettingsState

    @Test("CloudSettingsState ignores CancellationError, blocks overlapping runs, and cancels activation refreshes")
    @MainActor
    func cloudSettingsStateCancellationAndReentrancy() async throws {
        let state = CloudSettingsState()

        // CancellationError must not surface as a user-facing orange error.
        await state.run("Done") {
            throw CancellationError()
        }
        #expect(!state.busy)
        #expect(!state.isError)
        #expect(state.message == nil)

        // Overlapping run() calls must not execute concurrently or clear busy early.
        let gate = AsyncGate()
        var secondExecuted = false
        let first = Task { @MainActor in
            await state.run("First done") {
                await gate.enterAndWait()
            }
        }
        await gate.waitUntilEntered()
        #expect(state.busy)

        state.awaitingCode = true
        state.code = "123456"
        state.resetEmailEntry()
        #expect(state.awaitingCode)
        #expect(state.code == "123456")

        await state.run("Second done") {
            secondExecuted = true
        }
        #expect(!secondExecuted)
        #expect(state.busy)

        gate.release()
        await first.value
        #expect(!state.busy)
        #expect(state.message == "First done")

        state.resetEmailEntry()
        #expect(!state.awaitingCode)
        #expect(state.code.isEmpty)
        #expect(state.message == nil)

        // Activation refresh task is tracked and cancelled on disappear.
        let activationGate = AsyncGate()
        var cancelledInTask = false
        state.scheduleActivationRefresh {
            await activationGate.enterAndWait()
            cancelledInTask = Task.isCancelled
        }
        let activationTask = try #require(state.activationTask)
        await activationGate.waitUntilEntered()

        state.cancelBackgroundTasks()
        #expect(state.activationTask == nil)
        activationGate.release()
        await activationTask.value
        #expect(cancelledInTask)
    }

    @Test("CloudSettingsState validates email syntax before enabling code requests")
    func cloudSettingsEmailValidation() {
        #expect(!CloudSettingsState.isPlausibleEmail(""))
        #expect(!CloudSettingsState.isPlausibleEmail("   "))
        #expect(!CloudSettingsState.isPlausibleEmail("@"))
        #expect(!CloudSettingsState.isPlausibleEmail("user@"))
        #expect(!CloudSettingsState.isPlausibleEmail("@example.com"))
        #expect(!CloudSettingsState.isPlausibleEmail("a@b@c.com"))
        #expect(!CloudSettingsState.isPlausibleEmail("user name@example.com"))
        #expect(CloudSettingsState.isPlausibleEmail("  you@example.com\n"))
        #expect(CloudSettingsState.isPlausibleEmail("dev@localhost"))
    }

    // MARK: - SpokenLanguagesField, VocabularySettings, ProfileApps

    @Test("SpokenLanguagesField excludes regional and uppercase variants from Add menu")
    func spokenLanguagesAvailableExcludesRegionalVariants() {
        let available = SpokenLanguagesField.availableLanguages(excluding: ["en-US", "PL", "pt_BR"])
        let codes = Set(available.map(\.code))
        #expect(!codes.contains("en"))
        #expect(!codes.contains("pl"))
        #expect(!codes.contains("pt"))
        #expect(codes.contains("de"))
    }

    @Test("Vocabulary helpers reject newline-only drafts, deduplicate casing updates, and remove untrimmed terms")
    func vocabularyTermNormalizationDeduplicationAndRemoval() {
        #expect(SpeechSettings.normalizedDraftTerm("") == nil)
        #expect(SpeechSettings.normalizedDraftTerm("   \n\t ") == nil)
        #expect(SpeechSettings.normalizedDraftTerm("  Plainsay\n") == "Plainsay")

        // Updating casing replaces the existing entry in place and strips hidden duplicates.
        var terms = ["  plainsay\n", "Whisper", "PLAINSAY"]
        #expect(SpeechSettings.upsertTerm("Plainsay", in: &terms))
        #expect(terms == ["Plainsay", "Whisper"])

        // Adding a new term appends trimmed text; blank input is rejected.
        #expect(SpeechSettings.upsertTerm("  FluidAudio ", in: &terms))
        #expect(terms == ["Plainsay", "Whisper", "FluidAudio"])
        #expect(!SpeechSettings.upsertTerm("\n\t", in: &terms))
        #expect(terms == ["Plainsay", "Whisper", "FluidAudio"])

        // Removal matches stored entries even when they carry surrounding whitespace.
        var untrimmed = ["  Plainsay \n", "Other"]
        SpeechSettings.removeTerm("plainsay", from: &untrimmed)
        #expect(untrimmed == ["Other"])

        // Proposal dismissals deduplicate case-insensitively and ignore blank values.
        var dismissed = ["  Kubernetes "]
        SpeechSettings.dismissTermProposal("kubernetes", in: &dismissed)
        SpeechSettings.dismissTermProposal("   \n", in: &dismissed)
        SpeechSettings.dismissTermProposal("SwiftUI", in: &dismissed)
        #expect(dismissed == ["  Kubernetes ", "SwiftUI"])
    }

    @Test("ProfileApps rejects whitespace-only and whitespace-padded own bundle identifiers")
    func profileAppsTrimsWhitespaceAndRejectsOwnBundleID() {
        #expect(ProfileApps.selectableBundleIdentifier("   \n") == nil)
        #expect(ProfileApps.selectableBundleIdentifier("  \(DictationProfile.ownBundleIdentifier) \n") == nil)
        #expect(ProfileApps.selectableBundleIdentifier("  com.apple.mail  ") == "com.apple.mail")
    }
}

// MARK: - Test doubles

@MainActor
private final class FakeManagedWindow: ManagedWindow {
    enum Event: Equatable { case deminiaturize, makeKeyAndOrderFront, close }
    var isMiniaturized = false
    var isVisible = true
    weak var delegate: (any NSWindowDelegate)?
    var events: [Event] = []

    func deminiaturize(_ sender: Any?) {
        isMiniaturized = false
        events.append(.deminiaturize)
    }

    func makeKeyAndOrderFront(_ sender: Any?) {
        isVisible = true
        events.append(.makeKeyAndOrderFront)
    }

    func close() {
        isVisible = false
        events.append(.close)
    }
}

@MainActor
private final class NoOpUpdateDriver: UpdateDriver {
    var canCheckForUpdates = false
    var automaticallyChecksForUpdates = false
    var automaticallyDownloadsUpdates = false
    var lastUpdateCheckDate: Date?
    func checkForUpdates() {}
    func observeCanCheckForUpdates(_ onChange: @escaping @MainActor (Bool) -> Void) -> AnyObject { NSObject() }
    func observeLastUpdateCheckDate(_ onChange: @escaping @MainActor (Date?) -> Void) -> AnyObject { NSObject() }
}

private struct StubTextEditor: TextEditing {
    let reply: String
    func edit(_ request: VoiceEditRequest) async throws -> String { reply }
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
    let suite = "plainsay.app-windows-tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    let settings = PlainsaySettings(defaults: defaults)
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("plainsay-app-windows-tests-\(UUID().uuidString)", isDirectory: true)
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
