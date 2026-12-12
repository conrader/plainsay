import Foundation
import Testing
@testable import PlainsayCore

private final class ParallelTestTokenStore: CloudTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    init(token: String? = nil) {
        stored = token
    }

    var token: String? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// A deterministic async gate for coordinating reload phases without sleeps.
private actor ParallelTestGate {
    private var isOpen = false
    private var hasStarted = false
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    var started: Bool { hasStarted }

    func wait() async {
        hasStarted = true

        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            openWaiters.append(continuation)
        }
    }

    func waitUntilStarted(timeout: Duration = .seconds(5)) async {
        let deadline = ContinuousClock.now + timeout
        while !hasStarted {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for ParallelTestGate to start")
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func open() {
        isOpen = true
        let waiters = openWaiters
        openWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

/// Holds Cloud `/v1/me` requests open without blocking any URLSession thread
/// until released by the test or cancelled via `stopLoading()`.
private final class GatedCloudURLProtocol: URLProtocol, @unchecked Sendable {
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [GatedCloudURLProtocol] = []
        private var requestCount = 0
        private var releasedResponse: (status: Int, json: String)?

        var startedCount: Int {
            lock.withLock { requestCount }
        }

        var isReleased: Bool {
            lock.withLock { releasedResponse != nil }
        }

        func register(_ proto: GatedCloudURLProtocol) {
            let immediate: (status: Int, json: String)? = lock.withLock {
                requestCount += 1
                if let response = releasedResponse {
                    return response
                }
                pending.append(proto)
                return nil
            }
            if let immediate {
                proto.deliver(status: immediate.status, json: immediate.json)
            }
        }

        func unregister(_ proto: GatedCloudURLProtocol) {
            lock.withLock {
                pending.removeAll { $0 === proto }
            }
        }

        func waitUntilRequestStarted(timeout: Duration = .seconds(5)) async {
            let deadline = ContinuousClock.now + timeout
            while !lock.withLock({ requestCount > 0 }) {
                if ContinuousClock.now >= deadline {
                    Issue.record("Timed out waiting for Cloud HTTP request to start")
                    return
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        func release(status: Int = 200, json: String) {
            let toDeliver: [GatedCloudURLProtocol] = lock.withLock {
                releasedResponse = (status, json)
                let list = pending
                pending.removeAll()
                return list
            }
            for proto in toDeliver {
                proto.deliver(status: status, json: json)
            }
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var gates: [String: Gate] = [:]

    private let stateLock = NSLock()
    private var finished = false

    static func session(host: String, gate: Gate) -> URLSession {
        lock.withLock { gates[host] = gate }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GatedCloudURLProtocol.self]
        return URLSession(configuration: config)
    }

    static func clear(host: String) {
        lock.withLock { gates[host] = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host(),
              let gate = Self.lock.withLock({ Self.gates[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        gate.register(self)
    }

    override func stopLoading() {
        let shouldUnregister: Bool = stateLock.withLock {
            if finished { return false }
            finished = true
            return true
        }
        if shouldUnregister, let host = request.url?.host(),
           let gate = Self.lock.withLock({ Self.gates[host] }) {
            gate.unregister(self)
        }
    }

    func deliver(status: Int, json: String) {
        let shouldDeliver: Bool = stateLock.withLock {
            if finished { return false }
            finished = true
            return true
        }
        guard shouldDeliver, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor GatedReloadEngine: TranscriptionEngine {
    private let gate: ParallelTestGate?
    private let onStateChange: @Sendable (SpeechModelLoadState) -> Void
    private(set) var prepareCount = 0
    private(set) var shutdownCount = 0

    init(
        gate: ParallelTestGate? = nil,
        onStateChange: @escaping @Sendable (SpeechModelLoadState) -> Void
    ) {
        self.gate = gate
        self.onStateChange = onStateChange
    }

    func prepare() async throws {
        prepareCount += 1
        onStateChange(.loading(progress: nil))
        if let gate {
            await gate.wait()
        }
        onStateChange(.ready)
    }

    func transcribe(samples: [Float], prompt: String?) async throws -> String {
        "ok"
    }

    func shutdown() async {
        shutdownCount += 1
    }
}

@MainActor
private final class CloudEngineCreationBox {
    var createdCount = 0
    var tokenAtCreation: String?
    var engine: GatedReloadEngine?
}

@MainActor
private final class SupersededEnginesBox {
    var old: GatedReloadEngine?
    var latest: GatedReloadEngine?
}

@Suite("Parallel local model reload", .serialized)
@MainActor
struct ParallelModelReloadTests {
    private let activeAccountJSON = """
    {"email":"user@example.com","status":"active","usage":{"usedSeconds":12,"limitSeconds":54000}}
    """

    private func temporaryDirectory(_ label: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsay-parallel-reload-\(label)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func isolatedSettings(_ label: String) -> PlainsaySettings {
        let settings = PlainsaySettings(
            defaults: UserDefaults(suiteName: "plainsay.parallel-reload.\(label).\(UUID().uuidString)")!
        )
        settings.playFeedbackSounds = false
        return settings
    }

    private func waitForModelState(
        _ expected: SpeechModelLoadState,
        coordinator: DictationCoordinator,
        timeout: Duration = .seconds(2)
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while coordinator.modelState != expected {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for modelState \(expected), got \(coordinator.modelState)")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func gatedCoordinator(
        settings: PlainsaySettings, gate: ParallelTestGate, box: CloudEngineCreationBox,
        source: TranscriptionSource = .onDevice
    ) -> DictationCoordinator {
        settings.transcriptionSource = source
        let coordinator = DictationCoordinator(
            settings: settings,
            history: TranscriptHistory(directory: temporaryDirectory("local-history")),
            pendingAudio: PendingAudioStore(directory: temporaryDirectory("local-pending")),
            recorder: FakeRecorder(),
            outputMute: FakeOutputMute(),
            inserter: FakeInserter(),
            makeEngine: { _, _, onState in
                box.createdCount += 1
                let engine = GatedReloadEngine(gate: gate, onStateChange: onState)
                box.engine = engine
                return engine
            },
            makeCleaner: { _ in NoCleanup() },
            microphoneAuthorized: { true },
            usesInjectedEngine: true, injectedSource: source
        )
        coordinator.setCloudSessionToken = { _ in }
        return coordinator
    }

    @Test("Duplicate local reload joins preparation without cancelling the engine")
    func duplicateLocalReload() async {
        let settings = isolatedSettings("duplicate")
        let gate = ParallelTestGate()
        let box = CloudEngineCreationBox()
        let coordinator = gatedCoordinator(settings: settings, gate: gate, box: box)
        let first = Task { await coordinator.reloadModel() }
        await gate.waitUntilStarted()
        let generation = coordinator.modelLoadGeneration
        let original = box.engine
        Task { @MainActor in await gate.open() }
        await coordinator.reloadModel()
        #expect(coordinator.modelState == .ready)
        await first.value
        #expect(coordinator.modelLoadGeneration == generation)
        #expect(box.createdCount == 1)
        #expect(await original?.shutdownCount == 0)
    }

    @Test("Explicit retry and changed languages still supersede local preparation", arguments: [true, false])
    func supersedeLocalReload(retry: Bool) async {
        let settings = isolatedSettings("supersede")
        settings.spokenLanguages = ["en"]
        let gate = ParallelTestGate()
        let box = CloudEngineCreationBox()
        let coordinator = gatedCoordinator(settings: settings, gate: gate, box: box)
        let first = Task { await coordinator.reloadModel() }
        await gate.waitUntilStarted()
        let original = box.engine
        Task { @MainActor in await gate.open() }
        if retry {
            await coordinator.retryModel()
        } else {
            settings.spokenLanguages = ["en", "pl"]
            await coordinator.reloadModel()
        }
        await first.value
        #expect(box.createdCount == 2)
        #expect(await original?.shutdownCount == 1)
    }

    @Test("Removal protects selection, resident engine, loading and recording")
    func cacheRemovalGuards() async throws {
        let settings = isolatedSettings("guards")
        settings.model = .baseEN
        let gate = ParallelTestGate()
        let coordinator = gatedCoordinator(settings: settings, gate: gate, box: CloudEngineCreationBox())
        let first = Task { await coordinator.reloadModel() }
        await gate.waitUntilStarted()
        #expect(!coordinator.canRemoveCachedModel(.smallEN))
        await gate.open()
        await first.value
        #expect(coordinator.canRemoveCachedModel(.smallEN))
        settings.model = .smallEN
        #expect(!coordinator.canRemoveCachedModel(.baseEN))
        try await coordinator.removeCachedModel(.smallEN) { _, _ in Issue.record("Deleted new selection") }
        await coordinator.reloadModel()
        #expect(coordinator.canRemoveCachedModel(.baseEN))
        coordinator.handleHotkeyEdge(.down(at: 0))
        #expect(coordinator.phase == .recording)
        #expect(!coordinator.canRemoveCachedModel(.baseEN))
        coordinator.handleHotkeyEdge(.up(at: 0.1))
    }

    @Test("Remote caches unlock after reload and remain protected while recording")
    func remoteCacheRemoval() async throws {
        let settings = isolatedSettings("remote-cache")
        settings.model = .baseEN
        let gate = ParallelTestGate()
        let coordinator = gatedCoordinator(
            settings: settings, gate: gate, box: CloudEngineCreationBox(), source: .remote
        )
        let reload = Task { await coordinator.reloadModel() }
        await gate.waitUntilStarted()
        #expect(coordinator.residentModel == nil)
        #expect(!coordinator.canRemoveCachedModel(.baseEN))
        try await coordinator.removeCachedModel(.baseEN) { _, _ in Issue.record("Deleted during reload") }
        await gate.open()
        await reload.value
        #expect(coordinator.canRemoveCachedModel(.baseEN))
        try await coordinator.removeCachedModel(.baseEN) { model, active in
            #expect(model == .baseEN)
            #expect(active == nil)
        }
        #expect(coordinator.cacheRemovalRevision == 1)
        coordinator.handleHotkeyEdge(.down(at: 0))
        #expect(coordinator.phase == .recording)
        #expect(!coordinator.canRemoveCachedModel(.baseEN))
        try await coordinator.removeUnusedCachedModels([.baseEN, .smallEN]) { _, _ in
            Issue.record("Deleted while recording")
        }
        coordinator.handleHotkeyEdge(.up(at: 0.1))
    }

    @Test("Bulk cleanup protects both the resident engine and the pending local selection")
    func protectedBatch() async throws {
        let settings = isolatedSettings("protected-batch")
        settings.model = .baseEN
        let gate = ParallelTestGate()
        await gate.open()
        let coordinator = gatedCoordinator(settings: settings, gate: gate, box: CloudEngineCreationBox())
        await coordinator.reloadModel()
        settings.transcriptionSource = .remote
        #expect(!coordinator.canRemoveCachedModel(.baseEN))
        try await coordinator.removeCachedModel(.baseEN) { _, _ in Issue.record("Deleted resident model") }
        settings.transcriptionSource = .onDevice
        settings.model = .smallEN
        try await coordinator.removeUnusedCachedModels([.baseEN, .smallEN, .largeV3Turbo]) { model, active in
            #expect(model == .largeV3Turbo)
            #expect(active == .smallEN)
        }
        #expect(coordinator.cacheRemovalRevision == 1)
    }

    @Test("A batch stops on the first failure and releases the cache for a rescan")
    func batchFailure() async throws {
        let settings = isolatedSettings("failed-batch")
        let coordinator = gatedCoordinator(
            settings: settings, gate: ParallelTestGate(), box: CloudEngineCreationBox(), source: .remote
        )
        do {
            try await coordinator.removeUnusedCachedModels([.baseEN, .smallEN, .largeV3Turbo]) { model, _ in
                if model == .smallEN { throw CocoaError(.fileWriteUnknown) }
                #expect(model == .baseEN)
            }
            Issue.record("Missing removal error")
        } catch {
            #expect((error as? CocoaError)?.code == .fileWriteUnknown)
        }
        #expect(coordinator.cacheRemovalRevision == 1)
        #expect(coordinator.canRemoveCachedModel(.largeV3Turbo))
    }

    @Test("An external model change waits for a reserved cache deletion")
    func reloadDuringRemoval() async throws {
        let settings = isolatedSettings("deletion")
        settings.model = .baseEN
        let gate = ParallelTestGate()
        let box = CloudEngineCreationBox()
        let coordinator = gatedCoordinator(settings: settings, gate: gate, box: box)
        let removal = Task {
            try await coordinator.removeUnusedCachedModels([.largeV3Turbo, .smallEN]) { model, _ in
                if model == .smallEN { await gate.wait() }
            }
        }
        await gate.waitUntilStarted()
        #expect(coordinator.isRemovingCachedModel)
        #expect(!coordinator.canRemoveCachedModel(.largeV3Turbo))
        settings.model = .smallEN
        let reload = Task { await coordinator.reloadModel() }
        for _ in 0..<10 { await Task.yield() }
        #expect(coordinator.modelLoadGeneration == 1)
        #expect(box.createdCount == 0)
        await gate.open()
        try await removal.value
        await reload.value
        #expect(!coordinator.isRemovingCachedModel)
        #expect(coordinator.cacheRemovalRevision == 1)
        #expect(box.createdCount == 1)
    }

    @Test("Local transcription prepares immediately while Cloud cleanup account refresh is suspended")
    func localModelPreparesConcurrentlyWithCloudRefresh() async throws {
        var currentToken: String? = nil

        let host = "parallel-local-\(UUID().uuidString).plainsay.test"
        let cloudGate = GatedCloudURLProtocol.Gate()
        defer { GatedCloudURLProtocol.clear(host: host) }

        let settings = isolatedSettings("local-parallel")
        settings.transcriptionSource = .onDevice
        settings.cleanupProvider = .plainsay

        let cloud = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: ParallelTestTokenStore(token: "psk_parallel"),
            session: GatedCloudURLProtocol.session(host: host, gate: cloudGate)
        )

        let engineGate = ParallelTestGate()
        let coordinator = DictationCoordinator(
            settings: settings,
            history: TranscriptHistory(directory: temporaryDirectory("local-history")),
            pendingAudio: PendingAudioStore(directory: temporaryDirectory("local-pending")),
            cloud: cloud,
            recorder: FakeRecorder(),
            outputMute: FakeOutputMute(),
            inserter: FakeInserter(),
            makeEngine: { _, _, onState in
                GatedReloadEngine(gate: engineGate, onStateChange: onState)
            },
            makeCleaner: { _ in NoCleanup() },
            usesInjectedEngine: true,
            injectedSource: .onDevice
        )
        coordinator.setCloudSessionToken = { currentToken = $0 }

        let reload = Task { await coordinator.reloadModel() }

        // Both Cloud account refresh and local engine preparation must be in
        // flight concurrently while the Cloud HTTP request is still suspended.
        await cloudGate.waitUntilRequestStarted()
        await engineGate.waitUntilStarted()
        #expect(!cloudGate.isReleased)
        #expect(currentToken == nil)

        // Finishing local preparation makes the speech engine ready even before
        // the slow Cloud HTTP call returns.
        await engineGate.open()
        try await waitForModelState(.ready, coordinator: coordinator)
        #expect(coordinator.preparedSource == .onDevice)
        #expect(currentToken == nil)

        // Completing the Cloud refresh finishes reload with the session token populated.
        cloudGate.release(json: activeAccountJSON)
        await reload.value

        #expect(coordinator.modelState == .ready)
        #expect(coordinator.preparedSource == .onDevice)
        #expect(coordinator.cloud.account?.isActive == true)
        #expect(currentToken == "psk_parallel")
    }

    @Test("Cloud transcription waits for account refresh before creating or preparing the engine")
    func cloudTranscriptionRefreshesBeforeEngineCreation() async {
        var currentToken: String? = nil

        let host = "parallel-cloud-\(UUID().uuidString).plainsay.test"
        let cloudGate = GatedCloudURLProtocol.Gate()
        defer { GatedCloudURLProtocol.clear(host: host) }

        let settings = isolatedSettings("cloud-serial")
        settings.transcriptionSource = .cloud

        let cloud = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: ParallelTestTokenStore(token: "psk_cloud_asr"),
            session: GatedCloudURLProtocol.session(host: host, gate: cloudGate)
        )

        let box = CloudEngineCreationBox()
        let coordinator = DictationCoordinator(
            settings: settings,
            history: TranscriptHistory(directory: temporaryDirectory("cloud-history")),
            pendingAudio: PendingAudioStore(directory: temporaryDirectory("cloud-pending")),
            cloud: cloud,
            recorder: FakeRecorder(),
            outputMute: FakeOutputMute(),
            inserter: FakeInserter(),
            makeEngine: { _, _, onState in
                box.createdCount += 1
                box.tokenAtCreation = currentToken
                let engine = GatedReloadEngine(gate: nil, onStateChange: onState)
                box.engine = engine
                return engine
            },
            makeCleaner: { _ in NoCleanup() },
            usesInjectedEngine: true,
            injectedSource: .cloud
        )
        coordinator.setCloudSessionToken = { currentToken = $0 }

        let reload = Task { await coordinator.reloadModel() }

        await cloudGate.waitUntilRequestStarted()
        for _ in 0..<20 { await Task.yield() }

        #expect(box.createdCount == 0)
        #expect(currentToken == nil)

        cloudGate.release(json: activeAccountJSON)
        await reload.value

        #expect(box.createdCount == 1)
        #expect(box.tokenAtCreation == "psk_cloud_asr")
        #expect(await box.engine?.prepareCount == 1)
        #expect(coordinator.modelState == .ready)
        #expect(coordinator.preparedSource == .cloud)
        #expect(currentToken == "psk_cloud_asr")
    }

    @Test("Superseding a concurrent local reload shuts down the stale engine and does not leak a stale token")
    func supersedingConcurrentReloadCleansUpStaleEngineAndToken() async throws {
        var currentToken: String? = nil
        var tokenWrites: [String?] = []

        let host = "parallel-cancel-\(UUID().uuidString).plainsay.test"
        let cloudGate = GatedCloudURLProtocol.Gate()
        defer { GatedCloudURLProtocol.clear(host: host) }

        let settings = isolatedSettings("cancel-concurrent")
        settings.transcriptionSource = .onDevice
        settings.cleanupProvider = .plainsay
        settings.model = .largeV3Turbo

        let cloud = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: ParallelTestTokenStore(token: "psk_stale_gen"),
            session: GatedCloudURLProtocol.session(host: host, gate: cloudGate)
        )

        let oldEngineGate = ParallelTestGate()
        let newEngineGate = ParallelTestGate()
        let engines = SupersededEnginesBox()
        let coordinator = DictationCoordinator(
            settings: settings,
            history: TranscriptHistory(directory: temporaryDirectory("cancel-history")),
            pendingAudio: PendingAudioStore(directory: temporaryDirectory("cancel-pending")),
            cloud: cloud,
            recorder: FakeRecorder(),
            outputMute: FakeOutputMute(),
            inserter: FakeInserter(),
            makeEngine: { model, _, onState in
                let isOld = model == .largeV3Turbo
                let engine = GatedReloadEngine(
                    gate: isOld ? oldEngineGate : newEngineGate,
                    onStateChange: onState
                )
                if isOld {
                    engines.old = engine
                } else {
                    engines.latest = engine
                }
                return engine
            },
            makeCleaner: { _ in NoCleanup() },
            usesInjectedEngine: true,
            injectedSource: .onDevice
        )
        coordinator.setCloudSessionToken = {
            currentToken = $0
            tokenWrites.append($0)
        }

        let firstReload = Task { await coordinator.reloadModel() }
        await cloudGate.waitUntilRequestStarted()
        await oldEngineGate.waitUntilStarted()

        // Supersede generation 1 while both its Cloud refresh and local prepare
        // are in flight, and switch cleanup off Cloud so generation 2 expects nil token.
        settings.model = .smallEN
        settings.cleanupProvider = .gemini
        let secondReload = Task { await coordinator.reloadModel() }
        for _ in 0..<10 { await Task.yield() }
        #expect(!(await newEngineGate.started))

        // Let generation 1 unwind; its stale engine must be shut down before
        // generation 2 starts preparing.
        await oldEngineGate.open()
        await newEngineGate.waitUntilStarted()

        let oldEngine = try #require(engines.old)
        #expect(await oldEngine.shutdownCount == 1)

        await newEngineGate.open()
        await firstReload.value
        await secondReload.value

        let latestEngine = try #require(engines.latest)
        #expect(coordinator.modelState == .ready)
        #expect(coordinator.preparedSource == .onDevice)
        #expect(await oldEngine.shutdownCount == 1)
        #expect(await latestEngine.shutdownCount == 0)
        #expect(currentToken == nil)
        #expect(!tokenWrites.contains("psk_stale_gen"))
    }
}
