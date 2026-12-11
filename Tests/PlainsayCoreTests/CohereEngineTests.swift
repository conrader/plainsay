import FluidAudio
import Foundation
import os
import Testing
@testable import PlainsayCore

@Suite("Cohere model lifecycle")
struct CohereEngineTests {
    @Test("Cohere uses a single supported primary spoken language without an explicit hint")
    func inferredLanguage() {
        let scenarios: [([String], CohereAsrConfig.Language?)] = [
            (["pl"], .polish),
            (["pl-PL", "pl"], .polish),
            (["en-US", "en-GB"], .english),
            (["en", "pl"], nil),
            (["uk"], nil),
        ]
        for (languages, expected) in scenarios {
            let engine = CohereEngine(model: .transcribe2Nano, spokenLanguages: languages)
            #expect(engine.configuredLanguage == expected)
        }
    }

    @Test("A missing cache fails before integrity verification")
    func missingCacheFailsBeforeLoading() async {
        #if arch(arm64)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let engine = CohereEngine(model: .transcribe2Nano, modelCache: directory)

        await #expect(throws: TranscriptionError.self) { try await engine.prepare() }
        guard case let .failed(message) = await engine.loadState else {
            Issue.record("Expected failure for a missing cache")
            return
        }
        #expect(message.contains("Missing cached Cohere model"))
        #expect(message.contains(directory.path))
        #endif
    }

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
        let transitions = OSAllocatedUnfairLock(initialState: [SpeechModelLoadState]())
        let engine = CohereEngine(model: .transcribe2Nano) { state in
            transitions.withLock { $0.append(state) }
        }
        await engine.shutdown()
        await #expect(throws: CancellationError.self) { try await engine.prepare() }
        await #expect(throws: TranscriptionError.self) { try await engine.transcribe(samples: [0.2], prompt: nil) }
        #expect(await engine.loadState == .idle)
        #expect(transitions.withLock { $0 } == [.idle])
    }

    @Test("Shutdown during a download ignores its late failure")
    func shutdownDuringPreparation() async {
        #if arch(arm64)
        let started = AsyncStream.makeStream(of: Void.self)
        let mayFinish = AsyncStream.makeStream(of: Void.self)
        let transitions = OSAllocatedUnfairLock(initialState: [SpeechModelLoadState]())
        let engine = CohereEngine(model: .transcribe2Nano) { state in
            transitions.withLock { $0.append(state) }
        }
        let preparation = Task {
            try await engine.prepare { _, _, _, _ in
                started.continuation.yield(())
                // Simulate a downloader that can complete with an error after cancellation.
                await Task.detached {
                    for await _ in mayFinish.stream { break }
                }.value
                throw URLError(.cannotConnectToHost)
            }
        }

        for await _ in started.stream { break }
        await engine.shutdown()
        mayFinish.continuation.finish()
        await #expect(throws: CancellationError.self) { try await preparation.value }
        #expect(await engine.loadState == .idle)
        #expect(transitions.withLock { $0 } == [.downloading(progress: 0), .idle])
        #endif
    }
}
