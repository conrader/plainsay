import Foundation
import Observation
import Testing
@testable import PlainsayCore

let cloudHost = "cloud.plainsay.test"

private final class MemoryTokenStore: CloudTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    init(token: String? = nil) { stored = token }

    var token: String? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

@Suite("Plainsay Cloud client", .serialized)
@MainActor
struct PlainsayCloudTests {
    private func makeClient(token: String? = "psk_test") -> PlainsayCloudClient {
        PlainsayCloudClient(
            baseURL: "https://\(cloudHost)",
            tokenStore: MemoryTokenStore(token: token),
            session: MockURLProtocol.session()
        )
    }

    @Test("A 402 is reported as a subscription problem, not a generic failure")
    func surfacesMissingSubscription() async {
        MockURLProtocol.respond(host: cloudHost, status: 402, json: #"{"error":"No active subscription","status":"canceled"}"#)

        let client = makeClient()
        await #expect(throws: CloudError.noSubscription(status: "canceled")) {
            try await client.refreshAccount()
        }
    }

    @Test("Calls that need a token refuse before hitting the network")
    func refusesWithoutToken() async {
        let client = makeClient(token: nil)
        await #expect(throws: CloudError.notSignedIn) {
            try await client.refreshAccount()
        }
    }

    @Test("Account usage is parsed for the settings screen")
    func parsesAccount() async throws {
        MockURLProtocol.respond(host: cloudHost, json: """
        {"email":"a@b.co","status":"active","currentPeriodEnd":1790000000,
         "usage":{"usedSeconds":1234,"limitSeconds":54000}}
        """)

        let account = try await makeClient().refreshAccount()

        #expect(account.status == "active")
        #expect(account.isActive)
        #expect(account.usedSeconds == 1234)
    }

    @Test("past_due still counts as active so a retry does not lock you out mid-sentence")
    func pastDueStaysUsable() async throws {
        MockURLProtocol.respond(host: cloudHost, json: #"{"status":"past_due","usage":{"usedSeconds":0,"limitSeconds":1}}"#)
        #expect(try await makeClient().refreshAccount().isActive)
    }

    @Test("Signing out revokes the server session before dropping the token")
    func signOutClears() async throws {
        MockURLProtocol.respond(host: cloudHost, json: #"{"status":"active","usage":{"usedSeconds":0,"limitSeconds":1}}"#)
        MockURLProtocol.reset(host: cloudHost)

        let client = makeClient()
        _ = try await client.refreshAccount()
        #expect(client.account != nil)

        try await client.signOut()

        #expect(client.account == nil)
        #expect(!client.isSignedIn)
        let request = try #require(MockURLProtocol.lastRequest(for: cloudHost))
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/v1/auth/signout")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer psk_test")
    }

    @Test("A failed revocation keeps the token so sign-out can be retried")
    func failedSignOutCanRetry() async {
        MockURLProtocol.respond(host: cloudHost, status: 503, json: #"{"error":"temporarily unavailable"}"#)

        let client = makeClient()
        await #expect(throws: CloudError.http(status: 503, message: "temporarily unavailable")) {
            try await client.signOut()
        }

        #expect(client.isSignedIn)
    }

    @Test("An already-invalid server token is cleared locally")
    func invalidTokenClears() async throws {
        MockURLProtocol.respond(host: cloudHost, status: 401, json: #"{"error":"Unknown or revoked token"}"#)

        let client = makeClient()
        try await client.signOut()

        #expect(!client.isSignedIn)
    }

    @Test("An authorized 401 clears the revoked token and any stale active account")
    func authorized401ClearsSessionAndAccount() async throws {
        MockURLProtocol.respond(host: cloudHost, json: #"{"email":"a@b.co","status":"active","usage":{"usedSeconds":10,"limitSeconds":54000}}"#)
        let client = makeClient()
        _ = try await client.refreshAccount()
        #expect(client.account?.isActive == true)

        MockURLProtocol.respond(host: cloudHost, status: 401, json: #"{"error":"Unknown or revoked token"}"#)
        await #expect(throws: CloudError.http(status: 401, message: "Unknown or revoked token")) {
            try await client.refreshAccount()
        }

        #expect(!client.isSignedIn)
        #expect(client.sessionToken == nil)
        #expect(client.account == nil)
    }

    @Test("A 402 on account refresh replaces a stale active account with an inactive status")
    func subscription402ClearsStaleActiveAccount() async throws {
        MockURLProtocol.respond(host: cloudHost, json: #"{"email":"a@b.co","status":"active","usage":{"usedSeconds":10,"limitSeconds":54000}}"#)
        let client = makeClient()
        _ = try await client.refreshAccount()
        #expect(client.account?.isActive == true)

        MockURLProtocol.respond(host: cloudHost, status: 402, json: #"{"error":"No active subscription","status":"canceled"}"#)
        await #expect(throws: CloudError.noSubscription(status: "canceled")) {
            try await client.refreshAccount()
        }

        #expect(client.isSignedIn)
        #expect(client.account?.isActive == false)
        #expect(client.account?.status == "canceled")
        #expect(client.account?.email == "a@b.co")
    }

    @Test("isSignedIn notifies Observation subscribers when token state changes")
    func isSignedInIsObservable() async throws {
        MockURLProtocol.respond(host: cloudHost, json: #"{"token":"psk_fresh"}"#)
        let client = makeClient(token: nil)
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var isSet: Bool { lock.withLock { value } }
            func set() { lock.withLock { value = true } }
        }
        let observedChange = Flag()
        withObservationTracking {
            _ = client.isSignedIn
        } onChange: {
            observedChange.set()
        }

        try await client.verifyEmailCode("a@b.co", code: "123456")

        #expect(client.isSignedIn)
        #expect(observedChange.isSet)
    }

    @Test("Cloud reload surfaces subscription and server errors instead of asking signed-in users to sign in")
    func coordinatorSurfacesSpecificCloudFailures() async {
        let suite = "plainsay.tests.cloud-errors.\(UUID().uuidString)"
        let settings = PlainsaySettings(defaults: UserDefaults(suiteName: suite)!)
        settings.transcriptionSource = .cloud

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsay-cloud-err-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let client = makeClient(token: "psk_active")
        let coordinator = DictationCoordinator(
            settings: settings,
            history: TranscriptHistory(directory: tempDir.appending(path: "history")),
            pendingAudio: PendingAudioStore(directory: tempDir.appending(path: "pending")),
            cloud: client,
            recorder: FakeRecorder(),
            outputMute: FakeOutputMute(),
            inserter: FakeInserter(),
            makeCleaner: { _ in NoCleanup() },
            usesInjectedEngine: false
        )
        defer { ProviderFactory.cloudSessionToken = nil }

        // Server 503 while signed in must not tell the user to sign in.
        MockURLProtocol.respond(host: cloudHost, status: 503, json: #"{"error":"Service temporarily unavailable"}"#)
        await coordinator.reloadModel()
        if case .failed(let message) = coordinator.modelState {
            #expect(message.contains("Service temporarily unavailable"))
            #expect(!message.contains("Sign in to Plainsay Cloud"))
        } else {
            Issue.record("expected .failed for 503, got \(coordinator.modelState)")
        }

        // 402 while signed in must surface subscription status, not sign-in prompt.
        MockURLProtocol.respond(host: cloudHost, status: 402, json: #"{"error":"No active subscription","status":"canceled"}"#)
        await coordinator.reloadModel()
        if case .failed(let message) = coordinator.modelState {
            #expect(message.contains("canceled"))
            #expect(!message.contains("Sign in to Plainsay Cloud"))
        } else {
            Issue.record("expected .failed for 402, got \(coordinator.modelState)")
        }

        // 401 clears token and asks user to sign in.
        MockURLProtocol.respond(host: cloudHost, status: 401, json: #"{"error":"Unknown or revoked token"}"#)
        await coordinator.reloadModel()
        #expect(!client.isSignedIn)
        if case .failed(let message) = coordinator.modelState {
            #expect(message.contains("Sign in to Plainsay Cloud"))
        } else {
            Issue.record("expected .failed for 401, got \(coordinator.modelState)")
        }
    }
}

/// Collects a state callback that the factory hands out as `@Sendable`.
private final class StateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: SpeechModelLoadState?
    var value: SpeechModelLoadState? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

@Suite("On-device stays the default")
@MainActor
struct OnDeviceDefaultTests {
    private func freshSettings() -> PlainsaySettings {
        PlainsaySettings(defaults: UserDefaults(suiteName: "plainsay.tests.\(UUID().uuidString)")!)
    }

    @Test("A fresh install transcribes on this Mac")
    func defaultsToOnDevice() {
        // The product's claim is that audio does not leave the machine. Any
        // change that flips this default breaks the promise, not just a
        // preference, so it is asserted rather than assumed.
        #expect(freshSettings().transcriptionSource == .onDevice)
    }

    @Test("Only the on-device source keeps audio local")
    func sourcesDeclareWhetherAudioLeaves() {
        #expect(!TranscriptionSource.onDevice.leavesTheMachine)
        #expect(TranscriptionSource.remote.leavesTheMachine)
        #expect(TranscriptionSource.cloud.leavesTheMachine)
    }

    @Test("Choosing Cloud without a session token does not silently fall back")
    func cloudWithoutCredentialsReportsFailure() async {
        let settings = freshSettings()
        settings.transcriptionSource = .cloud
        settings.model = .parakeetTDT06BV3
        ProviderFactory.cloudSessionToken = nil

        let box = StateBox()
        let engine = ProviderFactory.makeEngine(settings) { box.value = $0 }
        let reported = box.value

        // Working dictation that quietly ignores the paid setting would hide a
        // billing problem behind an apparently fine app.
        if case .failed = reported {} else {
            Issue.record("expected a failure state, got \(String(describing: reported))")
        }

        do {
            try await engine.prepare()
            Issue.record("missing Cloud credentials unexpectedly prepared a local engine")
        } catch {
            #expect(error.localizedDescription.contains("Sign in to Plainsay Cloud"))
        }
    }

    @Test("The Cloud session token is never written to settings")
    func credentialsAreNotPersisted() {
        let suite = "plainsay.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = PlainsaySettings(defaults: defaults)
        settings.transcriptionSource = .cloud

        ProviderFactory.cloudSessionToken = "psk_secret"
        defer { ProviderFactory.cloudSessionToken = nil }

        // The token that authenticates transcription and cleanup must not
        // survive a restart on disk.
        let dump = defaults.dictionaryRepresentation().description
        #expect(!dump.contains("psk_secret"))
    }
}

let cloudTranscribeHost = "cloud-transcribe.plainsay.test"

@Suite("Cloud transcription engine", .serialized)
struct CloudTranscriptionEngineTests {
    private func tone(seconds: Double = 1.0) -> [Float] {
        let count = Int(seconds * whisperSampleRate)
        return (0..<count).map { i in sin(2 * .pi * 440 * Float(i) / Float(whisperSampleRate)) * 0.3 }
    }

    private func makeEngine(language: String? = nil) -> CloudTranscriptionEngine {
        CloudTranscriptionEngine(
            baseURL: "https://\(cloudTranscribeHost)",
            sessionToken: "psk_test",
            language: language,
            session: MockURLProtocol.session()
        )
    }

    @Test("Posts AAC audio with the session token and the client's own duration")
    func requestShape() async throws {
        MockURLProtocol.respond(host: cloudTranscribeHost, json: #"{"text":"hello there"}"#)
        MockURLProtocol.reset(host: cloudTranscribeHost)

        _ = try await makeEngine(language: "pl").transcribe(samples: tone(seconds: 2), prompt: "Plainsay")

        let request = try #require(MockURLProtocol.lastRequest(for: cloudTranscribeHost))
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer psk_test")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == AudioUploadFormat.m4a.mimeType)

        let url = try #require(request.url)
        #expect(url.path == "/v1/transcribe")
        #expect(url.query == nil)

        let encoded = try #require(request.value(forHTTPHeaderField: "X-Plainsay-Metadata"))
        var base64 = encoded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        let metadataData = try #require(Data(base64Encoded: base64))
        let metadata = try #require(try JSONSerialization.jsonObject(with: metadataData) as? [String: Any])
        #expect(metadata["language"] as? String == "pl")
        #expect(metadata["prompt"] as? String == "Plainsay")
        // Duration comes from the sample count the client actually recorded,
        // not from re-parsing the encoded upload — the server trusts this
        // value for both the fair-use cap and its own usage accounting.
        let seconds = try #require(metadata["durationSeconds"] as? Double)
        #expect(abs(seconds - 2.0) < 0.01)
    }

    @Test("A 402 reports the subscription as the problem")
    func mapsSubscriptionRequired() async {
        MockURLProtocol.respond(host: cloudTranscribeHost, status: 402, json: #"{"error":"No active subscription"}"#)

        await #expect(throws: TranscriptionError.self) {
            try await self.makeEngine().transcribe(samples: tone(), prompt: nil)
        }
    }

    @Test("A 429 reports the fair-use limit as the problem")
    func mapsFairUseLimit() async {
        MockURLProtocol.respond(host: cloudTranscribeHost, status: 429, json: #"{"error":"limit reached"}"#)

        await #expect(throws: TranscriptionError.self) {
            try await self.makeEngine().transcribe(samples: tone(), prompt: nil)
        }
    }

    @Test("A 401 asks the user to sign in rather than dumping raw JSON")
    func mapsUnauthorizedToSignInPrompt() async {
        MockURLProtocol.respond(host: cloudTranscribeHost, status: 401, json: #"{"error":"Unknown or revoked token"}"#)

        do {
            _ = try await makeEngine().transcribe(samples: tone(), prompt: nil)
            Issue.record("expected 401 to throw")
        } catch {
            #expect(error.localizedDescription.contains("Sign in to Plainsay Cloud"))
            #expect(!error.localizedDescription.contains("{"))
        }
    }

    @Test("Other HTTP errors extract the server error string from JSON instead of raw braces")
    func extractsJSONErrorOnHTTPFailure() async {
        MockURLProtocol.respond(host: cloudTranscribeHost, status: 503, json: #"{"error":"Upstream overloaded"}"#)

        do {
            _ = try await makeEngine().transcribe(samples: tone(), prompt: nil)
            Issue.record("expected 503 to throw")
        } catch {
            #expect(error.localizedDescription.contains("Upstream overloaded"))
            #expect(!error.localizedDescription.contains("{"))
        }
    }

    @Test("Empty audio never reaches the network")
    func emptyAudioSkipsUpload() async throws {
        MockURLProtocol.reset(host: cloudTranscribeHost)
        let text = try await makeEngine().transcribe(samples: [], prompt: nil)
        #expect(text.isEmpty)
        #expect(MockURLProtocol.lastRequest(for: cloudTranscribeHost) == nil)
    }
}

let cloudCleanupHost = "cloud-cleanup.plainsay.test"

@Suite("Cloud cleanup service", .serialized)
struct CloudCleanupServiceTests {
    private func makeService() -> CloudCleanupService {
        CloudCleanupService(
            baseURL: "https://\(cloudCleanupHost)",
            sessionToken: "psk_test",
            session: MockURLProtocol.session()
        )
    }

    @Test("Posts the transcript and vocabulary hint with the session token, not a provider key")
    func requestShape() async throws {
        MockURLProtocol.respond(host: cloudCleanupHost, json: #"{"text":"I'll be there Tuesday."}"#)
        MockURLProtocol.reset(host: cloudCleanupHost)

        let result = try await makeService()
            .clean("um i'll uh be there tuesday", dictionary: TermDictionary(terms: ["Plainsay"]), style: .plain)

        #expect(result == "I'll be there Tuesday.")

        let request = try #require(MockURLProtocol.lastRequest(for: cloudCleanupHost))
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer psk_test")
        #expect(request.url?.path == "/v1/cleanup")

        let body = try #require(MockURLProtocol.lastBody(for: cloudCleanupHost))
        let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(root["transcript"] as? String == "um i'll uh be there tuesday")
        #expect((root["terms"] as? String)?.contains("Plainsay") == true)
        // The system prompt lives server-side now — the request carries no
        // API key and no prompt text, only the transcript and a vocabulary hint.
        #expect(root["key"] == nil)
    }

    // Email layout and translation are both gated on holding a Cloud
    // subscription, and this is the route a subscriber's dictation takes. When
    // the style was not sent, the only people entitled to those features were
    // the only people for whom they did nothing — and nothing failed, so
    // nothing said so. These assert the exact field names `/v1/cleanup` reads;
    // plainsay-server has a matching test on its side.

    @Test("Plain dictation sends no style fields at all")
    func plainSendsNoStyle() async throws {
        MockURLProtocol.respond(host: cloudCleanupHost, json: #"{"text":"ok"}"#)
        MockURLProtocol.reset(host: cloudCleanupHost)

        _ = try await makeService().clean("hello", dictionary: TermDictionary(), style: .plain)

        let root = try Self.lastBodyObject()
        #expect(root["layout"] == nil)
        #expect(root["translateTo"] == nil)
    }

    @Test("Email layout reaches the server")
    func emailLayoutIsSent() async throws {
        MockURLProtocol.respond(host: cloudCleanupHost, json: #"{"text":"ok"}"#)
        MockURLProtocol.reset(host: cloudCleanupHost)

        _ = try await makeService().clean(
            "hello", dictionary: TermDictionary(), style: CleanupStyle(layout: .email)
        )

        let root = try Self.lastBodyObject()
        #expect(root["layout"] as? String == "email")
        #expect(root["translateTo"] == nil)
    }

    @Test("The translation target reaches the server")
    func translationTargetIsSent() async throws {
        MockURLProtocol.respond(host: cloudCleanupHost, json: #"{"text":"ok"}"#)
        MockURLProtocol.reset(host: cloudCleanupHost)

        _ = try await makeService().clean(
            "hello", dictionary: TermDictionary(), style: CleanupStyle(translateTo: "en")
        )

        let root = try Self.lastBodyObject()
        #expect(root["translateTo"] as? String == "en")
    }

    @Test("An email that is also translated sends both")
    func emailAndTranslationCompose() async throws {
        MockURLProtocol.respond(host: cloudCleanupHost, json: #"{"text":"ok"}"#)
        MockURLProtocol.reset(host: cloudCleanupHost)

        _ = try await makeService().clean(
            "hello",
            dictionary: TermDictionary(),
            style: CleanupStyle(layout: .email, translateTo: "en")
        )

        let root = try Self.lastBodyObject()
        #expect(root["layout"] as? String == "email")
        #expect(root["translateTo"] as? String == "en")
    }

    @Test("The request still carries no prompt text")
    func sendsNoPromptText() async throws {
        // The server composes the instruction. A client that could supply
        // wording could make a key Plainsay pays for do anything at all.
        MockURLProtocol.respond(host: cloudCleanupHost, json: #"{"text":"ok"}"#)
        MockURLProtocol.reset(host: cloudCleanupHost)

        _ = try await makeService().clean(
            "hello", dictionary: TermDictionary(),
            style: CleanupStyle(layout: .email, translateTo: "de")
        )

        let root = try Self.lastBodyObject()
        #expect(Set(root.keys).isSubset(of: ["transcript", "terms", "layout", "translateTo"]))
    }

    private static func lastBodyObject() throws -> [String: Any] {
        let body = try #require(MockURLProtocol.lastBody(for: cloudCleanupHost))
        return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    @Test("A 402 reports the subscription as the problem")
    func mapsSubscriptionRequired() async {
        MockURLProtocol.respond(host: cloudCleanupHost, status: 402, json: #"{"error":"No active subscription"}"#)

        await #expect(throws: CleanupError.self) {
            try await self.makeService().clean("hello", dictionary: TermDictionary(), style: .plain)
        }
    }

    // The statuses `/v1/cleanup` answers with when the upstream model fails,
    // asserted here because nothing else does.
    //
    // 502 was the only one the server could produce; it now answers 504 when
    // it runs out of time, so that a timeout stops surfacing as the unhandled
    // 500 it used to be. That is a change on the other side of a boundary this
    // client never tested: `clean` has no per-status branch at all, only one
    // `(200..<300)` range check, so every one of these throws and
    // `DictationCoordinator` keeps the raw transcript. Which is exactly the
    // shape of the bug the style and layout fields had — every unit test on
    // both sides green, and none of them crossing the boundary. So: a test
    // that crosses it.
    //
    // If a future status *should* be treated differently — a 429 that ought to
    // back off rather than silently degrade, say — this test fails and says so,
    // rather than the behaviour quietly being whatever the range check happens
    // to do.
    @Test(
        "Every upstream-failure status degrades to the raw transcript, including the new 504",
        arguments: [500, 502, 503, 504]
    )
    func upstreamFailureStatusesThrowRatherThanReturningNothing(status: Int) async {
        // The body the server actually sends on all of them.
        MockURLProtocol.respond(host: cloudCleanupHost, status: status, json: #"{"error":"Cleanup service failed"}"#)

        await #expect(throws: CleanupError.http(status: status, body: #"{"error":"Cleanup service failed"}"#)) {
            try await self.makeService().clean("hello", dictionary: TermDictionary(), style: .plain)
        }
    }

    @Test("A success body missing its text is a failure, not an empty dictation")
    func emptyTextIsNotSilentSuccess() async {
        // A 200 with no usable text would otherwise replace someone's
        // dictation with nothing, which is worse than any error status: the
        // raw-transcript fallback only runs if `clean` throws.
        MockURLProtocol.respond(host: cloudCleanupHost, json: #"{"text":"   "}"#)

        await #expect(throws: CleanupError.emptyResponse) {
            try await self.makeService().clean("hello", dictionary: TermDictionary(), style: .plain)
        }
    }

    @Test("Empty transcripts never reach the network")
    func emptyTranscriptSkipsUpload() async throws {
        MockURLProtocol.reset(host: cloudCleanupHost)
        let text = try await makeService().clean("   ", dictionary: TermDictionary(), style: .plain)
        #expect(text.isEmpty)
        #expect(MockURLProtocol.lastRequest(for: cloudCleanupHost) == nil)
    }
}
