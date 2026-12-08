import AVFoundation
import Foundation
import PlainsayCore
import Testing
@testable import BenchmarkCLI
@testable import MiniTranscribeServer

@Suite("Tools hardening (MiniTranscribeServer & BenchmarkCLI)")
struct ToolsHardeningTests {
    // MARK: - MiniTranscribeServer HTTP & JSON

    @Test("JSON encoding escapes control characters, quotes, and backslashes")
    func serverJSONEscapingHandlesControlCharacters() throws {
        let errorJSON = MiniTranscribeServer.encodeJSON(
            ErrorPayload(error: "line1\nline2\r\t\"quoted\"\\path\\\u{0007}")
        )
        let errorDecoded = try JSONDecoder().decode(ErrorPayload.self, from: Data(errorJSON.utf8))
        #expect(errorDecoded.error == "line1\nline2\r\t\"quoted\"\\path\\\u{0007}")

        let transcriptJSON = MiniTranscribeServer.encodeJSON(
            TranscribePayload(text: "Hello\n\"world\"\\!\t", model: "parakeet-tdt-0.6b-v3", duration: 1.5)
        )
        let transcriptDecoded = try JSONDecoder().decode(TranscribePayload.self, from: Data(transcriptJSON.utf8))
        #expect(transcriptDecoded.text == "Hello\n\"world\"\\!\t")
        #expect(transcriptDecoded.duration == 1.5)
    }

    @Test("HTTP request parser enforces header cap, Content-Length validity, and Transfer-Encoding rejection")
    func httpRequestHeadValidation() {
        let oversizedHeaders = Data(("GET /health HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: 9000)).utf8)
        #expect(MiniTranscribeServer.parseRequestHead(oversizedHeaders) == nil)

        let badLength = Data("POST /transcribe HTTP/1.1\r\nContent-Length: abc\r\n\r\n".utf8)
        #expect(MiniTranscribeServer.parseRequestHead(badLength) == nil)

        let negativeLength = Data("POST /transcribe HTTP/1.1\r\nContent-Length: -5\r\n\r\n".utf8)
        #expect(MiniTranscribeServer.parseRequestHead(negativeLength) == nil)

        let smuggledLength = Data("POST /transcribe HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 10\r\n\r\n".utf8)
        #expect(MiniTranscribeServer.parseRequestHead(smuggledLength) == nil)

        let chunked = Data("POST /transcribe HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        #expect(MiniTranscribeServer.parseRequestHead(chunked) == nil)
    }

    @Test("readRequest rejects oversized single-chunk headers and truncated bodies, and trims trailing bytes")
    func httpReadRequestFraming() async {
        // Oversized headers arriving in a single chunk with delimiter must still be rejected.
        let hugeHeaderChunk = Data(("GET /health HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: 9000) + "\r\n\r\n").utf8)
        var sentHuge = false
        let rejectedHuge = await MiniTranscribeServer.readRequest { _ in
            if sentHuge { return nil }
            sentHuge = true
            return hugeHeaderChunk
        }
        #expect(rejectedHuge == nil)

        // Truncated body (EOF before Content-Length bytes) must return nil rather than partial body.
        let truncatedChunks = [Data("POST /transcribe HTTP/1.1\r\nContent-Length: 10\r\n\r\nhello".utf8)]
        var idx = 0
        let rejectedTruncated = await MiniTranscribeServer.readRequest { _ in
            defer { idx += 1 }
            return idx < truncatedChunks.count ? truncatedChunks[idx] : nil
        }
        #expect(rejectedTruncated == nil)

        // Multi-chunk body with extra trailing bytes is trimmed cleanly to Content-Length.
        let completeChunks = [
            Data("POST /transcribe HTTP/1.1\r\nContent-Length: 5\r\n\r\nhe".utf8),
            Data("lloTRAILING".utf8),
        ]
        var idx2 = 0
        let valid = await MiniTranscribeServer.readRequest { _ in
            defer { idx2 += 1 }
            return idx2 < completeChunks.count ? completeChunks[idx2] : nil
        }
        #expect(valid?.body == Data("hello".utf8))
    }

    @Test("Multipart parser handles case-insensitive headers, trailing parameters, and rejects empty boundaries")
    func multipartBoundaryAndExtraction() throws {
        #expect(MiniTranscribeServer.multipartBoundary(from: "multipart/form-data; boundary=") == nil)
        #expect(MiniTranscribeServer.multipartBoundary(from: #"multipart/form-data; boundary="""#) == nil)
        #expect(
            MiniTranscribeServer.multipartBoundary(from: #"Multipart/Form-Data; Boundary="abc123"; charset=utf-8"#)
                == "abc123"
        )
        #expect(
            MiniTranscribeServer.multipartBoundary(from: "multipart/form-data; boundary=xyz789; charset=utf-8")
                == "xyz789"
        )

        let body = Data(
            "--xyz789\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"../../clip.m4a\"\r\n\r\nAUDIO\r\n--xyz789--\r\n"
                .utf8
        )
        let request = ParsedRequest(
            method: "POST",
            path: "/transcribe",
            headers: ["content-type": "Multipart/Form-Data; Boundary=xyz789; charset=utf-8"],
            body: body
        )
        let field = try MiniTranscribeServer.extractAudioField(request: request)
        #expect(field.data == Data("AUDIO".utf8))
        #expect(MiniTranscribeServer.sanitizedExtension(from: field.filename) == ".m4a")
        #expect(MiniTranscribeServer.sanitizedExtension(from: "../../etc/passwd") == ".wav")
    }

    @Test("Bearer token authorization rejects empty expected token and mismatched tokens")
    func bearerAuthorizationChecks() {
        let req = ParsedRequest(method: "POST", path: "/transcribe", headers: ["authorization": "bearer secret"], body: Data())
        #expect(MiniTranscribeServer.isAuthorized(req, expectedToken: "secret"))
        #expect(!MiniTranscribeServer.isAuthorized(req, expectedToken: "secret2"))
        #expect(!MiniTranscribeServer.isAuthorized(req, expectedToken: ""))
    }

    // MARK: - Audio decoding & BenchmarkCLI

    @Test("Server and BenchmarkCLI stream-decode multi-chunk audio and handle empty or crafted headers safely")
    func audioDecodingMultiChunkAndCraftedHeaders() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsay-tools-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Multi-chunk (> 65,536 frames) stereo 48kHz PCM16 WAV resampled to 16kHz mono.
        let longWav = dir.appendingPathComponent("long.wav")
        let sourceFrames = 80_000
        try writePCM16WAV(to: longWav, sampleRate: 48_000, channels: 2, frameCount: sourceFrames)

        let serverSamples = try MiniTranscribeServer.loadSamples(fileURL: longWav)
        let cliSamples = try loadSamples(path: longWav.path)
        let expected16kCount = Int((Double(sourceFrames) * whisperSampleRate / 48_000.0).rounded())
        #expect(abs(serverSamples.count - expected16kCount) <= 64)
        #expect(serverSamples.count == cliSamples.count)

        // 2. Empty (0-frame) WAV returns empty sample array instead of trapping.
        let emptyWav = dir.appendingPathComponent("empty.wav")
        try writePCM16WAV(to: emptyWav, sampleRate: 16_000, channels: 1, frameCount: 0)
        #expect(try MiniTranscribeServer.loadSamples(fileURL: emptyWav).isEmpty)
        #expect(try loadSamples(path: emptyWav.path).isEmpty)

        // 3. Crafted tiny WAV header claiming Int32.max data size (~250M frames) fails or yields 0 without OOM/trap.
        let craftedWav = dir.appendingPathComponent("crafted.wav")
        try writeCraftedHugeHeaderWAV(to: craftedWav, declaredDataBytes: UInt32.max - 64)
        let craftedServer = (try? MiniTranscribeServer.loadSamples(fileURL: craftedWav)) ?? []
        let craftedCLI = (try? loadSamples(path: craftedWav.path)) ?? []
        #expect(craftedServer.isEmpty)
        #expect(craftedCLI.isEmpty)

        // 4. writeReport throws when writing to a missing directory instead of dropping the error.
        let badReportURL = dir.appendingPathComponent("nonexistent/results.json")
        #expect(throws: Error.self) {
            try writeReport([["engine": "test"]], to: badReportURL)
        }
    }

    @Test("Low-sample-rate WAV upsamples cleanly across multiple bounded output chunks and enforces maxOutputSamples")
    func lowSampleRateUpsamplingAndMaxOutputSamples() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsay-lowrate-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. 6 seconds at 2,000 Hz -> ~96,000 samples at 16,000 Hz, spanning multiple 65,536-frame output chunks.
        let lowRateWav = dir.appendingPathComponent("lowrate_6s.wav")
        let sourceRate: UInt32 = 2_000
        let sourceFrames = 12_000
        try writePCM16WAV(to: lowRateWav, sampleRate: sourceRate, channels: 1, frameCount: sourceFrames)

        let serverSamples = try MiniTranscribeServer.loadSamples(fileURL: lowRateWav)
        let cliSamples = try loadSamples(path: lowRateWav.path)
        let expected16kCount = Int((Double(sourceFrames) * whisperSampleRate / Double(sourceRate)).rounded())
        #expect(expected16kCount == 96_000)
        #expect(abs(serverSamples.count - expected16kCount) <= 64)
        #expect(serverSamples.count == cliSamples.count)

        // 2. Low-sample-rate WAV exceeding maxOutputSamples (35 min @ 16 kHz) is rejected.
        let oversizedWav = dir.appendingPathComponent("lowrate_oversized.wav")
        let ratio = Int(whisperSampleRate / Double(sourceRate))
        let oversizedSourceFrames = (MiniTranscribeServer.maxOutputSamples / ratio) + Int(sourceRate) * 2
        try writePCM16WAV(
            to: oversizedWav, sampleRate: sourceRate, channels: 1, frameCount: oversizedSourceFrames, silent: true
        )
        #expect(throws: HTTPError.self) {
            _ = try MiniTranscribeServer.loadSamples(fileURL: oversizedWav)
        }
    }
}

private func writePCM16WAV(
    to url: URL, sampleRate: UInt32, channels: UInt16, frameCount: Int, silent: Bool = false
) throws {
    let dataSize = UInt32(frameCount * Int(channels) * 2)
    var data = Data()
    data.reserveCapacity(44 + Int(dataSize))
    data.append(contentsOf: "RIFF".utf8)
    var riffSize = 36 + dataSize
    data.append(Data(bytes: &riffSize, count: 4))
    data.append(contentsOf: "WAVEfmt ".utf8)
    var fmtSize = UInt32(16)
    var audioFormat = UInt16(1)
    var numChannels = channels
    var sr = sampleRate
    var byteRate = sampleRate * UInt32(channels) * 2
    var blockAlign = channels * 2
    var bitsPerSample = UInt16(16)
    data.append(Data(bytes: &fmtSize, count: 4))
    data.append(Data(bytes: &audioFormat, count: 2))
    data.append(Data(bytes: &numChannels, count: 2))
    data.append(Data(bytes: &sr, count: 4))
    data.append(Data(bytes: &byteRate, count: 4))
    data.append(Data(bytes: &blockAlign, count: 2))
    data.append(Data(bytes: &bitsPerSample, count: 2))
    data.append(contentsOf: "data".utf8)
    var ds = dataSize
    data.append(Data(bytes: &ds, count: 4))
    if silent {
        data.append(Data(count: Int(dataSize)))
    } else {
        for i in 0..<frameCount {
            let sample = Int16(sin(Double(i) * 0.02) * 8000)
            for _ in 0..<channels {
                var le = sample.littleEndian
                data.append(Data(bytes: &le, count: 2))
            }
        }
    }
    try data.write(to: url)
}

private func writeCraftedHugeHeaderWAV(to url: URL, declaredDataBytes: UInt32) throws {
    // Minimal 44-byte RIFF/WAVE PCM header with huge data chunk size and 0 actual sample bytes.
    var header = Data()
    header.append(contentsOf: "RIFF".utf8)
    var riffSize = UInt32(36)
    header.append(Data(bytes: &riffSize, count: 4))
    header.append(contentsOf: "WAVEfmt ".utf8)
    var fmtSize = UInt32(16)
    var audioFormat = UInt16(1)
    var numChannels = UInt16(8)
    var sampleRate = UInt32(16_000)
    var byteRate = UInt32(16_000 * 8 * 2)
    var blockAlign = UInt16(16)
    var bitsPerSample = UInt16(16)
    header.append(Data(bytes: &fmtSize, count: 4))
    header.append(Data(bytes: &audioFormat, count: 2))
    header.append(Data(bytes: &numChannels, count: 2))
    header.append(Data(bytes: &sampleRate, count: 4))
    header.append(Data(bytes: &byteRate, count: 4))
    header.append(Data(bytes: &blockAlign, count: 2))
    header.append(Data(bytes: &bitsPerSample, count: 2))
    header.append(contentsOf: "data".utf8)
    var dataSize = declaredDataBytes
    header.append(Data(bytes: &dataSize, count: 4))
    try header.write(to: url)
}
