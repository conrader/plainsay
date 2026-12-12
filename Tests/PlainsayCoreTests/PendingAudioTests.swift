import Darwin
import FluidAudio
import Foundation
import Testing
@testable import PlainsayCore

@Suite("Pending audio recovery")
struct PendingAudioStoreTests {
    private func makeStore() -> PendingAudioStore {
        PendingAudioStore(
            directory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("plainsay-pending-\(UUID().uuidString)")
        )
    }

    @Test("Staged audio is readable only by its owner, and skipped by backups")
    func stagedAudioIsPrivate() throws {
        // Raw recordings of the user's voice, sitting on disk between capture
        // and transcription. Same defaults problem as the transcript history
        // (external review #1): 0644 files in a 0755 directory, backed up.
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-pending-\(UUID().uuidString)")
        let store = PendingAudioStore(directory: dir)
        let url = try #require(store.save([0.1, -0.2, 0.3]))

        func mode(_ u: URL) throws -> Int {
            let attrs = try FileManager.default.attributesOfItem(atPath: u.path)
            return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        }

        #expect(try mode(url) == 0o600)
        #expect(try mode(dir) == 0o700)

        let excluded = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(excluded.isExcludedFromBackup == true)
    }

    @Test("Samples survive a round trip through disk")
    func roundTrip() throws {
        let store = makeStore()
        let samples: [Float] = [0.1, -0.25, 0.5, 0]

        let url = try #require(store.save(samples))
        #expect(store.load(url) == samples)
    }

    @Test("Staged audio is listed as recoverable until it is discarded")
    func recoverableUntilDiscarded() throws {
        let store = makeStore()
        let url = try #require(store.save([0.1, 0.2]))

        // Compare filenames: /var is a symlink to /private/var, so the URLs
        // differ textually while pointing at the same file.
        #expect(store.recoverable().map(\.lastPathComponent) == [url.lastPathComponent])

        store.discard(url)
        #expect(store.recoverable().isEmpty)
    }

    @Test("Recoverable files come back oldest first")
    func recoveryIsOrdered() throws {
        let store = makeStore()
        let first = try #require(store.save([0.1]))
        // Distinct modification times; the filesystem stamps at write time.
        Thread.sleep(forTimeInterval: 0.05)
        let second = try #require(store.save([0.2]))

        #expect(
            store.recoverable().map(\.lastPathComponent)
                == [first.lastPathComponent, second.lastPathComponent]
        )
    }

    @Test("Empty audio is not staged at all")
    func emptyIsNotStaged() {
        let store = makeStore()

        #expect(store.save([]) == nil)
        #expect(store.recoverable().isEmpty)
    }

    @Test("Discarding nothing is harmless")
    func discardNilIsSafe() {
        makeStore().discard(nil)
    }

    @Test("Crash recovery applies vocabulary corrections and strips control characters")
    @MainActor func recoveryAppliesVocabularyAndSanitization() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-recovery-\(UUID().uuidString)")
        let pending = PendingAudioStore(directory: root.appendingPathComponent("audio"))
        let history = TranscriptHistory(directory: root.appendingPathComponent("history"))
        let settings = PlainsaySettings(defaults: UserDefaults(suiteName: "plainsay.recovery.\(UUID().uuidString)")!)
        settings.dictionary = TermDictionary(terms: ["Plainsay"])
        settings.replacementRules = ReplacementRuleSet(rules: [
            ReplacementRule(from: "Kowalsky", to: "Kowalski"),
        ])

        // Stage 0.5s of audio (>= minimumDuration).
        _ = try #require(pending.save(
            [Float](repeating: 0.1, count: 8_000),
            policy: .init(source: .onDevice, requiresVoiceFilter: false, allowsCleanup: true)
        ))

        let engine = FakeEngine()
        engine.transcript = "I use plain say with Kowalsky."
        let cleaner = StubCleaner(output: "I use Plainsay with Kowalsky.\u{001B}[31m")
        let coordinator = DictationCoordinator(
            settings: settings,
            history: history,
            pendingAudio: pending,
            recorder: FakeRecorder(),
            inserter: FakeInserter(),
            makeEngine: { _, _, _ in engine },
            makeCleaner: { _ in cleaner },
            microphoneAuthorized: { true },
            usesInjectedEngine: true
        )

        await coordinator.reloadModel()
        await coordinator.recoverInterruptedAudio()

        #expect(pending.recoverable().isEmpty)
        let record = try #require(history.records.first)
        #expect(record.outcome == .recovered)
        #expect(record.rawText == "I use Plainsay with Kowalsky.")
        #expect(record.text == "I use Plainsay with Kowalski.[31m")
    }

    @Test("Corrupt staged files containing NaN or infinity are rejected by load")
    func rejectsNonFiniteSamples() throws {
        let store = makeStore()
        let nanURL = try #require(store.save([0.1, .nan, 0.2]))
        let infURL = try #require(store.save([0.1, .infinity, -0.2]))
        let negInfURL = try #require(store.save([-.infinity, 0.2]))

        #expect(store.load(nanURL) == nil)
        #expect(store.load(infURL) == nil)
        #expect(store.load(negInfURL) == nil)
    }

    @Test("Saving recreates the private pending directory if removed after init")
    func saveRecreatesRemovedDirectory() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-pending-recreate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PendingAudioStore(directory: dir)
        try FileManager.default.removeItem(at: dir)

        let url = try #require(store.save([0.25, -0.25]))
        #expect(store.load(url) == [0.25, -0.25])
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        #expect((dirAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((fileAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("purgeAll removes stray non-.f32 files in the pending directory")
    func purgeAllRemovesStrayFiles() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-pending-stray-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PendingAudioStore(directory: dir)
        _ = try #require(store.save([0.1]))
        let stray = dir.appendingPathComponent("leftover.tmp")
        try Data("stray".utf8).write(to: stray)

        store.purgeAll()
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(remaining.isEmpty)
    }

    @Test("Pending audio operations refuse a symlink in place of the store directory")
    func refusesSymlinkedPendingDirectory() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-pending-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let pending = root.appendingPathComponent("pending", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let store = PendingAudioStore(directory: pending)
        let storedURL = try #require(store.save([0.25]))

        let files = FileManager.default
        try files.moveItem(at: pending, to: destination)
        try files.createSymbolicLink(at: pending, withDestinationURL: destination)
        let target = destination.appendingPathComponent(storedURL.lastPathComponent)
        let original = try Data(contentsOf: target)

        #expect(store.recoverable().isEmpty)
        #expect(store.load(storedURL) == nil)
        store.discard(storedURL)
        #expect((try? Data(contentsOf: target)) == original)
        store.prune(maxCount: 0)
        #expect((try? Data(contentsOf: target)) == original)
        store.purgeAll()
        #expect((try? Data(contentsOf: target)) == original)
    }

    @Test("Pending audio handles cannot read or remove files outside their store")
    func refusesExternalPendingHandle() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-pending-external-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PendingAudioStore(directory: root.appendingPathComponent("pending"))
        let otherStore = PendingAudioStore(directory: root.appendingPathComponent("other"))
        let target = try #require(otherStore.save([0.25]))

        #expect(store.load(target) == nil)
        store.discard(target)
        #expect(otherStore.load(target) == [0.25])
    }

    @Test("Recovery does not re-add a recording purged while transcription was in flight")
    @MainActor func recoveryRespectsPurgeDuringTranscription() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-recovery-purge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let pending = PendingAudioStore(directory: root.appendingPathComponent("audio"))
        let history = TranscriptHistory(directory: root.appendingPathComponent("history"))
        let settings = PlainsaySettings(defaults: UserDefaults(suiteName: "plainsay.recovery.purge.\(UUID().uuidString)")!)
        _ = try #require(pending.save([Float](repeating: 0.1, count: 8_000)))

        let engine = BlockingRecoveryEngine()
        let coordinator = DictationCoordinator(
            settings: settings,
            history: history,
            pendingAudio: pending,
            recorder: FakeRecorder(),
            inserter: FakeInserter(),
            makeEngine: { _, _, _ in engine },
            makeCleaner: { _ in FakeCleaner() },
            microphoneAuthorized: { true },
            usesInjectedEngine: true
        )

        await coordinator.reloadModel()
        let recoveryTask = Task { await coordinator.recoverInterruptedAudio() }
        await engine.waitUntilStarted()
        coordinator.clearAllStoredDictations()
        await engine.resume(with: "should not reappear")
        await recoveryTask.value

        #expect(history.records.isEmpty)
        #expect(pending.recoverable().isEmpty)
    }

    @Test("Cancelling recovery stops processing remaining recordings")
    @MainActor func recoveryStopsOnCancellation() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-recovery-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let pending = PendingAudioStore(directory: root.appendingPathComponent("audio"))
        let history = TranscriptHistory(directory: root.appendingPathComponent("history"))
        let settings = PlainsaySettings(defaults: UserDefaults(suiteName: "plainsay.recovery.cancel.\(UUID().uuidString)")!)
        _ = try #require(pending.save([Float](repeating: 0.1, count: 8_000)))
        _ = try #require(pending.save([Float](repeating: 0.2, count: 8_000)))

        let engine = BlockingRecoveryEngine()
        let coordinator = DictationCoordinator(
            settings: settings,
            history: history,
            pendingAudio: pending,
            recorder: FakeRecorder(),
            inserter: FakeInserter(),
            makeEngine: { _, _, _ in engine },
            makeCleaner: { _ in FakeCleaner() },
            microphoneAuthorized: { true },
            usesInjectedEngine: true
        )

        await coordinator.reloadModel()
        let recoveryTask = Task { await coordinator.recoverInterruptedAudio() }
        await engine.waitUntilStarted()
        recoveryTask.cancel()
        await engine.fail(with: CancellationError())
        await recoveryTask.value

        #expect(await engine.transcribeCalls == 1)
        #expect(history.records.isEmpty)
        #expect(pending.recoverable().count == 2)
    }
}

private actor BlockingRecoveryEngine: TranscriptionEngine {
    private(set) var transcribeCalls = 0
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var transcribeContinuation: CheckedContinuation<String, any Error>?

    func prepare() async throws {}

    func waitUntilStarted() async {
        if transcribeCalls > 0 { return }
        await withCheckedContinuation { startedWaiter = $0 }
    }

    func resume(with text: String) {
        transcribeContinuation?.resume(returning: text)
        transcribeContinuation = nil
    }

    func fail(with error: any Error) {
        transcribeContinuation?.resume(throwing: error)
        transcribeContinuation = nil
    }

    func transcribe(samples: [Float], prompt: String?) async throws -> String {
        transcribeCalls += 1
        startedWaiter?.resume()
        startedWaiter = nil
        return try await withCheckedThrowingContinuation { transcribeContinuation = $0 }
    }
}

private struct StubCleaner: TextCleaning {
    let output: String
    func clean(_ transcript: String, dictionary: TermDictionary, style: CleanupStyle) async throws -> String {
        output
    }
}

@Suite("Pending audio privacy")
@MainActor
struct PendingAudioPrivacyTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("pending-\(UUID())")
    private let settings = PlainsaySettings(defaults: UserDefaults(suiteName: "pending.\(UUID())")!)
    private let cleaner = FakeCleaner()
    private let samples = [Float](repeating: 0.1, count: 16_000)
    private var directory: URL { root.appendingPathComponent("audio") }
    private var store: PendingAudioStore { PendingAudioStore(directory: directory) }

    private func coordinator(_ engine: any TranscriptionEngine, source: TranscriptionSource = .onDevice) async -> DictationCoordinator {
        settings.transcriptionSource = source
        settings.playFeedbackSounds = false
        settings.livePreviewEnabled = false
        let cleaner = self.cleaner
        let coordinator = DictationCoordinator(
            settings: settings, historyDirectory: root.appendingPathComponent("history"), pendingAudio: store,
            recorder: FakeRecorder(), outputMute: FakeOutputMute(), inserter: FakeInserter(),
            makeEngine: { _, _, _ in engine }, makeCleaner: { _ in cleaner },
            microphoneAuthorized: { true }, captureTargetBundleIdentifier: { "com.example.editor" },
            usesInjectedEngine: true, injectedSource: source
        )
        await coordinator.reloadModel()
        return coordinator
    }

    @Test("Recovery retains a profile's Polishing Off and requires filtering before remote speech")
    func frozenRestrictions() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        settings.voiceFilterEnabled = true
        settings.appProfiles = [DictationProfile(name: "Editor", bundleIdentifiers: ["com.example.editor"], polishing: .off)]
        let original = await coordinator(FakeEngine(), source: .remote)
        original.handleHotkeyEdge(.down(at: 0))
        settings.voiceFilterEnabled = false
        settings.appProfiles = []
        let url = try #require(original.stageRecoveryAudio(samples))
        _ = original.cancelDictation()

        let engine = FakeEngine()
        let relaunched = await coordinator(engine, source: .remote)
        await relaunched.recoverInterruptedAudio()
        #expect(engine.receivedSampleCount == 0)
        #expect(store.load(url) == samples)
        relaunched.recoveryFilterOverride = { audio in
            VoiceFilterOutcome(samples: Array(audio.prefix(8_000)), removed: [0.5..<1], matchedEnrolledSpeaker: true)
        }
        await relaunched.recoverInterruptedAudio()
        #expect(engine.receivedSampleCount == 8_000)
        #expect(cleaner.received == nil)
        #expect(relaunched.history.records.first?.outcome == .recovered)
        #expect(store.recoverable().isEmpty)
    }

    @Test("Interactive fallbacks never reach remote recovery ASR")
    func inconclusiveFilter() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(store.save(samples, policy: .init(
            source: .remote, requiresVoiceFilter: true, allowsCleanup: false
        )))
        let remote = FakeEngine()
        let active = await coordinator(remote, source: .remote)
        let enrolled: [Float] = [1, 0, 0, 0]
        func segment(_ embedding: [Float]) -> TimedSpeakerSegment {
            TimedSpeakerSegment(speakerId: "1", embedding: embedding,
                                startTimeSeconds: 0, endTimeSeconds: 1, qualityScore: 1)
        }
        for segments in [[], [segment([0, 1, 0, 0])]] {
            var ranFilter = false
            active.recoveryFilterOverride = { audio in
                ranFilter = true
                let result = VoiceFilterEngine.filtering(audio, segments: segments, matching: enrolled, threshold: 0.6)
                #expect(result.samples == audio)
                #expect(!result.matchedEnrolledSpeaker)
                return result
            }
            await active.recoverInterruptedAudio()
            #expect(ranFilter)
            #expect(remote.receivedSampleCount == 0)
            #expect(active.history.records.isEmpty)
            #expect(store.load(url) == samples)
        }

        // A genuine single-speaker match can also keep every sample.
        let match = segment(enrolled)
        active.recoveryFilterOverride = { audio in
            VoiceFilterEngine.filtering(audio, segments: [match], matching: enrolled, threshold: 0.6)
        }
        await active.recoverInterruptedAudio()
        #expect(remote.receivedSampleCount == samples.count)
        #expect(store.recoverable().isEmpty)
    }

    @Test("An unreadable purge marker fails closed and the defaults fallback blocks recovery")
    func purgeMarkerLookupFailure() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        // A regular file in place of the parent forces ENOTDIR even as root.
        try Data().write(to: root)
        #expect(store.purgePending)
        #expect(!store.purgeAll())

        // Restore access without a marker. Only the persisted fallback remains.
        try FileManager.default.removeItem(at: root)
        let url = try #require(store.save(samples))
        #expect(store.purgePending)
        let engine = FakeEngine()
        let relaunched = await coordinator(engine)
        await relaunched.recoverInterruptedAudio()
        #expect(engine.receivedSampleCount == 0)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!store.purgePending)
    }

    @Test("Re-enabling History cannot resurrect an undeletable recording after relaunch")
    func purgeSurvivesRelaunch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = FakeEngine()
        let original = await coordinator(remote, source: .remote)
        let url = try #require(store.save(samples, policy: .init(
            source: .remote, requiresVoiceFilter: false, allowsCleanup: false
        )))
        // Keep a real, readable recording in place through both failed purges.
        try #require(chflags(url.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(url.path, 0) }
        settings.historyEnabled = false
        #expect(!original.applyHistoryPolicy())
        settings.historyEnabled = true
        #expect(!original.applyHistoryPolicy())
        #expect(store.purgePending)

        let blocked = await coordinator(remote, source: .remote)
        await blocked.recoverInterruptedAudio()
        #expect(blocked.history.deletionFailed)
        #expect(blocked.stageRecoveryAudio(samples) == nil)
        #expect(store.load(url) == samples)
        #expect(store.purgePending)
        #expect(remote.receivedSampleCount == 0)

        try #require(chflags(url.path, 0) == 0)
        let retried = await coordinator(remote, source: .remote)
        #expect(!store.purgePending)
        #expect(!retried.history.deletionFailed)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        await retried.recoverInterruptedAudio()
        #expect(remote.receivedSampleCount == 0)
        #expect(retried.history.records.isEmpty)
    }

    @Test("Legacy and on-device audio cannot be uploaded even after a Speech switch")
    func localOnly() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try #require(store.save(samples))
        _ = try #require(store.save(samples, policy: .init(source: .onDevice, requiresVoiceFilter: false, allowsCleanup: false)))
        let remote = FakeEngine()
        let cloud = await coordinator(remote, source: .remote)
        await cloud.recoverInterruptedAudio()
        #expect(remote.receivedSampleCount == 0)
        #expect(store.recoverable().count == 2)
        let local = await coordinator(FakeEngine())
        await local.recoverInterruptedAudio()
        #expect(local.history.records.count == 2)
        #expect(cleaner.received == nil)
        #expect(store.recoverable().isEmpty)
    }

    @Test("History off removes pending data and stages nothing while ordinary ASR is suspended")
    func disableHistory() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = BlockingRecoveryEngine()
        let active = await coordinator(engine)
        _ = try #require(store.save(samples, policy: .init(source: .remote, requiresVoiceFilter: true, allowsCleanup: true)))
        settings.historyEnabled = false
        #expect(active.applyHistoryPolicy())
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        active.handleHotkeyEdge(.down(at: 0))
        #expect(!active.sessionPolicy.stagesRecoveryAudio)
        active.handleHotkeyEdge(.up(at: 1))
        await engine.waitUntilStarted()
        let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        await engine.resume(with: "no history")
        await active.reloadModel()
        #expect(files == [])
        #expect(active.history.records.isEmpty)
    }

    @Test("Disabled launch purges before recovery and deletion failures can be retried")
    func disabledLaunch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        settings.historyEnabled = false
        _ = try #require(store.save(samples))
        let obstacle = directory.appendingPathComponent("nonempty")
        try FileManager.default.createDirectory(at: obstacle, withIntermediateDirectories: false)
        try Data([1]).write(to: obstacle.appendingPathComponent("child"))
        let engine = FakeEngine()
        let active = await coordinator(engine)
        #expect(store.recoverable().isEmpty)
        #expect(active.history.deletionFailed)
        #expect(!active.history.retryDeletion())
        settings.historyEnabled = true
        #expect(!active.applyHistoryPolicy())
        #expect(active.stageRecoveryAudio(samples) == nil)
        settings.historyEnabled = false
        #expect(!active.applyHistoryPolicy())
        try FileManager.default.removeItem(at: obstacle)
        #expect(active.history.retryDeletion())
        #expect(!active.history.deletionFailed)
        _ = try #require(store.save(samples))
        await active.recoverInterruptedAudio()
        #expect(engine.receivedSampleCount == 0)
        #expect(store.recoverable().isEmpty)
    }
}
