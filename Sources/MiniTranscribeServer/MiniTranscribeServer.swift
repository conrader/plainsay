import AVFoundation
import Foundation
import Network
import PlainsayCore

/// A small always-warm transcription server for the Mac Mini pilot: Parakeet
/// (via FluidAudio/CoreML, ANE-accelerated — same engine and code the Mac
/// client runs on-device) loaded once at startup, reused across requests.
///
/// No framework dependency deliberately: this needs to build on whatever
/// Swift toolchain happens to already be on the Mini, and pulling in Vapor's
/// dependency tree required a newer tools-version than was available there.
/// `Network.framework` + a hand-rolled HTTP/1.1 parser is a bounded amount of
/// code for the two routes this actually needs.
///
/// Wire shape deliberately mirrors the CT2 pilot server (`POST /transcribe`,
/// multipart field named `audio`, `GET /health`) so the two are directly
/// comparable and swappable in a benchmark or in api.plainsay.app's upstream
/// config later.

struct HTTPError: Error, Equatable {
    let status: Int
    let message: String
}

struct ParsedRequest: Equatable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

struct ParsedRequestHead: Equatable {
    let method: String
    let path: String
    let headers: [String: String]
    let contentLength: Int
}

struct AudioField: Equatable {
    let data: Data
    /// The part's own declared filename, if any — used only to pick a
    /// matching temp-file extension so `AVAudioFile` gets a real container
    /// hint. Callers may upload WAV or AAC/m4a; without this, a bare
    /// extensionless temp file made `AVAudioFile` guess wrong for anything
    /// that wasn't WAV.
    let filename: String?
}

struct HealthPayload: Codable, Equatable {
    let ok: Bool
}

struct ErrorPayload: Codable, Equatable {
    let error: String
}

struct TranscribePayload: Codable, Equatable {
    let text: String
    let model: String
    let duration: Double
}

@main
struct MiniTranscribeServer {
    static let maxHeaderBytes = 8192
    /// Matches plainsay-server's own bodyLimit for the same kind of upload —
    /// no cap here meant an attacker-declared Content-Length could make this
    /// loop allocate without bound.
    static let maxBodyBytes = 32 * 1024 * 1024
    static let defaultReadTimeoutSeconds: TimeInterval = 30
    static let maxInputChannels: AVAudioChannelCount = 64
    static let maxOutputSamples = Int(whisperSampleRate) * 60 * 35  // 35 minutes at 16 kHz

    private static let jsonEncoder = JSONEncoder()

    static func main() async throws {
        let port: NWEndpoint.Port = {
            let args = CommandLine.arguments
            if let idx = args.firstIndex(of: "--port"), idx + 1 < args.count, let p = UInt16(args[idx + 1]) {
                return NWEndpoint.Port(rawValue: p) ?? 8098
            }
            return 8098
        }()

        // A process crash can bypass the per-request `defer` below. Keep uploads in a
        // dedicated owner-only directory, remove any orphaned files before loading the
        // model, and then recreate the directory before accepting traffic.
        let audioTempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsay-mini-transcribe", isDirectory: true)
        try? FileManager.default.removeItem(at: audioTempDirectory)
        try FileManager.default.createDirectory(
            at: audioTempDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: audioTempDirectory.path
        )

        let explicitBind: String? = {
            let args = CommandLine.arguments
            if let idx = args.firstIndex(of: "--bind"), idx + 1 < args.count { return args[idx + 1] }
            return ProcessInfo.processInfo.environment["MINI_TRANSCRIBE_BIND"]
        }()
        let host = bindAddress(explicit: explicitBind)

        // Shared secret proving the caller is api.plainsay.app rather than anything
        // else that can route to this address.
        //
        // Checked before the model loads, not at the first request: a Core ML load
        // takes long enough that a misconfigured start would otherwise look healthy
        // for a minute before refusing every request.
        let requiredToken: String = {
            let token = ProcessInfo.processInfo.environment["MINI_TRANSCRIBE_TOKEN"] ?? ""
            guard !token.isEmpty else {
                FileHandle.standardError.write(Data("""
                    MINI_TRANSCRIBE_TOKEN is not set — refusing to start.

                    This process transcribes subscriber audio for api.plainsay.app. Running it
                    without a shared secret means anything that can reach this address can submit
                    audio to it. Set the same value here and in the proxy's MINI_TRANSCRIBE_TOKEN.

                    """.utf8))
                exit(78)  // EX_CONFIG
            }
            return token
        }()

        print("Loading Parakeet TDT 0.6B v3 (this compiles the CoreML model on first run)...")
        let parakeet = ParakeetEngine(language: nil)
        try await parakeet.prepare()
        if host == "127.0.0.1", explicitBind == nil {
            print("No tailnet address found — listening on loopback only. The proxy will not reach this.")
        }
        print("Parakeet ready. Listening on \(host):\(port).")

        // requiredLocalEndpoint rather than a bare port: a bare port binds every
        // interface on the machine.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: port)
        let listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                FileHandle.standardError.write(Data("Listener failed: \(error)\n".utf8))
                exit(1)
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Task {
                await handle(
                    connection,
                    requiredToken: requiredToken,
                    audioTempDirectory: audioTempDirectory,
                    parakeet: parakeet
                )
            }
        }
        listener.start(queue: .global())

        // Keep the process alive. `Duration.seconds(.infinity)` overflows converting
        // to its internal representation, so loop a large finite sleep instead.
        while true {
            try await Task.sleep(for: .seconds(3600))
        }
    }

    // MARK: - Networking & Addressing

    /// Every local IPv4 address on an interface that is up.
    static func localIPv4Addresses() -> [String] {
        var addresses: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(pointer.pointee.ifa_flags)
            guard flags & IFF_UP != 0,
                  let address = pointer.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET)
            else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(
                address, socklen_t(address.pointee.sa_len),
                &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
            )
            if ok == 0 {
                let bytes = host.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
                addresses.append(String(decoding: bytes, as: UTF8.self))
            }
        }
        return addresses
    }

    /// Tailscale hands out addresses from the CGNAT range 100.64.0.0/10.
    static func isTailnetAddress(_ ip: String) -> Bool {
        let octets = ip.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else { return false }
        return octets[0] == 100 && (64...127).contains(octets[1])
    }

    /// Where to accept connections.
    ///
    /// Previously the listener took a bare port, which binds every interface —
    /// including whatever network the machine happens to be on. The only caller
    /// is api.plainsay.app reaching this box across the tailnet, so that is the
    /// one address worth exposing. Falls back to loopback rather than to
    /// everything: if the tailnet is down, the safe failure is unreachable, not
    /// reachable from the coffee shop.
    static func bindAddress(explicit: String?) -> String {
        if let explicit { return explicit }
        if let tailnet = localIPv4Addresses().first(where: isTailnetAddress) { return tailnet }
        return "127.0.0.1"
    }

    // MARK: - Connection handling

    static func handle(
        _ connection: NWConnection,
        requiredToken: String,
        audioTempDirectory: URL,
        parakeet: ParakeetEngine
    ) async {
        defer { connection.cancel() }
        guard let request = await readRequest(connection) else { return }

        switch (request.method, request.path) {
        case ("GET", "/health"):
            await respond(connection, status: 200, json: encodeJSON(HealthPayload(ok: true)))

        case ("POST", "/transcribe"):
            guard isAuthorized(request, expectedToken: requiredToken) else {
                await respond(connection, status: 401, json: encodeJSON(ErrorPayload(error: "unauthorized")))
                return
            }
            do {
                let response = try await transcribe(
                    request: request,
                    audioTempDirectory: audioTempDirectory,
                    parakeet: parakeet
                )
                await respond(connection, status: 200, json: response)
            } catch let error as HTTPError {
                await respond(connection, status: error.status, json: encodeJSON(ErrorPayload(error: error.message)))
            } catch {
                await respond(
                    connection,
                    status: 500,
                    json: encodeJSON(ErrorPayload(error: error.localizedDescription))
                )
            }

        default:
            await respond(connection, status: 404, json: encodeJSON(ErrorPayload(error: "not found")))
        }
    }

    /// Constant-time comparison of the bearer token.
    ///
    /// A plain `==` on strings returns as soon as two bytes differ, which leaks
    /// how much of a guess was right to anyone who can time the response.
    static func isAuthorized(_ request: ParsedRequest, expectedToken: String) -> Bool {
        let header = request.headers["authorization"] ?? ""
        let prefix = "bearer "
        guard header.lowercased().hasPrefix(prefix), !expectedToken.isEmpty else { return false }
        let presented = Array(header.dropFirst(prefix.count).utf8)
        let expected = Array(expectedToken.utf8)
        guard presented.count == expected.count else { return false }

        var difference: UInt8 = 0
        for (a, b) in zip(presented, expected) { difference |= a ^ b }
        return difference == 0
    }

    static func encodeJSON<T: Encodable>(_ value: T) -> String {
        guard let data = try? jsonEncoder.encode(value) else {
            return #"{"error":"encoding failure"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func statusText(for status: Int) -> String {
        switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        case 500: "Internal Server Error"
        default: "Error"
        }
    }

    /// Parses HTTP/1.1 request line and headers, validating `Content-Length`
    /// and rejecting unsupported `Transfer-Encoding` or oversized headers.
    static func parseRequestHead(_ headerData: Data) -> ParsedRequestHead? {
        guard headerData.count <= maxHeaderBytes,
              let headerText = String(data: headerData, encoding: .utf8)
        else { return nil }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "content-length", let existing = headers[key], existing != value {
                return nil
            }
            headers[key] = value
        }

        if headers["transfer-encoding"] != nil {
            return nil
        }

        let contentLength: Int
        if let rawLength = headers["content-length"] {
            guard let parsed = Int(rawLength), parsed >= 0, parsed <= maxBodyBytes else { return nil }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        return ParsedRequestHead(method: method, path: path, headers: headers, contentLength: contentLength)
    }

    /// Reads an HTTP/1.1 request from a stream of chunks, returning `nil` if
    /// headers exceed `maxHeaderBytes`, framing is invalid, or the stream
    /// ends before `Content-Length` bytes arrive.
    static func readRequest(receiveChunk: (Int) async -> Data?) async -> ParsedRequest? {
        var buffer = Data()
        var headerEnd: Range<Data.Index>?
        let delimiter = Data("\r\n\r\n".utf8)

        while headerEnd == nil {
            guard let chunk = await receiveChunk(65536), !chunk.isEmpty else { return nil }
            buffer.append(chunk)
            headerEnd = buffer.range(of: delimiter)
            if let found = headerEnd {
                if found.lowerBound > maxHeaderBytes { return nil }
            } else if buffer.count > maxHeaderBytes {
                return nil
            }
        }

        guard let headerEnd else { return nil }
        guard let head = parseRequestHead(Data(buffer[..<headerEnd.lowerBound])) else { return nil }

        var bodyData = Data(buffer[headerEnd.upperBound...])
        while bodyData.count < head.contentLength {
            guard let chunk = await receiveChunk(head.contentLength - bodyData.count), !chunk.isEmpty else {
                return nil
            }
            bodyData.append(chunk)
        }
        if bodyData.count > head.contentLength {
            bodyData = Data(bodyData.prefix(head.contentLength))
        }

        return ParsedRequest(method: head.method, path: head.path, headers: head.headers, body: bodyData)
    }

    /// Reads a full HTTP/1.1 request with a bounded read timeout so stalled
    /// clients cannot leak tasks, sockets, or continuations indefinitely.
    static func readRequest(
        _ connection: NWConnection,
        timeoutSeconds: TimeInterval = defaultReadTimeoutSeconds
    ) async -> ParsedRequest? {
        let timeoutTask = Task {
            try await Task.sleep(for: .seconds(timeoutSeconds))
            connection.cancel()
        }
        defer { timeoutTask.cancel() }

        return await readRequest { max in
            await receive(connection, max: max)
        }
    }

    static func receive(_ connection: NWConnection, max: Int) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, _, error in
                if let error {
                    _ = error
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: data)
            }
        }
    }

    static func respond(_ connection: NWConnection, status: Int, json: String) async {
        let body = Data(json.utf8)
        var head = "HTTP/1.1 \(status) \(statusText(for: status))\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(
                content: payload,
                completion: .contentProcessed { _ in continuation.resume() }
            )
        }
    }

    // MARK: - Multipart + transcription

    static func multipartBoundary(from contentType: String) -> String? {
        guard contentType.range(of: "multipart/form-data", options: .caseInsensitive) != nil,
              let boundaryRange = contentType.range(of: "boundary=", options: .caseInsensitive)
        else { return nil }

        let rawTail = contentType[boundaryRange.upperBound...].drop(while: { $0.isWhitespace })
        let rawBoundary: Substring
        if rawTail.first == "\"" {
            let afterOpen = rawTail.dropFirst()
            guard let closeQuote = afterOpen.firstIndex(of: "\"") else { return nil }
            rawBoundary = afterOpen[..<closeQuote]
        } else {
            let upToSemicolon = rawTail.prefix(while: { $0 != ";" })
            rawBoundary = upToSemicolon.trimmingSuffixWhitespaces()
        }

        guard !rawBoundary.isEmpty else { return nil }
        return String(rawBoundary)
    }

    /// Extracts the `audio` file field from a `multipart/form-data` body given
    /// the boundary from the request's Content-Type header.
    static func extractAudioField(request: ParsedRequest) throws -> AudioField {
        guard let contentType = request.headers["content-type"],
              contentType.range(of: "multipart/form-data", options: .caseInsensitive) != nil
        else {
            throw HTTPError(status: 400, message: "expected multipart/form-data")
        }
        guard let parsedBoundary = multipartBoundary(from: contentType) else {
            throw HTTPError(status: 400, message: "missing multipart boundary")
        }
        let boundaryData = Data(("--" + parsedBoundary).utf8)

        let parts = request.body.components(separatedBy: boundaryData)
        for part in parts {
            guard let headerEnd = part.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let partHeaders = String(decoding: part[..<headerEnd.lowerBound], as: UTF8.self)
            guard partHeaders.contains("name=\"audio\"") else { continue }

            var content = part[headerEnd.upperBound...]
            // Strip the trailing "\r\n" that precedes the next boundary marker.
            if content.suffix(2) == Data("\r\n".utf8) {
                content = content.dropLast(2)
            }

            var filename: String?
            if let range = partHeaders.range(of: "filename=\"") {
                let rest = partHeaders[range.upperBound...]
                if let end = rest.firstIndex(of: "\"") {
                    filename = String(rest[rest.startIndex..<end])
                }
            }

            return AudioField(data: Data(content), filename: filename)
        }
        throw HTTPError(status: 400, message: "no 'audio' field in multipart body")
    }

    /// The client-supplied filename's extension, restricted to a handful of
    /// alphanumeric characters — long enough for "wav"/"m4a"/"mp4" and nothing
    /// that could carry a "/", "..", or a null byte into a filesystem path.
    static func sanitizedExtension(from filename: String?) -> String {
        guard
            let filename, let dot = filename.lastIndex(of: "."),
            case let candidate = filename[filename.index(after: dot)...],
            !candidate.isEmpty, candidate.count <= 8,
            candidate.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return ".wav" }
        return "." + candidate.lowercased()
    }

    static func transcribe(
        request: ParsedRequest,
        audioTempDirectory: URL,
        parakeet: ParakeetEngine
    ) async throws -> String {
        let field = try extractAudioField(request: request)
        guard !field.data.isEmpty else { throw HTTPError(status: 400, message: "empty audio upload") }

        // AVAudioFile picks its decoder from the file extension, so an
        // extensionless temp file guesses wrong for anything but WAV. Default to
        // .wav only when the upload genuinely didn't name itself. The extension
        // is client-supplied, so it's allowlisted to bare alphanumerics before
        // it ever touches a path — nothing that could smuggle a "/" or ".."
        // through `appendingPathComponent`.
        let ext = sanitizedExtension(from: field.filename)
        let tempURL = audioTempDirectory
            .appendingPathComponent("mini-transcribe-\(UUID().uuidString)\(ext)")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try field.data.write(to: tempURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: tempURL.path
        )

        let samples = try loadSamples(fileURL: tempURL)
        guard !samples.isEmpty else { throw HTTPError(status: 400, message: "could not decode audio") }
        let rawDuration = Double(samples.count) / whisperSampleRate
        let duration = rawDuration.isFinite ? rawDuration : 0

        let text = try await parakeet.transcribe(samples: samples, prompt: nil)
        return encodeJSON(TranscribePayload(text: text, model: "parakeet-tdt-0.6b-v3", duration: duration))
    }

    /// Mirrors `BenchmarkCLI.loadSamples`: decode whatever audio container was
    /// uploaded, resample to 16kHz mono Float32 — the format every
    /// `TranscriptionEngine` expects.
    ///
    /// Stream-reads in fixed chunks rather than pre-allocating a buffer sized
    /// from `file.length` so a crafted tiny header declaring huge frame or
    /// sample counts cannot trigger multi-GB allocations or integer traps.
    static func loadSamples(fileURL: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: fileURL)
        let sourceFormat = file.processingFormat
        guard sourceFormat.sampleRate.isFinite, sourceFormat.sampleRate > 0,
              sourceFormat.channelCount > 0, sourceFormat.channelCount <= maxInputChannels
        else {
            throw HTTPError(status: 400, message: "audio too long or invalid")
        }
        guard file.length >= 0 else {
            throw HTTPError(status: 400, message: "audio too long or invalid")
        }
        if file.length == 0 {
            return []
        }
        guard
            let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: whisperSampleRate, channels: 1, interleaved: false
            )
        else {
            throw HTTPError(status: 500, message: "bad target format")
        }
        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw HTTPError(status: 500, message: "no converter")
        }

        let chunkFrames: AVAudioFrameCount = 65_536
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: chunkFrames) else {
            throw HTTPError(status: 500, message: "no input buffer")
        }
        let outChunkCapacityRaw = (Double(chunkFrames) * whisperSampleRate / sourceFormat.sampleRate).rounded(.up) + 1024
        guard outChunkCapacityRaw.isFinite, outChunkCapacityRaw > 0, outChunkCapacityRaw <= Double(UInt32.max) else {
            throw HTTPError(status: 400, message: "audio too long or invalid")
        }
        let outChunkCapacity = AVAudioFrameCount(outChunkCapacityRaw)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outChunkCapacity) else {
            throw HTTPError(status: 500, message: "no output buffer")
        }

        var samples: [Float] = []
        var reachedEOF = false

        while true {
            outputBuffer.frameLength = 0
            var readError: Error?
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let remaining = file.length - file.framePosition
                guard remaining > 0 else {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let toRead = AVAudioFrameCount(min(Int64(chunkFrames), remaining))
                inputBuffer.frameLength = 0
                do {
                    try file.read(into: inputBuffer, frameCount: toRead)
                } catch {
                    readError = error
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if inputBuffer.frameLength == 0 {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return inputBuffer
            }
            if let readError { throw readError }
            if let conversionError { throw conversionError }
            if status == .error {
                throw HTTPError(status: 400, message: "could not decode audio")
            }
            if outputBuffer.frameLength > 0, let channelData = outputBuffer.floatChannelData {
                let count = Int(outputBuffer.frameLength)
                guard samples.count + count <= maxOutputSamples else {
                    throw HTTPError(status: 400, message: "audio too long or invalid")
                }
                samples.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: count))
            }
            if status == .endOfStream || (reachedEOF && outputBuffer.frameLength == 0) {
                break
            }
        }
        return samples
    }
}

private extension Substring {
    func trimmingSuffixWhitespaces() -> Substring {
        var end = endIndex
        while end > startIndex {
            let before = index(before: end)
            guard self[before].isWhitespace else { break }
            end = before
        }
        return self[startIndex..<end]
    }
}

extension Data {
    /// Splits on every occurrence of `separator`, dropping the separator
    /// itself — a `Data`-native equivalent of `String.components(separatedBy:)`.
    func components(separatedBy separator: Data) -> [Data] {
        var result: [Data] = []
        var searchStart = startIndex
        while let range = self.range(of: separator, in: searchStart..<endIndex) {
            result.append(self[searchStart..<range.lowerBound])
            searchStart = range.upperBound
        }
        result.append(self[searchStart..<endIndex])
        return result
    }
}
