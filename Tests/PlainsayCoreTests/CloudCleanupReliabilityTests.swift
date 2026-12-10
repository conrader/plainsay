import CoreAudio
import Foundation
import Testing
@testable import PlainsayCore

private final class ReliabilityTokenStore: CloudTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    init(token: String? = nil) { stored = token }

    var token: String? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Captures requests and invokes a custom handler per host for race/cancellation tests.
private final class AsyncStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var handlers:
        [String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]
    private static let lock = NSLock()

    static func register(host: String, handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.withLock { handlers[host] = handler }
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AsyncStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host() ?? ""
        guard let handler = Self.lock.withLock({ Self.handlers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Cloud & cleanup provider reliability", .serialized)
struct CloudCleanupReliabilityTests {
    @Test("OpenAI-compatible cleanup trims apiKey and trailing slashes and maps URLError.cancelled to CancellationError")
    func openAICleanupTrimmingAndCancellation() async throws {
        let host = "oai-rel-\(UUID().uuidString).plainsay.test"
        MockURLProtocol.reset(host: host)
        MockURLProtocol.respond(host: host, json: #"{"choices":[{"message":{"content":"Clean text."}}]}"#)

        let blankKey = OpenAICompatibleCleanupService(
            baseURL: "https://\(host)/v1",
            apiKey: "   \n ",
            model: "gpt-5-mini",
            session: MockURLProtocol.session()
        )
        await #expect(throws: CleanupError.missingAPIKey) {
            _ = try await blankKey.clean("hello", dictionary: TermDictionary(), style: .plain)
        }

        let service = OpenAICompatibleCleanupService(
            baseURL: "  https://\(host)/v1///  ",
            apiKey: "  sk-test-oai\n",
            model: "  gpt-5-mini  ",
            session: MockURLProtocol.session()
        )
        let cleaned = try await service.clean("hello", dictionary: TermDictionary(), style: .plain)
        #expect(cleaned == "Clean text.")

        let request = try #require(MockURLProtocol.lastRequest(for: host))
        #expect(request.url?.absoluteString == "https://\(host)/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-oai")

        MockURLProtocol.fail(host: host, error: URLError(.cancelled))
        await #expect(throws: CancellationError.self) {
            _ = try await service.clean("hello", dictionary: TermDictionary(), style: .plain)
        }
    }

    @Test("Anthropic cleanup trims apiKey and maps URLError.cancelled to CancellationError")
    func anthropicCleanupTrimmingAndCancellation() async throws {
        let blankKey = AnthropicCleanupService(apiKey: "  \t\n ", session: AsyncStubURLProtocol.session())
        await #expect(throws: CleanupError.missingAPIKey) {
            _ = try await blankKey.clean("hello", dictionary: TermDictionary(), style: .plain)
        }

        final class HeaderBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String?
            var apiKey: String? {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let captured = HeaderBox()
        AsyncStubURLProtocol.register(host: anthropicHost) { request in
            captured.apiKey = request.value(forHTTPHeaderField: "x-api-key")
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"content":[{"type":"text","text":"Clean."}]}"#.utf8)
            )
        }
        let service = AnthropicCleanupService(apiKey: "  sk-ant-test\n", session: AsyncStubURLProtocol.session())
        #expect(try await service.clean("hello", dictionary: TermDictionary(), style: .plain) == "Clean.")
        #expect(captured.apiKey == "sk-ant-test")

        AsyncStubURLProtocol.register(host: anthropicHost) { _ in throw URLError(.cancelled) }
        await #expect(throws: CancellationError.self) {
            _ = try await service.clean("hello", dictionary: TermDictionary(), style: .plain)
        }
    }

    @Test("Gemini cleanup trims apiKey and maps URLError.cancelled to CancellationError")
    func geminiCleanupTrimmingAndCancellation() async throws {
        let blankKey = GeminiCleanupService(apiKey: "  \n ", session: AsyncStubURLProtocol.session())
        await #expect(throws: CleanupError.missingAPIKey) {
            _ = try await blankKey.clean("hello", dictionary: TermDictionary(), style: .plain)
        }

        final class HeaderBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String?
            var apiKey: String? {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let captured = HeaderBox()
        AsyncStubURLProtocol.register(host: geminiHost) { request in
            captured.apiKey = request.value(forHTTPHeaderField: "x-goog-api-key")
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"candidates":[{"content":{"parts":[{"text":"Clean."}]}}]}"#.utf8)
            )
        }
        let service = GeminiCleanupService(apiKey: "  gem-test-key\n", session: AsyncStubURLProtocol.session())
        #expect(try await service.clean("hello", dictionary: TermDictionary(), style: .plain) == "Clean.")
        #expect(captured.apiKey == "gem-test-key")

        AsyncStubURLProtocol.register(host: geminiHost) { _ in throw URLError(.cancelled) }
        await #expect(throws: CancellationError.self) {
            _ = try await service.clean("hello", dictionary: TermDictionary(), style: .plain)
        }
    }

    @Test("CloudCleanupService trims sessionToken and trailing slashes and maps URLError.cancelled to CancellationError")
    func cloudCleanupTrimmingAndCancellation() async throws {
        let host = "cloud-clean-rel-\(UUID().uuidString).plainsay.test"
        MockURLProtocol.reset(host: host)
        MockURLProtocol.respond(host: host, json: #"{"text":"Polished."}"#)

        let blankToken = CloudCleanupService(
            baseURL: "https://\(host)",
            sessionToken: "   \n ",
            session: MockURLProtocol.session()
        )
        await #expect(throws: CleanupError.missingAPIKey) {
            _ = try await blankToken.clean("hello", dictionary: TermDictionary(), style: .plain)
        }

        let service = CloudCleanupService(
            baseURL: "  https://\(host)///  ",
            sessionToken: "  psk_clean\n",
            session: MockURLProtocol.session()
        )
        #expect(try await service.clean("hello", dictionary: TermDictionary(), style: .plain) == "Polished.")

        let request = try #require(MockURLProtocol.lastRequest(for: host))
        #expect(request.url?.absoluteString == "https://\(host)/v1/cleanup")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer psk_clean")

        MockURLProtocol.fail(host: host, error: URLError(.cancelled))
        await #expect(throws: CancellationError.self) {
            _ = try await service.clean("hello", dictionary: TermDictionary(), style: .plain)
        }
    }

    @Test("CloudTranscriptionEngine validates token/endpoint, trims inputs, and maps URLError.cancelled to CancellationError")
    func cloudTranscriptionValidationTrimmingAndCancellation() async throws {
        let host = "cloud-tx-rel-\(UUID().uuidString).plainsay.test"
        let samples = (0..<1600).map { i in sin(2 * .pi * 440 * Float(i) / Float(whisperSampleRate)) * 0.2 }

        for badToken in ["", "   \n "] {
            let engine = CloudTranscriptionEngine(
                baseURL: "https://\(host)",
                sessionToken: badToken,
                session: MockURLProtocol.session()
            )
            await #expect(throws: TranscriptionError.self) { try await engine.prepare() }
            await #expect(throws: TranscriptionError.self) { _ = try await engine.transcribe(samples: samples, prompt: nil) }
        }

        for badURL in ["", "   ", "localhost:8080", "ftp://\(host)", "https://"] {
            let engine = CloudTranscriptionEngine(
                baseURL: badURL,
                sessionToken: "psk_test",
                session: MockURLProtocol.session()
            )
            await #expect(throws: TranscriptionError.self) { try await engine.prepare() }
            await #expect(throws: TranscriptionError.self) { _ = try await engine.transcribe(samples: samples, prompt: nil) }
        }

        MockURLProtocol.reset(host: host)
        MockURLProtocol.respond(host: host, json: #"{"text":"hello world"}"#)

        let engine = CloudTranscriptionEngine(
            baseURL: "  https://\(host)///  ",
            sessionToken: "  psk_tx\n",
            language: "   ",
            session: MockURLProtocol.session()
        )
        try await engine.prepare()
        #expect(try await engine.transcribe(samples: samples, prompt: nil) == "hello world")

        let request = try #require(MockURLProtocol.lastRequest(for: host))
        #expect(request.url?.absoluteString == "https://\(host)/v1/transcribe")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer psk_tx")

        let encoded = try #require(request.value(forHTTPHeaderField: "X-Plainsay-Metadata"))
        var base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        let metadataData = try #require(Data(base64Encoded: base64))
        let metadata = try #require(try JSONSerialization.jsonObject(with: metadataData) as? [String: Any])
        #expect(metadata["language"] == nil)

        MockURLProtocol.fail(host: host, error: URLError(.cancelled))
        await #expect(throws: CancellationError.self) {
            _ = try await engine.transcribe(samples: samples, prompt: nil)
        }
    }
}

@Suite("PlainsayCloudClient reliability", .serialized)
@MainActor
struct PlainsayCloudReliabilityTests {
    @Test("Maps URLError.cancelled to CancellationError instead of CloudError.network")
    func mapsCancellationToCancellationError() async {
        let host = "cloud-cancel-\(UUID().uuidString).plainsay.test"
        MockURLProtocol.fail(host: host, error: URLError(.cancelled))

        let client = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: ReliabilityTokenStore(token: "psk_test"),
            session: MockURLProtocol.session()
        )

        await #expect(throws: CancellationError.self) {
            try await client.refreshAccount()
        }
    }

    @Test("Rejects schemeless baseURL, non-HTTP billing URLs, whitespace tokens, and non-JSON 200 responses")
    func validatesURLsTokensAndJSON() async {
        let host = "cloud-validate-\(UUID().uuidString).plainsay.test"

        let whitespaceClient = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: ReliabilityTokenStore(token: "   \n "),
            session: MockURLProtocol.session()
        )
        #expect(!whitespaceClient.isSignedIn)
        #expect(whitespaceClient.sessionToken == nil)
        await #expect(throws: CloudError.notSignedIn) {
            try await whitespaceClient.refreshAccount()
        }

        let badBaseClient = PlainsayCloudClient(
            baseURL: "   ",
            tokenStore: ReliabilityTokenStore(token: "psk_test"),
            session: MockURLProtocol.session()
        )
        await #expect(throws: CloudError.malformedResponse) {
            try await badBaseClient.refreshAccount()
        }

        let client = PlainsayCloudClient(
            baseURL: "  https://\(host)/// ",
            tokenStore: ReliabilityTokenStore(token: "psk_test"),
            session: MockURLProtocol.session()
        )

        MockURLProtocol.respond(host: host, status: 200, json: "<html>captive portal</html>")
        await #expect(throws: CloudError.malformedResponse) {
            try await client.refreshAccount()
        }

        MockURLProtocol.respond(host: host, status: 200, json: #"{"url":"javascript:alert(1)"}"#)
        await #expect(throws: CloudError.malformedResponse) {
            _ = try await client.checkoutURL(annual: false)
        }

        MockURLProtocol.respond(host: host, status: 200, json: #"{"url":"file:///etc/passwd"}"#)
        await #expect(throws: CloudError.malformedResponse) {
            _ = try await client.portalURL()
        }
    }

    @Test("An in-flight 401 from an old token does not clear a newer token stored mid-request")
    func stale401DoesNotWipeFreshToken() async {
        let host = "cloud-race-401-\(UUID().uuidString).plainsay.test"
        let store = ReliabilityTokenStore(token: "psk_old")

        AsyncStubURLProtocol.register(host: host) { request in
            // Simulate a concurrent sign-in storing a fresh token while the
            // old-token request is in flight.
            store.token = "psk_fresh"
            return (
                HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
                Data(#"{"error":"revoked"}"#.utf8)
            )
        }

        let client = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: store,
            session: AsyncStubURLProtocol.session()
        )

        await #expect(throws: CloudError.http(status: 401, message: "revoked")) {
            try await client.refreshAccount()
        }

        #expect(store.token == "psk_fresh")
        #expect(client.isSignedIn)
        #expect(client.sessionToken == "psk_fresh")
    }

    @Test("An in-flight refreshAccount completing after sign-out does not resurrect account state")
    func staleRefreshDoesNotResurrectAccountAfterSignOut() async throws {
        let host = "cloud-race-refresh-\(UUID().uuidString).plainsay.test"
        let store = ReliabilityTokenStore(token: "psk_old")

        AsyncStubURLProtocol.register(host: host) { request in
            // Simulate sign-out clearing the token while refreshAccount is in flight.
            store.token = nil
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"email":"a@b.co","status":"active","usage":{"usedSeconds":10,"limitSeconds":54000}}"#.utf8)
            )
        }

        let client = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: store,
            session: AsyncStubURLProtocol.session()
        )

        _ = try await client.refreshAccount()
        #expect(client.account == nil)
        #expect(!client.isSignedIn)
    }

    @Test("ProviderFactory and PolishingReadiness treat whitespace-only cloud tokens and keys as missing")
    func providerFactoryRejectsWhitespaceCredentials() {
        #expect(
            ProviderFactory.polishingReadiness(
                cleanupEnabled: true,
                provider: .plainsay,
                hasKey: false,
                cloudSessionToken: "   \n "
            ) == .needsSubscription
        )

        let settings = PlainsaySettings(defaults: UserDefaults(suiteName: "plainsay.rel.\(UUID().uuidString)")!)
        settings.cleanupEnabled = true
        settings.cleanupProvider = .plainsay
        ProviderFactory.cloudSessionToken = "   "
        defer { ProviderFactory.cloudSessionToken = nil }

        #expect(ProviderFactory.makeCleaner(settings) is NoCleanup)

        settings.transcriptionSource = .cloud
        let engine = ProviderFactory.makeEngine(settings) { _ in }
        #expect(!(engine is CloudTranscriptionEngine))
    }
}

@Suite("Audio encoding, output mute, and language evidence reliability")
struct AudioMuteLanguageReliabilityTests {
    @Test("AACEncoder sanitizes non-finite and out-of-range samples, handles short buffers, and rejects invalid sample rates")
    func aacEncoderEdgeCases() throws {
        var dirtySamples = (0..<1600).map { i in sin(2 * .pi * 440 * Float(i) / Float(whisperSampleRate)) * 0.25 }
        dirtySamples[0] = .nan
        dirtySamples[1] = .infinity
        dirtySamples[2] = -.infinity
        dirtySamples[3] = 4.0
        dirtySamples[4] = -4.0

        let dirtyEncoded = try #require(AACEncoder.encode(samples: dirtySamples))
        #expect(dirtyEncoded.count > 100)
        #expect(String(decoding: dirtyEncoded[4..<8], as: UTF8.self) == "ftyp")

        // Very short buffers must not crash; if CoreAudio produces a container it must be valid MP4.
        if let tiny = AACEncoder.encode(samples: [0.1]) {
            #expect(tiny.count > 8)
            #expect(String(decoding: tiny[4..<8], as: UTF8.self) == "ftyp")
        }

        #expect(AACEncoder.encode(samples: [0.1, 0.2], sampleRate: 0) == nil)
        #expect(AACEncoder.encode(samples: [0.1, 0.2], sampleRate: -16_000) == nil)
        #expect(AACEncoder.encode(samples: [0.1, 0.2], sampleRate: .nan) == nil)
        #expect(AACEncoder.encode(samples: [0.1, 0.2], sampleRate: .infinity) == nil)
    }

    private final class FakeAudioState: @unchecked Sendable {
        private let lock = NSLock()
        var defaultDevice: AudioDeviceID? = 10
        var present: Set<AudioDeviceID> = [10, 20]
        var unreadableMute: Set<AudioDeviceID> = []
        var muted: [AudioDeviceID: Bool] = [10: false, 20: false]
        var settable: Set<AudioDeviceID> = [10, 20]
        var setCalls: [(Bool, AudioDeviceID)] = []

        func makeBackend() -> SystemOutputMute.Backend {
            SystemOutputMute.Backend(
                defaultOutputDevice: { self.lock.withLock { self.defaultDevice } },
                isDevicePresent: { id in self.lock.withLock { self.present.contains(id) } },
                isMuted: { id in
                    self.lock.withLock {
                        guard self.present.contains(id), !self.unreadableMute.contains(id) else { return nil }
                        return self.muted[id]
                    }
                },
                setMuted: { value, id in
                    self.lock.withLock {
                        guard self.present.contains(id), self.settable.contains(id) else { return false }
                        self.muted[id] = value
                        self.setCalls.append((value, id))
                        return true
                    }
                }
            )
        }
    }

    @Test("SystemOutputMute restores the muted device across default-device changes and on deinit")
    @MainActor
    func systemOutputMuteSafety() {
        // 1. Default output changes mid-dictation: restore() unmutes original device 10.
        let state1 = FakeAudioState()
        let mute1 = SystemOutputMute(backend: state1.makeBackend())
        mute1.mute()
        #expect(state1.muted[10] == true)
        state1.defaultDevice = 20
        mute1.restore()
        #expect(state1.muted[10] == false)
        #expect(state1.muted[20] == false)

        // 2. Already muted by user: untouched on mute() and stays muted on restore().
        let state2 = FakeAudioState()
        state2.muted[10] = true
        let mute2 = SystemOutputMute(backend: state2.makeBackend())
        mute2.mute()
        mute2.restore()
        #expect(state2.setCalls.isEmpty)
        #expect(state2.muted[10] == true)

        // 3. Deallocating while muted automatically unmutes instead of leaving the Mac permanently muted.
        let state3 = FakeAudioState()
        do {
            let scopedMute = SystemOutputMute(backend: state3.makeBackend())
            scopedMute.mute()
            #expect(state3.muted[10] == true)
        }
        #expect(state3.muted[10] == false)
    }

    @Test("SystemOutputMute retries after transient write/read failures and clears confirmed removal")
    @MainActor
    func systemOutputMuteRetriesFailedRestore() {
        let state = FakeAudioState()
        let mute = SystemOutputMute(backend: state.makeBackend())
        mute.mute()
        #expect(state.muted[10] == true)

        // Transient write + read failure on a still-present device keeps tracking and retries later.
        state.defaultDevice = 20
        state.settable.remove(10)
        state.unreadableMute.insert(10)
        mute.restore()
        #expect(state.muted[10] == true)

        state.unreadableMute.remove(10)
        state.settable.insert(10)
        mute.restore()
        #expect(state.muted[10] == false)
        #expect(state.muted[20] == false)
        #expect(state.setCalls.map { $0.1 } == [10, 10])

        // Confirmed device removal clears tracking so subsequent dictations can mute the new default output.
        state.defaultDevice = 10
        mute.mute()
        #expect(state.muted[10] == true)
        state.present.remove(10)
        state.muted.removeValue(forKey: 10)
        state.settable.remove(10)
        state.defaultDevice = 20
        mute.restore()
        mute.mute()
        #expect(state.muted[20] == true)
        mute.restore()
        #expect(state.muted[20] == false)
    }

    @Test("LanguageEvidence does not false-positive on Norwegian, Swedish, Lithuanian, Azerbaijani, or blank language entries")
    func languageEvidenceSharedLetters() {
        // Nordic ø/å must not be flagged for Norwegian or Swedish speakers.
        #expect(!LanguageEvidence.isOutsideSpokenLanguages("Gå på søndag", spokenLanguages: ["no"]))
        #expect(!LanguageEvidence.isOutsideSpokenLanguages("Gå på søndag", spokenLanguages: ["nn"]))
        #expect(!LanguageEvidence.isOutsideSpokenLanguages("På återseende", spokenLanguages: ["sv"]))
        #expect(!LanguageEvidence.isOutsideSpokenLanguages("Gå på søndag", spokenLanguages: ["da"]))
        // Still caught when the speaker speaks none of the Nordic languages.
        #expect(LanguageEvidence.isOutsideSpokenLanguages("Gå på søndag", spokenLanguages: ["en", "pl"]))

        // Shared letters ą/ę (Polish/Lithuanian) and ı (Turkish/Azerbaijani).
        #expect(!LanguageEvidence.isOutsideSpokenLanguages("ąžuolas", spokenLanguages: ["lt"]))
        #expect(!LanguageEvidence.isOutsideSpokenLanguages("qız", spokenLanguages: ["az"]))
        #expect(LanguageEvidence.isOutsideSpokenLanguages("ąžuolas", spokenLanguages: ["en", "cs"]))

        // Shared letters are not attributed exclusively to a single language.
        #expect(LanguageEvidence.languages(in: "sø på").isEmpty)

        // Whitespace-only language lists behave like empty auto-detect.
        #expect(!LanguageEvidence.isOutsideSpokenLanguages("řeka", spokenLanguages: ["", "   "]))
    }
}
