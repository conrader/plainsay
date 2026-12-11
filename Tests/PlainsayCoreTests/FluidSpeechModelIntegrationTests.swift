import AVFoundation
import FluidAudio
import Foundation
import Testing
@testable import PlainsayCore

/// Downloads one selected model into a temporary cache and exercises real
/// Core ML inference. Run on Apple silicon with PLAINSAY_FLUID_MODEL_SMOKE
/// set to ultra, nano, or full.
@Suite(
    "Pinned FluidAudio models (integration)",
    .enabled(if: ProcessInfo.processInfo.environment["PLAINSAY_FLUID_MODEL_SMOKE"] != nil)
)
@MainActor
struct FluidSpeechModelIntegrationTests {
    @Test("Pinned download verifies and transcribes real speech", .timeLimit(.minutes(10)))
    func verifiesAndTranscribes() async throws {
        let selection = ProcessInfo.processInfo.environment["PLAINSAY_FLUID_MODEL_SMOKE"]
        let model: OnDeviceModel
        let repo: Repo
        switch selection {
        case "ultra": (model, repo) = (.parakeetUltra, .parakeetUltra)
        case "nano": (model, repo) = (.cohereTranscribe2Nano, .cohereTranscribe2NanoCoreml)
        case "full": (model, repo) = (.cohereTranscribe2, .cohereTranscribe2Coreml)
        default:
            Issue.record("Set PLAINSAY_FLUID_MODEL_SMOKE to ultra, nano, or full")
            return
        }

        let root = FileManager.default.temporaryDirectory.appending(path: "plainsay-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: repo.folderName)
        try await FluidSpeechModelCache.downloadIfNeeded(model: model, repo: repo, directory: directory) { _ in }
        #expect(
            ModelIntegrity.verify(model: model.rawValue, in: directory, requireAllPins: true)
                == .verified(fileCount: ModelIntegrity.pinnedFileCount(for: model.rawValue))
        )

        let defaults = try #require(UserDefaults(suiteName: "plainsay.model-smoke.\(UUID().uuidString)"))
        let settings = PlainsaySettings(defaults: defaults)
        settings.model = model
        settings.spokenLanguages = ["en", "pl"]
        let engine = ProviderFactory.makeOnDeviceEngine(settings, modelCache: root) { _ in }
        try await engine.prepare()
        let audioURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Benchmark/data/audio/1089-134686-0000.flac")
        let file = try AVAudioFile(forReading: audioURL)
        #expect(file.processingFormat.sampleRate == whisperSampleRate)
        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData?[0])
        let clip = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        var audio = clip
        if model != .parakeetUltra {
            let pause = [Float](repeating: 0, count: Int(whisperSampleRate))
            while audio.count <= 35 * Int(whisperSampleRate) {
                audio.append(contentsOf: pause)
                audio.append(contentsOf: clip)
            }
        }
        let transcript = try await engine.transcribe(samples: audio, prompt: nil).lowercased()
        await engine.shutdown()
        #expect(transcript.contains("stew for dinner"))
        if model != .parakeetUltra {
            #expect(transcript.components(separatedBy: "stew for dinner").count >= 3)
        }
    }
}
