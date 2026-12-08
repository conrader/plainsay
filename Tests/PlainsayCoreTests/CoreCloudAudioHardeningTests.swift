#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import CryptoKit
import Foundation
import Testing
@testable import PlainsayCore

private final class HardeningTokenStore: CloudTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    init(token: String? = nil) { stored = token }

    var token: String? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class HardeningURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers:
        [String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]
    nonisolated(unsafe) private static var hitHosts: Set<String> = []

    static func register(
        host: String,
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) {
        lock.withLock { handlers[host] = handler }
    }

    static func clear(host: String) {
        lock.withLock {
            handlers[host] = nil
            hitHosts.remove(host)
        }
    }

    static func wasHit(host: String) -> Bool {
        lock.withLock { hitHosts.contains(host) }
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HardeningURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host() ?? ""
        Self.lock.withLock { _ = Self.hitHosts.insert(host) }
        guard let handler = Self.lock.withLock({ Self.handlers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Core cloud, networking, and audio hardening")
struct CoreCloudAudioHardeningTests {
    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-core-hardening-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            _ = chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        try body(dir)
    }

    // MARK: - URL & Credential Validation

    @Test("Cloud services reject non-loopback HTTP, userinfo, and query/fragment in baseURL while allowing loopback HTTP")
    @MainActor
    func cloudEndpointSecurityValidation() async throws {
        let session = HardeningURLProtocol.session()

        let badCloudBases = [
            "http://api.plainsay.app",
            "https://user:pass@api.plainsay.app",
            "https://api.plainsay.app?redirect=evil",
            "https://api.plainsay.app#frag",
        ]
        for bad in badCloudBases {
            let client = PlainsayCloudClient(
                baseURL: bad,
                tokenStore: HardeningTokenStore(token: "psk_test"),
                session: session
            )
            await #expect(throws: CloudError.malformedResponse) {
                try await client.refreshAccount()
            }

            let cleaner = CloudCleanupService(baseURL: bad, sessionToken: "psk_test", session: session)
            await #expect(throws: CleanupError.invalidEndpoint(bad)) {
                try await cleaner.clean("hello", dictionary: TermDictionary(), style: .plain)
            }

            let engine = CloudTranscriptionEngine(baseURL: bad, sessionToken: "psk_test", session: session)
            await #expect(throws: TranscriptionError.self) {
                try await engine.prepare()
            }
        }

        // Loopback HTTP (including bracketed IPv6 [::1]) remains permitted for local development/testing.
        let localHost = "localhost"
        HardeningURLProtocol.register(host: localHost) { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"text":"Polished."}"#.utf8)
            )
        }
        defer { HardeningURLProtocol.clear(host: localHost) }

        let localCleaner = CloudCleanupService(
            baseURL: "http://localhost:8787",
            sessionToken: "psk_test",
            session: session
        )
        #expect(try await localCleaner.clean("hello", dictionary: TermDictionary(), style: .plain) == "Polished.")
        #expect(HTTPTransport.validatedBaseURL("http://[::1]:8787", appending: "/v1/clean", security: .httpsOrLoopback)?.absoluteString == "http://[::1]:8787/v1/clean")
        #expect(HTTPTransport.validatedBaseURL("http://127.0.0.1:8787", appending: "/v1/clean", security: .httpsOrLoopback)?.absoluteString == "http://127.0.0.1:8787/v1/clean")
    }

    @Test("PlainsayCloudClient checkoutURL and portalURL require HTTPS and reject userinfo")
    @MainActor
    func cloudBillingURLsRequireHTTPS() async {
        let host = "billing-check-\(UUID().uuidString).plainsay.test"
        defer { HardeningURLProtocol.clear(host: host) }

        let client = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: HardeningTokenStore(token: "psk_test"),
            session: HardeningURLProtocol.session()
        )

        for unsafeURL in [
            "http://checkout.stripe.com/pay",
            "https://user:secret@checkout.stripe.com/pay",
            "ftp://checkout.stripe.com/pay",
        ] {
            HardeningURLProtocol.register(host: host) { request in
                (
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(#"{"url":"\#(unsafeURL)"}"#.utf8)
                )
            }
            await #expect(throws: CloudError.malformedResponse) {
                _ = try await client.checkoutURL(annual: false)
            }
            await #expect(throws: CloudError.malformedResponse) {
                _ = try await client.portalURL()
            }
        }
    }

    @Test("BYOK clients reject userinfo and query/fragment in baseURL")
    func byokRejectsUserinfoAndQueryInBaseURL() async {
        let session = HardeningURLProtocol.session()
        for bad in [
            "https://user:pass@example.com/v1",
            "https://example.com/v1?x=1",
            "https://example.com/v1#frag",
        ] {
            let cleaner = OpenAICompatibleCleanupService(
                baseURL: bad,
                apiKey: "sk-test",
                model: "gpt-5-mini",
                session: session
            )
            await #expect(throws: CleanupError.invalidEndpoint(bad)) {
                try await cleaner.clean("hello", dictionary: TermDictionary(), style: .plain)
            }

            let engine = RemoteWhisperEngine(
                baseURL: bad,
                apiKey: "sk-test",
                model: "whisper-1",
                session: session
            )
            await #expect(throws: TranscriptionError.self) {
                try await engine.prepare()
            }
        }
    }

    @Test("Keys and tokens containing control characters are rejected before network transmission")
    @MainActor
    func rejectsControlCharactersInCredentials() async throws {
        let host = "ctrl-char-\(UUID().uuidString).plainsay.test"
        let session = HardeningURLProtocol.session()
        HardeningURLProtocol.clear(host: host)
        defer { HardeningURLProtocol.clear(host: host) }

        let badToken = "psk_part1\r\nX-Injected: evil"
        let cloudClient = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: HardeningTokenStore(token: badToken),
            session: session
        )
        #expect(!cloudClient.isSignedIn)
        await #expect(throws: CloudError.notSignedIn) {
            try await cloudClient.refreshAccount()
        }

        let cloudCleaner = CloudCleanupService(baseURL: "https://\(host)", sessionToken: badToken, session: session)
        await #expect(throws: CleanupError.missingAPIKey) {
            try await cloudCleaner.clean("hello", dictionary: TermDictionary(), style: .plain)
        }

        let anthropic = AnthropicCleanupService(apiKey: "sk-ant\nX-Bad: 1", session: session)
        await #expect(throws: CleanupError.missingAPIKey) {
            try await anthropic.clean("hello", dictionary: TermDictionary(), style: .plain)
        }

        let openAI = OpenAICompatibleCleanupService(
            baseURL: "https://\(host)/v1",
            apiKey: "sk-oai\r\nX-Bad: 1",
            model: "gpt-5-mini",
            session: session
        )
        await #expect(throws: CleanupError.missingAPIKey) {
            try await openAI.clean("hello", dictionary: TermDictionary(), style: .plain)
        }

        let cloudEngine = CloudTranscriptionEngine(baseURL: "https://\(host)", sessionToken: badToken, session: session)
        await #expect(throws: TranscriptionError.self) {
            try await cloudEngine.prepare()
        }

        let remoteEngine = RemoteWhisperEngine(
            baseURL: "https://\(host)/v1",
            apiKey: "sk-remote\nX-Bad: 1",
            model: "whisper-1",
            session: session
        )
        await #expect(throws: TranscriptionError.self) {
            try await remoteEngine.prepare()
        }

        #expect(!HardeningURLProtocol.wasHit(host: host))
    }

    // MARK: - Auth-refresh / account-switch & clamping

    @Test("Switching accounts clears cached account state so a 402 does not display the previous user's email")
    @MainActor
    func accountSwitchClearsStaleAccount() async throws {
        let host = "acct-switch-\(UUID().uuidString).plainsay.test"
        let store = HardeningTokenStore(token: "psk_user_a")
        let client = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: store,
            session: HardeningURLProtocol.session()
        )
        defer { HardeningURLProtocol.clear(host: host) }

        HardeningURLProtocol.register(host: host) { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"email":"userA@example.com","status":"active","usage":{"usedSeconds":-5,"limitSeconds":-10}}"#.utf8)
            )
        }
        let accountA = try await client.refreshAccount()
        #expect(accountA.email == "userA@example.com")
        #expect(accountA.usedSeconds == 0)
        #expect(accountA.limitSeconds == 0)

        HardeningURLProtocol.register(host: host) { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"token":"psk_user_b"}"#.utf8)
            )
        }
        try await client.verifyEmailCode("userB@example.com", code: "123456")
        #expect(client.account == nil)

        HardeningURLProtocol.register(host: host) { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 402, httpVersion: nil, headerFields: nil)!,
                Data(#"{"error":"No subscription","status":"canceled"}"#.utf8)
            )
        }
        await #expect(throws: CloudError.noSubscription(status: "canceled")) {
            try await client.refreshAccount()
        }
        #expect(client.account?.email == nil)
        #expect(client.account?.status == "canceled")
    }

    // MARK: - Response Size Bounds

    @Test("Oversized 2xx responses are rejected while oversized error responses still surface HTTP status")
    @MainActor
    func enforcesResponseSizeBounds() async {
        let host = "oversize-\(UUID().uuidString).plainsay.test"
        let session = HardeningURLProtocol.session()
        defer { HardeningURLProtocol.clear(host: host) }

        // 1. Content-Length header exceeding limit triggers early rejection.
        HardeningURLProtocol.register(host: host) { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(HTTPTransport.defaultMaxResponseBytes + 1)"]
            )!
            return (response, Data(#"{"status":"active"}"#.utf8))
        }
        let client = PlainsayCloudClient(
            baseURL: "https://\(host)",
            tokenStore: HardeningTokenStore(token: "psk_test"),
            session: session
        )
        await #expect(throws: CloudError.malformedResponse) {
            try await client.refreshAccount()
        }

        // 2. Chunked / unannounced oversized 2xx payload exceeding limit is rejected.
        let oversizedJSON = "{\"choices\":[{\"message\":{\"content\":\""
            + String(repeating: "a", count: HTTPTransport.defaultMaxResponseBytes + 128)
            + "\"}}]}"
        HardeningURLProtocol.register(host: host) { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(oversizedJSON.utf8)
            )
        }
        let openAI = OpenAICompatibleCleanupService(
            baseURL: "https://\(host)/v1",
            apiKey: "sk-test",
            model: "gpt-5-mini",
            session: session
        )
        await #expect(throws: CleanupError.emptyResponse) {
            try await openAI.clean("hello", dictionary: TermDictionary(), style: .plain)
        }

        // 3. Oversized 502 error page still preserves HTTP 502 status with capped body.
        let hugeErrorBody = String(repeating: "E", count: HTTPTransport.maxErrorResponseBytes + 10_000)
        HardeningURLProtocol.register(host: host) { request in
            (
                HTTPURLResponse(url: request.url!, statusCode: 502, httpVersion: nil, headerFields: nil)!,
                Data(hugeErrorBody.utf8)
            )
        }
        do {
            _ = try await openAI.clean("hello", dictionary: TermDictionary(), style: .plain)
            Issue.record("expected HTTP 502 error")
        } catch let CleanupError.http(status, body) {
            #expect(status == 502)
            #expect(body.count == HTTPTransport.maxErrorResponseBytes)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    // MARK: - Cleanup Token Ceiling & Block Filtering

    @Test("Anthropic and OpenAI-compatible cleanup clamp max_tokens for very long transcripts")
    func clampsMaxTokensCeiling() async throws {
        let oaiHost = "oai-cap-\(UUID().uuidString).plainsay.test"
        let antHost = "api.anthropic.com"
        let session = HardeningURLProtocol.session()
        defer {
            HardeningURLProtocol.clear(host: oaiHost)
            HardeningURLProtocol.clear(host: antHost)
        }

        final class CapturedBody: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Data?
            var data: Data? {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }

        let readBody: @Sendable (URLRequest) -> Data? = { request in
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return nil }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            return data
        }

        let longText = String(repeating: "word ", count: 10_000)

        let oaiBody = CapturedBody()
        HardeningURLProtocol.register(host: oaiHost) { request in
            oaiBody.data = readBody(request)
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"choices":[{"message":{"content":"ok"}}]}"#.utf8)
            )
        }
        let openAI = OpenAICompatibleCleanupService(
            baseURL: "https://\(oaiHost)/v1",
            apiKey: "sk-test",
            model: "gpt-5-mini",
            session: session
        )
        #expect(try await openAI.clean(longText, dictionary: TermDictionary(), style: .plain) == "ok")
        let rawOaiData = try #require(oaiBody.data)
        let oaiRoot = try #require(try JSONSerialization.jsonObject(with: rawOaiData) as? [String: Any])
        #expect(oaiRoot["max_tokens"] as? Int == OpenAICompatibleCleanupService.maxOutputTokensCeiling)

        let antBody = CapturedBody()
        HardeningURLProtocol.register(host: antHost) { request in
            antBody.data = readBody(request)
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"content":[{"type":"text","text":"ok"}]}"#.utf8)
            )
        }
        let anthropic = AnthropicCleanupService(apiKey: "sk-ant-test", session: session)
        #expect(try await anthropic.clean(longText, dictionary: TermDictionary(), style: .plain) == "ok")
        let rawAntData = try #require(antBody.data)
        let antRoot = try #require(try JSONSerialization.jsonObject(with: rawAntData) as? [String: Any])
        #expect(antRoot["max_tokens"] as? Int == AnthropicCleanupService.maxOutputTokensCeiling)
    }

    @Test("Anthropic and OpenAI-compatible extractText skip thinking/reasoning blocks")
    func extractTextSkipsNonTextBlocks() {
        let anthropicPayload = Data("""
        {"content":[{"type":"thinking","text":"internal"},{"type":"text","text":"Clean result."}]}
        """.utf8)
        #expect(AnthropicCleanupService.extractText(from: anthropicPayload) == "Clean result.")

        let openAIPayload = Data("""
        {"choices":[{"message":{"content":[{"type":"reasoning","text":"chain"},{"type":"text","text":"Final text."}]}}]}
        """.utf8)
        #expect(OpenAICompatibleCleanupService.extractText(from: openAIPayload) == "Final text.")
    }

    // MARK: - Multipart & WAVEncoder Edge Cases

    @Test("Multipart header parameter escaping escapes backslashes before quotes")
    func multipartEscapesBackslashesInParams() {
        let body = RemoteWhisperEngine.multipartBody(
            boundary: "B",
            fields: [],
            audio: Data([1]),
            filename: #"clip\".wav"#
        )
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains(#"filename="clip\\\".wav""#))
    }

    @Test("WAVEncoder handles non-positive and overflowing sample rates without trapping")
    func wavEncoderHandlesInvalidSampleRates() {
        for badRate in [0, -16_000, Int.max] {
            let wav = WAVEncoder.encode(samples: [0.25, -0.25], sampleRate: badRate)
            #expect(wav.count == 44 + 4)
            #expect(String(decoding: wav[0..<4], as: UTF8.self) == "RIFF")
            let headerRate = wav[24..<28].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            #expect(UInt32(littleEndian: headerRate) == UInt32(whisperSampleRate))
        }
    }

    // MARK: - PendingAudioStore Symlink, FIFO & Prune Hardening

    @Test("PendingAudioStore refuses symlinks, directories, and FIFOs on load/save/recoverable")
    func pendingAudioStoreSymlinkAndFIFOGuards() throws {
        try withTempDirectory { root in
            let pendingDir = root.appendingPathComponent("pending")
            let store = PendingAudioStore(directory: pendingDir)

            // Valid regular recording is saved with 0600 and no leftover temp files.
            let saved = try #require(store.save([0.25, -0.25]))
            let entries = try FileManager.default.contentsOfDirectory(atPath: pendingDir.path)
            #expect(entries == [saved.lastPathComponent])
            let attrs = try FileManager.default.attributesOfItem(atPath: saved.path)
            #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

            // Symlink .f32 is ignored by recoverable() and refused by load().
            let outside = root.appendingPathComponent("outside.f32")
            let outsideSamples: [Float] = [0.5, -0.5]
            try outsideSamples.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: outside)

            let symlink = pendingDir.appendingPathComponent("linked.f32")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outside)

            let dirEntry = pendingDir.appendingPathComponent("dir.f32")
            try FileManager.default.createDirectory(at: dirEntry, withIntermediateDirectories: true)

            let fifo = pendingDir.appendingPathComponent("pipe.f32")
            #expect(mkfifo(fifo.path, 0o600) == 0)

            #expect(store.recoverable().map(\.lastPathComponent) == [saved.lastPathComponent])
            #expect(store.load(symlink) == nil)
            #expect(store.load(dirEntry) == nil)
            #expect(store.load(fifo) == nil)

            // Symlinked pending directory refuses save without writing into target.
            let targetDir = root.appendingPathComponent("target-dir")
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            let linkDir = root.appendingPathComponent("link-dir")
            try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: targetDir)
            let linkStore = PendingAudioStore(directory: linkDir)
            #expect(linkStore.save([0.1, 0.2]) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: targetDir.path).isEmpty)
        }
    }

    @Test("PendingAudioStore.prune sweeps only stale staging files, preserves unrelated entries, and handles invalid bounds safely")
    func pendingAudioStorePruneTempAndBounds() throws {
        try withTempDirectory { root in
            let store = PendingAudioStore(directory: root)
            let valid = try #require(store.save([0.1, 0.2]))
            let oldDate = Date().addingTimeInterval(-120)

            let staleTemp = root.appendingPathComponent(".\(UUID().uuidString).tmp")
            try Data("partial".utf8).write(to: staleTemp)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleTemp.path)

            // Unrelated files and directories must never be deleted by prune.
            let unrelatedFile = root.appendingPathComponent("notes.txt")
            try Data("keep".utf8).write(to: unrelatedFile)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: unrelatedFile.path)

            let unrelatedDir = root.appendingPathComponent(".\(UUID().uuidString).tmp")
            try FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: unrelatedDir.path)

            // NaN maxAge does not disable pruning or crash; only the regular staging file is swept.
            store.prune(maxAge: .nan, maxCount: 20)
            #expect(!FileManager.default.fileExists(atPath: staleTemp.path))
            #expect(FileManager.default.fileExists(atPath: unrelatedFile.path))
            #expect(FileManager.default.fileExists(atPath: unrelatedDir.path))
            #expect(store.recoverable().map(\.lastPathComponent) == [valid.lastPathComponent])

            // Negative / Int.min maxCount does not overflow and discards survivors.
            store.prune(maxAge: PendingAudioStore.maxAge, maxCount: Int.min)
            #expect(store.recoverable().isEmpty)
        }
    }

    // MARK: - ModelIntegrity Path & Non-Regular-File Hardening

    @Test("ModelIntegrity rejects dot paths and null bytes and handles directory/FIFO entries without hanging")
    func modelIntegrityPathAndSpecialFileGuards() throws {
        try withTempDirectory { dir in
            let dummyPin = ModelIntegrity.Pin(algorithm: .sha256, digest: "0000", size: 1)
            for badPath in [".", "./weights.bin", "sub/.", "bad\0path"] {
                let result = ModelIntegrity.verify(model: "bad-paths", pins: [badPath: dummyPin], in: dir)
                #expect(result == .failed(model: "bad-paths", problems: ["invalid-path: \(badPath)"]))
            }

            let dirAsFile = dir.appending(path: "config.json")
            try FileManager.default.createDirectory(at: dirAsFile, withIntermediateDirectories: true)
            let fifo = dir.appending(path: "pipe.bin")
            #expect(mkfifo(fifo.path, 0o600) == 0)

            let result = ModelIntegrity.verify(
                model: "special-files",
                pins: [
                    "config.json": ModelIntegrity.Pin(algorithm: .sha256, digest: "abcd", size: nil),
                    "pipe.bin": ModelIntegrity.Pin(algorithm: .gitBlobSHA1, digest: "abcd", size: nil),
                ],
                in: dir
            )
            #expect(result == .failed(
                model: "special-files",
                problems: ["unreadable: config.json", "unreadable: pipe.bin"]
            ))
        }
    }
}
