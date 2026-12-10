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
        _ = try #require(pending.save([Float](repeating: 0.1, count: 8_000)))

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
