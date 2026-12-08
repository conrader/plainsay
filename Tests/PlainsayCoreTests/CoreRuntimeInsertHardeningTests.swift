#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import CoreGraphics
import FluidAudio
import Foundation
import Testing
@testable import PlainsayCore

@Suite("Core runtime, insertion, hotkey, and voice filter hardening")
@MainActor
struct CoreRuntimeInsertHardeningTests {
    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-core-runtime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            _ = chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        try body(dir)
    }

    // MARK: - TextSanitizer

    @Test("sanitizeForInsertion preserves ZWJ emoji, flag tag sequences, and ZWNJ while stripping C0/C1 and bidi overrides")
    func sanitizerPreservesEmojiAndZWNJWhileStrippingControlsAndBidi() {
        let emojiAndScripts = "Hi 👨‍👩‍👧‍👦 👩‍💻 🏳️‍🌈 🏴󠁧󠁢󠁳󠁣󠁴󠁿 می‌خواهم\tline1\nline2"
        #expect(sanitizeForInsertion(emojiAndScripts) == emojiAndScripts)

        // Strips C0/C1 (except \n and \t), bidi direction marks/overrides/isolates, and BOM.
        let unsafe = "\u{FEFF}Hello\u{00}\u{1B}[31m\r\u{7F}\u{85} \u{061C}\u{200E}dir\u{200F} \u{202E}evil\u{202C} \u{2066}iso\u{2069} 👨‍👩‍👧‍👦!"
        #expect(sanitizeForInsertion(unsafe) == "Hello[31m dir evil iso 👨‍👩‍👧‍👦!")
    }

    // MARK: - HotkeyMonitor chord recovery

    @Test("Dropped chord keyUp does not swallow subsequent non-autorepeat keystrokes")
    func droppedChordKeyUpRecoversOnFreshKeyDown() async {
        let monitor = HotkeyMonitor()
        var translationCount = 0
        var voiceEditCount = 0
        var correctionCount = 0
        monitor.onTranslationToggle = { translationCount += 1 }
        monitor.onVoiceEdit = { voiceEditCount += 1 }
        monitor.onCorrectLastDictation = { correctionCount += 1 }

        let chordFlags = CGEventFlags([.maskControl, .maskAlternate, .maskCommand]).rawValue
        let cases: [(keyCode: UInt16, count: () -> Int)] = [
            (TranslationHotkey.controlOptionCommandT.keyCode, { translationCount }),
            (14, { voiceEditCount }), // ⌃⌥⌘E
            (15, { correctionCount }), // ⌃⌥⌘R
        ]

        for item in cases {
            // Initial chord press is consumed; autorepeat is also consumed even if modifiers drop.
            #expect(monitor.handle(type: .keyDown, keyCode: item.keyCode, flags: chordFlags, isAutorepeat: false))
            #expect(monitor.handle(type: .keyDown, keyCode: item.keyCode, flags: 0, isAutorepeat: true))

            // Simulate a dropped keyUp: a fresh non-autorepeat plain press must pass through, not be swallowed.
            #expect(!monitor.handle(type: .keyDown, keyCode: item.keyCode, flags: 0, isAutorepeat: false))
            #expect(!monitor.handle(type: .keyUp, keyCode: item.keyCode, flags: 0, isAutorepeat: false))

            // A fresh chord press after the dropped keyUp must re-trigger cleanly.
            #expect(monitor.handle(type: .keyDown, keyCode: item.keyCode, flags: chordFlags, isAutorepeat: false))
            #expect(monitor.handle(type: .keyUp, keyCode: item.keyCode, flags: 0, isAutorepeat: false))

            for _ in 0..<10 where item.count() < 2 {
                await Task.yield()
            }
            #expect(item.count() == 2)
        }
    }

    // MARK: - VoiceFilterEngine & VoiceEnrollment

    @Test("VoiceFilterEngine rejects zero-energy, non-finite, and overflowing-square vectors safely")
    func voiceFilterRejectsZeroEnergyAndInvalidThresholds() {
        #expect(!VoiceFilterEngine.hasPositiveEnergy([]))
        #expect(!VoiceFilterEngine.hasPositiveEnergy([0, 0, 0, 0]))
        #expect(!VoiceFilterEngine.hasPositiveEnergy([1, .nan, 0, 0]))
        #expect(!VoiceFilterEngine.hasPositiveEnergy([1, .infinity, 0, 0]))
        #expect(VoiceFilterEngine.hasPositiveEnergy([0, -1e-6, 0, 0]))
        #expect(VoiceFilterEngine.hasPositiveEnergy([1e20, 1e20]))

        let samples = [Float](repeating: 0.25, count: Int(whisperSampleRate * 20))
        let validOther = TimedSpeakerSegment(
            speakerId: "2", embedding: [0, 1, 0, 0],
            startTimeSeconds: 0, endTimeSeconds: 10, qualityScore: 1
        )
        let zeroSegment = TimedSpeakerSegment(
            speakerId: "1", embedding: [0, 0, 0, 0],
            startTimeSeconds: 10, endTimeSeconds: 20, qualityScore: 1
        )

        // Zero-energy enrolled embedding must fail open even if threshold > 1.0.
        let zeroEnrolledOutcome = VoiceFilterEngine.filtering(
            samples, segments: [zeroSegment, validOther], matching: [0, 0, 0, 0], threshold: 1.5
        )
        #expect(zeroEnrolledOutcome.samples.count == samples.count)
        #expect(zeroEnrolledOutcome.removed.isEmpty)

        // Zero-energy segment embedding must not match a valid enrollment even if threshold > 1.0:
        // only validOther (0...10s) matches, so zeroSegment (10...20s) is removed.
        let zeroSegmentOutcome = VoiceFilterEngine.filtering(
            samples, segments: [zeroSegment, validOther], matching: [1, 0, 0, 0], threshold: 1.5
        )
        #expect(zeroSegmentOutcome.samples.count == Int(whisperSampleRate * 10))
        #expect(zeroSegmentOutcome.removed == [10.0..<20.0])

        // Non-positive thresholds fail open.
        for badThreshold: Float in [0, -0.5, -.infinity] {
            let outcome = VoiceFilterEngine.filtering(
                samples, segments: [validOther], matching: [0, 1, 0, 0], threshold: badThreshold
            )
            #expect(outcome.samples.count == samples.count)
            #expect(outcome.removed.isEmpty)
        }
    }

    @Test("VoiceEnrollment returns nil on silent or non-finite recordings without touching the model")
    func enrollmentRejectsSilenceAndNonFiniteAudio() async throws {
        final class LocalTestRecorder: AudioRecording {
            var isRecording = false
            var normalizedLevel: Float = 0
            var elapsed: TimeInterval = 0
            var samples: [Float] = []
            func start() throws { isRecording = true }
            func stop() -> [Float] { isRecording = false; return samples }
            func cancel() { isRecording = false }
            func peek() -> [Float] { samples }
        }

        let count = Int(whisperSampleRate * 3)
        for badSamples in [
            [Float](repeating: 0, count: count),
            [Float](repeating: .nan, count: count),
            [Float](repeating: .infinity, count: count),
        ] {
            let recorder = LocalTestRecorder()
            recorder.samples = badSamples
            let enrollment = VoiceEnrollment(recorder: recorder, requestMicrophone: { true })
            try await enrollment.start()
            let embedding = try await enrollment.stopAndExtractEmbedding()
            #expect(embedding == nil)
        }
    }

    @Test("VoiceFilterDebugAudio refuses symlinked directories and symlinked destination files")
    func debugAudioRefusesSymlinksAndProtectsFiles() throws {
        try withTempDirectory { root in
            let targetDir = root.appendingPathComponent("real-target-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            let dirLink = root.appendingPathComponent("dir-link")
            try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: targetDir)

            #expect(throws: (any Error).self) {
                try VoiceFilterDebugAudio.writeDebugAudio(captured: [0.1, -0.1], filtered: [0.1], to: dirLink)
            }
            #expect(!FileManager.default.fileExists(atPath: targetDir.appendingPathComponent("last-captured.wav").path))

            // Real directory, but pre-planted symlink at last-captured.wav must be rejected without clobbering target.
            let safeDir = root.appendingPathComponent("safe-debug", isDirectory: true)
            PrivateFiles.makePrivateDirectory(at: safeDir)
            let externalSecret = root.appendingPathComponent("secret.txt")
            try Data("do-not-overwrite".utf8).write(to: externalSecret)
            let capturedLink = safeDir.appendingPathComponent("last-captured.wav")
            try FileManager.default.createSymbolicLink(at: capturedLink, withDestinationURL: externalSecret)

            #expect(throws: (any Error).self) {
                try VoiceFilterDebugAudio.writeDebugAudio(captured: [0.2, -0.2], filtered: [0.2], to: safeDir)
            }
            #expect(try Data(contentsOf: externalSecret) == Data("do-not-overwrite".utf8))
            // No leftover .tmp staging files in safeDir.
            let leftovers = try FileManager.default.contentsOfDirectory(at: safeDir, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasSuffix(".tmp") }
            #expect(leftovers.isEmpty)
        }
    }
}
