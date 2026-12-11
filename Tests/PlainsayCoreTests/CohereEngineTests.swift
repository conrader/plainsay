import Foundation
import os
import Testing
@testable import PlainsayCore

@Suite("Cohere model lifecycle")
struct CohereEngineTests {
    @Test("A tampered cache goes through verification before failure")
    func tamperedCacheFailsDuringPreparation() async throws {
        #if arch(arm64)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let directory = root.appending(path: "cohere-transcribe-2.0-nano/q8")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("tampered".utf8).write(to: directory.appending(path: "vocab.json"))

        let transitions = OSAllocatedUnfairLock(initialState: [SpeechModelLoadState]())
        let engine = CohereEngine(model: .transcribe2Nano, modelCache: root) { state in
            transitions.withLock { $0.append(state) }
        }

        await #expect(throws: TranscriptionError.self) { try await engine.prepare() }
        let recorded = transitions.withLock { $0 }
        #expect(Array(recorded.prefix(2)) == [.downloading(progress: 0), .loading(progress: nil)])
        guard case .failed = await engine.loadState else {
            Issue.record("Expected failure after integrity verification")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #endif
    }

    @Test("Shutdown prevents a superseded engine from loading")
    func shutdownPreventsPreparation() async {
        let engine = CohereEngine(model: .transcribe2Nano)
        await engine.shutdown()
        await #expect(throws: CancellationError.self) { try await engine.prepare() }
        await #expect(throws: TranscriptionError.self) { try await engine.transcribe(samples: [0.2], prompt: nil) }
        #expect(await engine.loadState == .idle)
    }
}
