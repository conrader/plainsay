#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import PlainsayCore

private final class FinalSweepCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

private final class FinalSweepGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func wait() { semaphore.wait() }
    func signal() { semaphore.signal() }
}

private final class FinalSweepTokenStore: CloudTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    init(token: String? = nil) { stored = token }

    var token: String? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class FinalSweepURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers:
        [String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]

    static func register(
        host: String,
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) {
        lock.withLock { handlers[host] = handler }
    }

    static func clear(host: String) {
        lock.withLock { handlers[host] = nil }
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FinalSweepURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host() ?? ""
        let request = self.request
        guard let handler = Self.lock.withLock({ Self.handlers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        DispatchQueue.global().async {
            do {
                let (response, data) = try handler(request)
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !data.isEmpty {
                    self.client?.urlProtocol(self, didLoad: data)
                }
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}
}

@MainActor
private final class FinalSweepRecorder: AudioRecording {
    var isRecording = false
    var normalizedLevel: Float = 0
    var elapsed: TimeInterval = 0
    func start() throws { isRecording = true }
    func stop() -> [Float] { isRecording = false; return [] }
    func cancel() { isRecording = false }
    func peek() -> [Float] { [] }
}

@MainActor
private final class FinalSweepOutputMute: SystemOutputMuting {
    func mute() {}
    func restore() {}
}

private struct FinalSweepInserter: TextInserting {
    @MainActor func insert(_ text: String, keepOnClipboard: Bool) async -> TextInsertionOutcome { .inserted }
    @MainActor func copyToClipboard(_ text: String) {}
}

private struct FinalSweepEngine: TranscriptionEngine {
    func prepare() async throws {}
    func transcribe(samples: [Float], prompt: String?) async throws -> String { "" }
}

@Suite("Core final sweep hardening", .serialized)
@MainActor
struct CoreFinalSweepHardeningTests {
    private let day: TimeInterval = 24 * 60 * 60
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-final-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            _ = chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        try body(dir)
    }

    private func withAsyncDirectory(_ body: (URL) async throws -> Void) async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-final-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            _ = chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        try await body(dir)
    }

    private func mode(_ url: URL) throws -> Int {
        try #require(
            (FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        )
    }

    private func makeCoordinator(
        dir: URL,
        host: String,
        tokenStore: FinalSweepTokenStore,
        onTokenUpdate: @escaping @MainActor (String?) -> Void
    ) -> (coordinator: DictationCoordinator, settings: PlainsaySettings, client: PlainsayCloudClient) {
        let suite = "plainsay.tests.final-sweep.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = PlainsaySettings(defaults: defaults)
        let client = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: tokenStore,
            session: FinalSweepURLProtocol.session()
        )
        let coordinator = DictationCoordinator(
            settings: settings,
            history: TranscriptHistory(directory: dir.appendingPathComponent("history")),
            pendingAudio: PendingAudioStore(directory: dir.appendingPathComponent("pending")),
            cloud: client,
            recorder: FinalSweepRecorder(),
            outputMute: FinalSweepOutputMute(),
            inserter: FinalSweepInserter(),
            makeEngine: { _, _, onState in
                onState(.ready)
                return FinalSweepEngine()
            },
            makeCleaner: { _ in NoCleanup() },
            usesInjectedEngine: true,
            injectedSource: .onDevice
        )
        coordinator.setCloudSessionToken = onTokenUpdate
        return (coordinator, settings, client)
    }

    // MARK: - HistoryFile FIFO / symlink / TOCTOU hardening

    @Test("HistoryFile.load returns .unreadable without blocking on a FIFO or symlink to a FIFO")
    func loadDoesNotHangOnFIFO() throws {
        try withDirectory { dir in
            let fifo = dir.appendingPathComponent("history.json")
            #expect(mkfifo(fifo.path, 0o600) == 0)
            #expect(HistoryFile.load(from: fifo) == .unreadable)

            let linkedHistory = dir.appendingPathComponent("linked-history.json")
            try FileManager.default.createSymbolicLink(at: linkedHistory, withDestinationURL: fifo)
            #expect(HistoryFile.load(from: linkedHistory) == .unreadable)

            let dirEntry = dir.appendingPathComponent("dir-history.json")
            try FileManager.default.createDirectory(at: dirEntry, withIntermediateDirectories: true)
            #expect(HistoryFile.load(from: dirEntry) == .unreadable)
        }
    }

    @Test("HistoryFile.makePrivate and isTrustedBackup reject FIFOs, directories, and symlinks without hanging or chmodding targets")
    func backupProtectionRejectsNonRegularAndSymlinks() throws {
        try withDirectory { dir in
            let live = dir.appendingPathComponent("history.json")
            let payload = Data("damaged".utf8)
            try payload.write(to: live)

            let fifo = dir.appendingPathComponent("history.json.damaged-20270115T080000Z")
            #expect(mkfifo(fifo.path, 0o644) == 0)
            #expect(!HistoryFile.makePrivate(fifo))
            #expect(!HistoryFile.isTrustedBackup(fifo, of: live, matching: payload))

            let subDir = dir.appendingPathComponent("history.json.damaged-20270115T080001Z")
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            #expect(chmod(subDir.path, 0o755) == 0)
            #expect(!HistoryFile.makePrivate(subDir))
            #expect(!HistoryFile.isTrustedBackup(subDir, of: live, matching: payload))
            #expect(try mode(subDir) == 0o755)

            let target = dir.appendingPathComponent("target.json")
            try payload.write(to: target)
            #expect(chmod(target.path, 0o644) == 0)
            let symlink = dir.appendingPathComponent("history.json.damaged-20270115T080002Z")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)
            #expect(!HistoryFile.makePrivate(symlink))
            #expect(!HistoryFile.isTrustedBackup(symlink, of: live, matching: payload))
            #expect(try mode(target) == 0o644)

            let valid = dir.appendingPathComponent("history.json.damaged-20270115T080003Z")
            try payload.write(to: valid)
            #expect(chmod(valid.path, 0o644) == 0)
            #expect(HistoryFile.isTrustedBackup(valid, of: live, matching: payload))
            #expect(try mode(valid) == 0o600)
        }
    }

    @Test("HistoryFile.makePrivate rejects a path renamed or replaced while its descriptor is open")
    func makePrivateRejectsReplacedPath() throws {
        try withDirectory { dir in
            PrivateFiles.excludeFromBackup(dir)

            let original = dir.appendingPathComponent("history.json.damaged-20270115T080004Z")
            try Data("original".utf8).write(to: original)
            #expect(chmod(original.path, 0o600) == 0)

            let fd = open(original.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            #expect(fd >= 0)
            defer { close(fd) }
            var info = stat()
            #expect(fstat(fd, &info) == 0)

            // Replace the path with a different world-readable regular file before validation completes.
            let replacement = dir.appendingPathComponent("replacement.json")
            try Data("tampered".utf8).write(to: replacement)
            #expect(chmod(replacement.path, 0o644) == 0)
            #expect(rename(replacement.path, original.path) == 0)

            #expect(!HistoryFile.makePrivate(original, fd: fd, initialInfo: info))
            #expect(try mode(original) == 0o644)
        }
    }

    @Test("HistoryFile.applyRetention skips non-regular backups without blocking and trims regular ones")
    func retentionSkipsRecentFIFOAndSymlink() throws {
        try withDirectory { dir in
            let live = dir.appendingPathComponent("history.json")
            let recentStamp = HistoryFile.timestamp(fixedNow.addingTimeInterval(-1 * day))
            let fifo = dir.appendingPathComponent("history.json.damaged-\(recentStamp)-fifo")
            #expect(mkfifo(fifo.path, 0o600) == 0)

            let target = dir.appendingPathComponent("unrelated.json")
            try Data("untouched".utf8).write(to: target)
            #expect(chmod(target.path, 0o644) == 0)
            let symlink = dir.appendingPathComponent("history.json.damaged-\(recentStamp)-link")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)

            let regular = dir.appendingPathComponent("history.json.damaged-\(recentStamp)-reg")
            let expired = #"{"date":"2020-01-01T00:00:00Z","text":"old"}"#
            let kept = #"{"text":"undated"}"#
            try Data("[\(expired),\(kept)]".utf8).write(to: regular)
            #expect(chmod(regular.path, 0o644) == 0)

            let cutoff = fixedNow.addingTimeInterval(-30 * day)
            let outcome = HistoryFile.applyRetention(toBackupsOf: live, cutoff: cutoff)
            #expect(outcome == .init(changed: true, failed: false))
            #expect(FileManager.default.fileExists(atPath: fifo.path))
            #expect(try mode(target) == 0o644)
            #expect(try mode(regular) == 0o600)
            #expect(String(decoding: try Data(contentsOf: regular), as: UTF8.self) == "[\(kept)]")
        }
    }

    // MARK: - CloudCredentials refresh races

    @Test("Stale failing refreshCloudCleanupIfNeeded cannot wipe a token set by a newer refresh")
    func staleCloudRefreshCannotWipeNewerToken() async throws {
        try await withAsyncDirectory { dir in
            let host = "cloud-race-1-\(UUID().uuidString).plainsay.test"
            defer { FinalSweepURLProtocol.clear(host: host) }

            let tokenStore = FinalSweepTokenStore(token: "psk_valid")
            var observedToken: String?
            let (coordinator, settings, _) = makeCoordinator(
                dir: dir,
                host: host,
                tokenStore: tokenStore,
                onTokenUpdate: { observedToken = $0 }
            )
            settings.emailModeEnabled = true

            let firstEntered = AsyncStream.makeStream(of: Void.self)
            let releaseFirst = FinalSweepGate()
            let calls = FinalSweepCounter()

            FinalSweepURLProtocol.register(host: host) { request in
                if calls.next() == 1 {
                    firstEntered.continuation.yield()
                    releaseFirst.wait()
                    return (
                        HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"error":"transient outage"}"#.utf8)
                    )
                }
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"email":"a@b.co","status":"active","usage":{"usedSeconds":0,"limitSeconds":100}}"#.utf8)
                )
            }

            let slowFirst = Task { @MainActor in
                await coordinator.refreshCloudCleanupIfNeeded()
            }
            for await _ in firstEntered.stream { break }

            // Newer refresh completes while the first is still blocked on the network.
            await coordinator.refreshCloudCleanupIfNeeded()
            #expect(observedToken == "psk_valid")

            // Now let the older failing request return 503; it must not wipe `observedToken`.
            releaseFirst.signal()
            await slowFirst.value
            #expect(observedToken == "psk_valid")
        }
    }

    @Test("Superseded 401 clears factory token when client loses its session but preserves a later sign-in token")
    func superseded401ClearsRevokedTokenWithoutWipingLaterSignIn() async throws {
        try await withAsyncDirectory { dir in
            let host = "cloud-race-401-\(UUID().uuidString).plainsay.test"
            defer { FinalSweepURLProtocol.clear(host: host) }

            let tokenStore = FinalSweepTokenStore(token: "psk_revoked")
            var observedToken: String?
            let (coordinator, settings, _) = makeCoordinator(
                dir: dir,
                host: host,
                tokenStore: tokenStore,
                onTokenUpdate: { observedToken = $0 }
            )
            settings.emailModeEnabled = true

            let firstEntered = AsyncStream.makeStream(of: Void.self)
            let releaseFirst = FinalSweepGate()
            let calls = FinalSweepCounter()

            FinalSweepURLProtocol.register(host: host) { request in
                switch calls.next() {
                case 1:
                    firstEntered.continuation.yield()
                    releaseFirst.wait()
                    return (
                        HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"error":"session expired"}"#.utf8)
                    )
                default:
                    return (
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"email":"a@b.co","status":"active","usage":{"usedSeconds":0,"limitSeconds":100}}"#.utf8)
                    )
                }
            }

            let slowRevoked = Task { @MainActor in
                await coordinator.refreshCloudCleanupIfNeeded()
            }
            for await _ in firstEntered.stream { break }

            // Newer refresh succeeds and installs the same token before the older 401 arrives.
            await coordinator.refreshCloudCleanupIfNeeded()
            #expect(observedToken == "psk_revoked")

            // When the superseded 401 returns, PlainsayCloudClient clears `tokenStore.token` to nil;
            // the coordinator must reconcile and clear the revoked factory token.
            releaseFirst.signal()
            await slowRevoked.value
            #expect(tokenStore.token == nil)
            #expect(observedToken == nil)

            // Now verify a superseded 401 does NOT clear a different token installed by a later sign-in.
            tokenStore.token = "psk_old_session"
            let secondEntered = AsyncStream.makeStream(of: Void.self)
            let releaseSecond = FinalSweepGate()
            let calls2 = FinalSweepCounter()
            FinalSweepURLProtocol.register(host: host) { request in
                switch calls2.next() {
                case 1:
                    secondEntered.continuation.yield()
                    releaseSecond.wait()
                    return (
                        HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"error":"old session expired"}"#.utf8)
                    )
                default:
                    return (
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"email":"b@b.co","status":"active","usage":{"usedSeconds":0,"limitSeconds":100}}"#.utf8)
                    )
                }
            }

            let slowOld = Task { @MainActor in
                await coordinator.refreshCloudCleanupIfNeeded()
            }
            for await _ in secondEntered.stream { break }

            // User signs in with a new token and completes a newer refresh.
            tokenStore.token = "psk_new_session"
            await coordinator.refreshCloudCleanupIfNeeded()
            #expect(observedToken == "psk_new_session")

            // Old 401 returns; PlainsayCloudClient won't clear a mismatched token, and coordinator keeps it.
            releaseSecond.signal()
            await slowOld.value
            #expect(tokenStore.token == "psk_new_session")
            #expect(observedToken == "psk_new_session")
        }
    }

    @Test("Pre-reload refreshCloudCleanupIfNeeded cannot overwrite token after reloadModel advances generation")
    func preReloadRefreshIgnoredAfterModelReload() async throws {
        try await withAsyncDirectory { dir in
            let host = "cloud-race-2-\(UUID().uuidString).plainsay.test"
            defer { FinalSweepURLProtocol.clear(host: host) }

            let tokenStore = FinalSweepTokenStore(token: "psk_active")
            var observedToken: String?
            let (coordinator, settings, _) = makeCoordinator(
                dir: dir,
                host: host,
                tokenStore: tokenStore,
                onTokenUpdate: { observedToken = $0 }
            )
            settings.emailModeEnabled = true

            let firstEntered = AsyncStream.makeStream(of: Void.self)
            let releaseFirst = FinalSweepGate()
            let calls = FinalSweepCounter()

            FinalSweepURLProtocol.register(host: host) { request in
                if calls.next() == 1 {
                    firstEntered.continuation.yield()
                    releaseFirst.wait()
                    return (
                        HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"error":"stale failure"}"#.utf8)
                    )
                }
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"email":"a@b.co","status":"active","usage":{"usedSeconds":0,"limitSeconds":100}}"#.utf8)
                )
            }

            let staleRefresh = Task { @MainActor in
                await coordinator.refreshCloudCleanupIfNeeded()
            }
            for await _ in firstEntered.stream { break }

            await coordinator.reloadModel()
            #expect(observedToken == "psk_active")

            releaseFirst.signal()
            await staleRefresh.value
            #expect(observedToken == "psk_active")
        }
    }

    @Test("Account switch mid-refresh never trusts previous account's status for the new token")
    func accountSwitchDuringRefreshRevalidatesNewToken() async throws {
        try await withAsyncDirectory { dir in
            let host = "cloud-race-3-\(UUID().uuidString).plainsay.test"
            defer { FinalSweepURLProtocol.clear(host: host) }

            let tokenStore = FinalSweepTokenStore(token: "psk_user_a")
            var observedToken: String?
            let (coordinator, settings, _) = makeCoordinator(
                dir: dir,
                host: host,
                tokenStore: tokenStore,
                onTokenUpdate: { observedToken = $0 }
            )
            settings.emailModeEnabled = true

            FinalSweepURLProtocol.register(host: host) { request in
                let auth = request.value(forHTTPHeaderField: "Authorization")
                if auth == "Bearer psk_user_a" {
                    // Simulate account B signing in while user A's /v1/me is in flight.
                    tokenStore.token = "psk_user_b"
                    return (
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"email":"a@b.co","status":"active","usage":{"usedSeconds":0,"limitSeconds":100}}"#.utf8)
                    )
                }
                // User B has no active subscription (402).
                return (
                    HTTPURLResponse(url: request.url!, statusCode: 402, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"error":"No subscription","status":"canceled"}"#.utf8)
                )
            }

            let error = await coordinator.refreshCloudCredentialsIfNeeded(generation: coordinator.modelLoadGeneration)
            #expect(observedToken == nil)
            #expect(error?.contains("canceled") == true)
        }
    }

    // MARK: - ModelRecommendation & Localization hardening

    @Test("OnDeviceModel.recommended ignores blank language entries and trims whitespace")
    func modelRecommendationNormalizesBlankAndPaddedCodes() {
        let expectedLocal: OnDeviceModel = OnDeviceModel.parakeetTDT06BV3.isSupportedOnCurrentHardware
            ? .parakeetTDT06BV3 : .largeV3Turbo
        #expect(OnDeviceModel.recommended(for: [""]) == expectedLocal)
        #expect(OnDeviceModel.recommended(for: ["", "   \n"]) == expectedLocal)
        #expect(OnDeviceModel.recommended(for: [" en ", "pl-PL", ""]) == expectedLocal)
        #expect(OnDeviceModel.recommended(for: [" en ", "hi"]) == .largeV3Turbo)
    }

    @Test("Localization.setOverride and resolvedCode synchronize safely across concurrent readers and writer")
    func localizationOverrideConcurrentReadWrite() async {
        defer { Localization.setOverride(nil) }
        let codes = ["en", "pl", "de", "fr", "zh-Hans"]

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                for index in 0..<200 {
                    Localization.setOverride(codes[index % codes.count])
                }
            }
            for _ in 0..<4 {
                group.addTask {
                    for _ in 0..<200 {
                        let resolved = Localization.resolvedCode
                        #expect(AppLanguage.supportedCodes.contains(resolved))
                    }
                }
            }
        }
    }
}
