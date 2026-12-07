import AppKit
import Testing
@testable import PlainsayCore

@Suite("Audio sample sink")
struct AudioSampleSinkTests {
    @Test("Tail snapshots are bounded, independent, and do not consume audio")
    func tailSnapshots() {
        let sink = AudioSampleSink(seconds: 1, sampleRate: 4)
        #expect(sink.drain(last: 2).isEmpty)
        let samples: [Float] = [1, 2, 3]
        samples.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }
        let tail = sink.drain(last: 2)
        #expect(tail == [2, 3])
        #expect(sink.drain(last: 10) == samples)
        #expect(sink.drain(last: 0).isEmpty)
        #expect(sink.drain(last: -1).isEmpty)
        let extra: [Float] = [4, 5]
        extra.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }
        #expect(sink.drain(last: 2) == [3, 4])
        #expect(sink.drain() == [1, 2, 3, 4])
        #expect(sink.didOverflow)
        sink.reset()
        #expect(sink.drain(last: 2).isEmpty)
        extra.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }
        #expect(sink.drain(last: 2) == extra)
        #expect(tail == [2, 3])
    }

    @Test("Appended samples come back in order")
    func appendAndDrain() {
        let sink = AudioSampleSink(seconds: 1, sampleRate: 100)
        let samples: [Float] = [0.1, 0.2, 0.3]

        samples.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }

        #expect(sink.count == 3)
        #expect(sink.drain() == [0.1, 0.2, 0.3])
    }

    @Test("Writing past capacity truncates and flags the overflow")
    func overflowIsBounded() {
        let sink = AudioSampleSink(seconds: 1, sampleRate: 4)
        let samples = [Float](repeating: 0.5, count: 10)

        samples.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }

        #expect(sink.count == 4)
        #expect(sink.isAtCapacity)
        #expect(sink.didOverflow)
    }

    @Test("The exact final sample signals capacity before anything is dropped")
    func exactCapacitySignalsBeforeOverflow() {
        let sink = AudioSampleSink(seconds: 1, sampleRate: 4)
        let exactFit: [Float] = [0.1, 0.2, 0.3, 0.4]

        exactFit.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }

        #expect(sink.count == 4)
        #expect(sink.isAtCapacity)
        #expect(!sink.didOverflow)

        let extra: [Float] = [0.5]
        extra.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }
        #expect(sink.count == 4)
        #expect(sink.didOverflow)
        #expect(sink.drain() == exactFit)
    }

    @Test("Reset rewinds for the next recording")
    func resetClears() {
        let sink = AudioSampleSink(seconds: 1, sampleRate: 100)
        let samples: [Float] = [0.4, 0.4]
        samples.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }

        sink.reset()

        #expect(sink.count == 0)
        #expect(!sink.isAtCapacity)
        #expect(sink.drain().isEmpty)
        #expect(sink.level == 0)
    }

    @Test("Silence reads as zero on the meter, loud audio near full")
    func levelMapping() {
        let quiet = AudioSampleSink(seconds: 1, sampleRate: 100)
        let silence = [Float](repeating: 0, count: 10)
        silence.withUnsafeBufferPointer { quiet.append($0.baseAddress!, count: $0.count) }
        #expect(quiet.normalizedLevel == 0)

        let loud = AudioSampleSink(seconds: 1, sampleRate: 100)
        let full = [Float](repeating: 1.0, count: 10)
        full.withUnsafeBufferPointer { loud.append($0.baseAddress!, count: $0.count) }
        #expect(loud.normalizedLevel > 0.95)
    }

    @Test("Zero-capacity sink handles allocation, overflow, drain, and reset safely")
    func zeroCapacitySink() {
        let sink = AudioSampleSink(seconds: 0, sampleRate: 16_000)
        #expect(sink.capacity == 0)
        #expect(sink.count == 0)
        #expect(sink.isAtCapacity)
        #expect(!sink.didOverflow)
        #expect(sink.level == 0)
        #expect(sink.normalizedLevel == 0)
        #expect(sink.drain().isEmpty)
        #expect(sink.drain(last: 10).isEmpty)

        let samples: [Float] = [0.25, -0.5]
        samples.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }
        #expect(sink.count == 0)
        #expect(sink.isAtCapacity)
        #expect(sink.didOverflow)
        #expect(sink.level == 0)
        #expect(sink.drain().isEmpty)

        sink.reset()
        #expect(!sink.didOverflow)
        #expect(sink.isAtCapacity)
    }

    @Test("Non-positive append counts are ignored without mutating state")
    func nonPositiveAppendCountIsNoOp() {
        let sink = AudioSampleSink(seconds: 1, sampleRate: 8)
        let samples: [Float] = [0.5]
        samples.withUnsafeBufferPointer { ptr in
            sink.append(ptr.baseAddress!, count: 0)
            sink.append(ptr.baseAddress!, count: -3)
        }
        #expect(sink.count == 0)
        #expect(sink.level == 0)
        #expect(!sink.didOverflow)
        #expect(!sink.isAtCapacity)
        #expect(sink.drain().isEmpty)
    }

    @Test("RMS level matches exact root-mean-square across constant, signed, large, and truncated buffers")
    func rmsAccuracy() {
        let sink = AudioSampleSink(seconds: 1, sampleRate: 512)

        let constant: [Float] = [0.5, 0.5, 0.5, 0.5]
        constant.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }
        #expect(abs(sink.level - 0.5) < 1e-6)

        let mixed: [Float] = [0.3, -0.4]
        mixed.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }
        let expectedMixed = ((Float(0.09) + Float(0.16)) / 2).squareRoot()
        #expect(abs(sink.level - expectedMixed) < 1e-6)

        // Larger buffer exercises SIMD lanes and scalar tail in vDSP_measqv.
        let large: [Float] = (0..<259).map { i in
            let sign: Float = (i % 2 == 0) ? 1 : -1
            return sign * Float(i % 10) * 0.1
        }
        large.withUnsafeBufferPointer { sink.append($0.baseAddress!, count: $0.count) }
        let expectedLarge = (large.reduce(Float(0)) { $0 + $1 * $1 } / Float(large.count)).squareRoot()
        #expect(abs(sink.level - expectedLarge) < 1e-5)

        // Truncated append must compute RMS only over the n samples actually written.
        let small = AudioSampleSink(seconds: 1, sampleRate: 2)
        let overflowing: [Float] = [0.6, 0.8, 100.0]
        overflowing.withUnsafeBufferPointer { small.append($0.baseAddress!, count: $0.count) }
        let expectedTruncated = ((Float(0.36) + Float(0.64)) / 2).squareRoot()
        #expect(small.count == 2)
        #expect(small.isAtCapacity)
        #expect(small.didOverflow)
        #expect(abs(small.level - expectedTruncated) < 1e-6)

        small.reset()
        #expect(!small.didOverflow)
        #expect(!small.isAtCapacity)
        #expect(small.count == 0)
        #expect(small.level == 0)
    }
}

@Suite("Pasteboard handling")
@MainActor
struct PasteboardSnapshotTests {
    /// A private pasteboard: these tests must not touch the user's clipboard.
    private func makePasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("com.plainsay.tests.\(UUID().uuidString)"))
    }

    @Test("Text survives a snapshot and restore")
    func roundTripsText() {
        let pasteboard = makePasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original clipboard", forType: .string)

        let snapshot = PasteboardSnapshot.capture(from: pasteboard)

        pasteboard.clearContents()
        pasteboard.setString("dictated text", forType: .string)
        #expect(pasteboard.string(forType: .string) == "dictated text")

        snapshot.restore(to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "original clipboard")
    }

    @Test("Non-text contents are preserved too")
    func roundTripsArbitraryData() throws {
        let pasteboard = makePasteboard()
        let type = NSPasteboard.PasteboardType("public.png")
        let payload = Data([0x89, 0x50, 0x4E, 0x47])

        pasteboard.clearContents()
        pasteboard.setData(payload, forType: type)

        let snapshot = PasteboardSnapshot.capture(from: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString("dictated text", forType: .string)
        snapshot.restore(to: pasteboard)

        #expect(pasteboard.data(forType: type) == payload)
    }

    @Test("Multi-type items preserve representation preference order across snapshot and restore")
    func preservesTypePreferenceOrder() throws {
        let pasteboard = makePasteboard()
        let orderedTypes = [
            NSPasteboard.PasteboardType("com.plainsay.test.first"),
            NSPasteboard.PasteboardType("com.plainsay.test.second"),
            NSPasteboard.PasteboardType("com.plainsay.test.third"),
            NSPasteboard.PasteboardType.string,
        ]

        let item = NSPasteboardItem()
        for (index, type) in orderedTypes.enumerated() {
            item.setData(Data("payload-\(index)".utf8), forType: type)
        }
        pasteboard.clearContents()
        pasteboard.writeObjects([item])

        let snapshot = PasteboardSnapshot.capture(from: pasteboard)
        let orderedRawTypes = orderedTypes.map(\.rawValue)
        #expect(snapshot.items.first?.map(\.type).filter(orderedRawTypes.contains) == orderedRawTypes)

        pasteboard.clearContents()
        pasteboard.setString("dictated text", forType: .string)
        snapshot.restore(to: pasteboard)

        let restoredItem = try #require(pasteboard.pasteboardItems?.first)
        #expect(restoredItem.types.filter(orderedTypes.contains) == orderedTypes)
        for (index, type) in orderedTypes.enumerated() {
            #expect(restoredItem.data(forType: type) == Data("payload-\(index)".utf8))
        }
    }

    @Test("Restoring an empty snapshot leaves the pasteboard empty, not stale")
    func emptySnapshotClears() {
        let pasteboard = makePasteboard()
        pasteboard.clearContents()

        let snapshot = PasteboardSnapshot.capture(from: pasteboard)
        #expect(snapshot.isEmpty)

        pasteboard.setString("dictated text", forType: .string)
        snapshot.restore(to: pasteboard)

        #expect(pasteboard.string(forType: .string) == nil)
    }

    @Test("A definite empty focus result suppresses synthetic paste")
    func definiteMissingFocusSuppressesPaste() {
        let successfulEmpty = PasteboardTextInserter.accessibilityValueState(
            queryResult: .success,
            valuePresent: false
        )
        let explicitNoValue = PasteboardTextInserter.accessibilityValueState(
            queryResult: .noValue,
            valuePresent: false
        )

        #expect(successfulEmpty == .absent)
        #expect(explicitNoValue == .absent)
        #expect(!PasteboardTextInserter.shouldAttemptPaste(
            focusedElement: successfulEmpty,
            focusedWindow: explicitNoValue,
            allowsFocusedWindowFallback: false
        ))
    }

    @Test("Accessibility query errors require a focused window")
    func uncertainFocusRequiresWindow() {
        let focused = PasteboardTextInserter.accessibilityValueState(
            queryResult: .success,
            valuePresent: true
        )
        let busy = PasteboardTextInserter.accessibilityValueState(
            queryResult: .cannotComplete,
            valuePresent: false
        )
        let unsupported = PasteboardTextInserter.accessibilityValueState(
            queryResult: .attributeUnsupported,
            valuePresent: false
        )

        #expect(focused == .present)
        #expect(busy == .unknown)
        #expect(unsupported == .unknown)
        #expect(!PasteboardTextInserter.shouldAttemptPaste(
            focusedElement: busy,
            focusedWindow: .absent,
            allowsFocusedWindowFallback: false
        ))
        #expect(PasteboardTextInserter.shouldAttemptPaste(
            focusedElement: busy,
            focusedWindow: focused,
            allowsFocusedWindowFallback: false
        ))
        #expect(PasteboardTextInserter.shouldAttemptPaste(
            focusedElement: focused,
            focusedWindow: .absent,
            allowsFocusedWindowFallback: false
        ))
    }

    @Test("ChatGPT can use its focused window when its custom editor is hidden from Accessibility")
    func chatGPTFocusedWindowFallback() {
        #expect(PasteboardTextInserter.shouldAttemptPaste(
            focusedElement: .absent,
            focusedWindow: .present,
            allowsFocusedWindowFallback: true
        ))
        #expect(!PasteboardTextInserter.shouldAttemptPaste(
            focusedElement: .absent,
            focusedWindow: .present,
            allowsFocusedWindowFallback: false
        ))
    }
}

@Suite("Pasteboard text inserter")
@MainActor
struct PasteboardTextInserterTests {
    private func makePasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("com.plainsay.tests.\(UUID().uuidString)"))
    }

    @Test("Confirmed paste with restore evaluates certainty first, captures snapshot, waits, and restores")
    func confirmedPasteCapturesAndRestores() async {
        let pasteboard = makePasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original clipboard", forType: .string)

        let pasteDelay: Duration = .milliseconds(20)
        let restoreDelay: Duration = .milliseconds(600)
        let inserter = PasteboardTextInserter(pasteDelay: pasteDelay, restoreDelay: restoreDelay)

        var events: [String] = []
        var sleeps: [Duration] = []
        var capturedCount = 0
        var pasteCount = 0

        let outcome = await inserter.insert(
            "dictated text",
            keepOnClipboard: false,
            concealed: false,
            pasteboard: pasteboard,
            isTrusted: { true },
            certaintyProbe: {
                events.append("certainty")
                return .confirmed
            },
            captureSnapshot: { pb in
                events.append("capture")
                capturedCount += 1
                return PasteboardSnapshot.capture(from: pb)
            },
            sendPaste: {
                events.append("paste")
                pasteCount += 1
            },
            sleep: { duration in
                sleeps.append(duration)
                events.append("sleep")
            }
        )

        #expect(outcome == .inserted)
        #expect(capturedCount == 1)
        #expect(pasteCount == 1)
        #expect(sleeps == [pasteDelay, restoreDelay])
        #expect(events == ["certainty", "capture", "sleep", "paste", "sleep"])
        #expect(pasteboard.string(forType: .string) == "original clipboard")
    }

    @Test("Confirmed paste skips restoring if the pasteboard changed during restoreDelay")
    func confirmedPasteDoesNotClobberConcurrentCopy() async {
        let pasteboard = makePasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original clipboard", forType: .string)

        let pasteDelay: Duration = .milliseconds(20)
        let restoreDelay: Duration = .milliseconds(600)
        let inserter = PasteboardTextInserter(pasteDelay: pasteDelay, restoreDelay: restoreDelay)

        var sleeps: [Duration] = []
        let outcome = await inserter.insert(
            "dictated text",
            keepOnClipboard: false,
            concealed: false,
            pasteboard: pasteboard,
            isTrusted: { true },
            certaintyProbe: { .confirmed },
            captureSnapshot: { PasteboardSnapshot.capture(from: $0) },
            sendPaste: {},
            sleep: { duration in
                sleeps.append(duration)
                if duration == restoreDelay {
                    pasteboard.clearContents()
                    pasteboard.setString("copied meanwhile", forType: .string)
                }
            }
        )

        #expect(outcome == .inserted)
        #expect(sleeps == [pasteDelay, restoreDelay])
        #expect(pasteboard.string(forType: .string) == "copied meanwhile")
    }

    @Test("Confirmed paste skips restoring if the task is cancelled during restoreDelay")
    func confirmedPasteSkipsRestoreWhenCancelled() async {
        let pasteboard = makePasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original clipboard", forType: .string)

        let pasteDelay: Duration = .milliseconds(20)
        let restoreDelay: Duration = .milliseconds(600)
        let inserter = PasteboardTextInserter(pasteDelay: pasteDelay, restoreDelay: restoreDelay)

        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let task = Task { @MainActor in
            await inserter.insert(
                "dictated text",
                keepOnClipboard: false,
                concealed: false,
                pasteboard: pasteboard,
                isTrusted: { true },
                certaintyProbe: { .confirmed },
                captureSnapshot: { PasteboardSnapshot.capture(from: $0) },
                sendPaste: {},
                sleep: { duration in
                    if duration == restoreDelay {
                        enteredContinuation.yield()
                        enteredContinuation.finish()
                        try? await Task.sleep(for: .seconds(10))
                    }
                }
            )
        }

        // Wait deterministically until the task enters restoreDelay, then cancel it.
        for await _ in enteredStream { break }
        task.cancel()
        let outcome = await task.value

        #expect(outcome == .inserted)
        #expect(pasteboard.string(forType: .string) == "dictated text")
    }

    @Test("keepOnClipboard skips snapshot capture and restoreDelay")
    func keepOnClipboardSkipsSnapshotAndRestoreDelay() async {
        let pasteboard = makePasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original clipboard", forType: .string)

        let pasteDelay: Duration = .milliseconds(20)
        let restoreDelay: Duration = .milliseconds(600)
        let inserter = PasteboardTextInserter(pasteDelay: pasteDelay, restoreDelay: restoreDelay)

        var capturedCount = 0
        var pasteCount = 0
        var sleeps: [Duration] = []

        let outcome = await inserter.insert(
            "dictated text",
            keepOnClipboard: true,
            concealed: false,
            pasteboard: pasteboard,
            isTrusted: { true },
            certaintyProbe: { .confirmed },
            captureSnapshot: { pb in
                capturedCount += 1
                return PasteboardSnapshot.capture(from: pb)
            },
            sendPaste: { pasteCount += 1 },
            sleep: { sleeps.append($0) }
        )

        #expect(outcome == .inserted)
        #expect(capturedCount == 0)
        #expect(pasteCount == 1)
        #expect(sleeps == [pasteDelay])
        #expect(pasteboard.string(forType: .string) == "dictated text")
    }

    @Test("Unconfirmed paste skips snapshot capture and restoreDelay and leaves dictation on clipboard")
    func unconfirmedPasteSkipsSnapshotAndRestoreDelay() async {
        let pasteboard = makePasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original clipboard", forType: .string)

        let pasteDelay: Duration = .milliseconds(20)
        let restoreDelay: Duration = .milliseconds(600)
        let inserter = PasteboardTextInserter(pasteDelay: pasteDelay, restoreDelay: restoreDelay)

        var capturedCount = 0
        var pasteCount = 0
        var sleeps: [Duration] = []

        let outcome = await inserter.insert(
            "dictated text",
            keepOnClipboard: false,
            concealed: false,
            pasteboard: pasteboard,
            isTrusted: { true },
            certaintyProbe: { .unconfirmed },
            captureSnapshot: { pb in
                capturedCount += 1
                return PasteboardSnapshot.capture(from: pb)
            },
            sendPaste: { pasteCount += 1 },
            sleep: { sleeps.append($0) }
        )

        #expect(outcome == .insertedUnconfirmed)
        #expect(capturedCount == 0)
        #expect(pasteCount == 1)
        #expect(sleeps == [pasteDelay])
        #expect(pasteboard.string(forType: .string) == "dictated text")
    }

    @Test("No focused element or missing Accessibility skips snapshot, paste, and sleeps while writing concealed text")
    func noFocusedElementSkipsSnapshotAndSleeps() async {
        let pasteboard = makePasteboard()
        pasteboard.clearContents()
        pasteboard.setString("original clipboard", forType: .string)

        let inserter = PasteboardTextInserter(pasteDelay: .milliseconds(20), restoreDelay: .milliseconds(600))

        var probeCount = 0
        var capturedCount = 0
        var pasteCount = 0
        var sleeps: [Duration] = []

        let untrustedOutcome = await inserter.insert(
            "private dictation",
            keepOnClipboard: false,
            concealed: true,
            pasteboard: pasteboard,
            isTrusted: { false },
            certaintyProbe: {
                probeCount += 1
                return .confirmed
            },
            captureSnapshot: { pb in
                capturedCount += 1
                return PasteboardSnapshot.capture(from: pb)
            },
            sendPaste: { pasteCount += 1 },
            sleep: { sleeps.append($0) }
        )

        #expect(untrustedOutcome == .noFocusedElement)
        #expect(probeCount == 0)
        #expect(capturedCount == 0)
        #expect(pasteCount == 0)
        #expect(sleeps.isEmpty)
        #expect(pasteboard.string(forType: .string) == "private dictation")
        #expect(pasteboard.types?.contains(ConcealedPasteboard.concealedType) == true)
        #expect(pasteboard.types?.contains(ConcealedPasteboard.transientType) == true)

        let noneOutcome = await inserter.insert(
            "plain dictation",
            keepOnClipboard: false,
            concealed: false,
            pasteboard: pasteboard,
            isTrusted: { true },
            certaintyProbe: {
                probeCount += 1
                return .none
            },
            captureSnapshot: { pb in
                capturedCount += 1
                return PasteboardSnapshot.capture(from: pb)
            },
            sendPaste: { pasteCount += 1 },
            sleep: { sleeps.append($0) }
        )

        #expect(noneOutcome == .noFocusedElement)
        #expect(probeCount == 1)
        #expect(capturedCount == 0)
        #expect(pasteCount == 0)
        #expect(sleeps.isEmpty)
        #expect(pasteboard.string(forType: .string) == "plain dictation")
    }
}

@Suite("Capture shortfall")
struct CaptureShortfallTests {
    /// Ending on a tap-buffer boundary always loses a sliver. That is normal
    /// and must not be reported as speech going missing.
    @Test("One tap buffer of loss stays inside the tolerance")
    func bufferBoundaryLossIsNotAShortfall() {
        // 4096 frames at 48kHz is ~85ms.
        let captured = Int((10.0 - 0.085) * whisperSampleRate)
        let shortfall = AudioRecorder.captureShortfall(heldFor: 10.0, capturedSamples: captured)

        #expect(shortfall < AudioRecorder.captureShortfallTolerance)
    }

    @Test("Capture dying mid-recording is reported as seconds of lost speech")
    func lostSecondsAreMeasured() {
        // Held the key for 40s, but samples stopped arriving at 30s.
        let shortfall = AudioRecorder.captureShortfall(
            heldFor: 40.0,
            capturedSamples: Int(30.0 * whisperSampleRate)
        )

        #expect(abs(shortfall - 10.0) < 0.001)
        #expect(shortfall > AudioRecorder.captureShortfallTolerance)
    }

    /// The scheduler can hand back a captured count marginally longer than the
    /// measured hold; that is not negative speech.
    @Test("More audio than wall clock reports no shortfall")
    func neverNegative() {
        let shortfall = AudioRecorder.captureShortfall(
            heldFor: 5.0,
            capturedSamples: Int(5.2 * whisperSampleRate)
        )

        #expect(shortfall == 0)
    }
}
