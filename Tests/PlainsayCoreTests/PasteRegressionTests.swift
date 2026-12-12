import AppKit
import Foundation
import Testing
@testable import PlainsayCore

// The false "not pasted" notices of issue #55's follow-up: dictations held on
// the clipboard while the user never left the field they dictated into. Each
// test here failed before the fix.
@Suite("Paste false-refusal regression")
struct PasteRegressionTests {
    /// A minimal `.app` on disk, with or without Electron's framework inside.
    private func makeBundle(electron: Bool) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsay-paste-\(UUID().uuidString)", isDirectory: true)
        let app = root.appendingPathComponent("Grok Bot.app", isDirectory: true)
        let frameworks = app.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        try FileManager.default.createDirectory(at: frameworks, withIntermediateDirectories: true)
        if electron {
            try FileManager.default.createDirectory(
                at: frameworks.appendingPathComponent("Electron Framework.framework", isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        return app
    }

    @Test("An Electron app that hides its focused editor still gets the paste")
    func electronAppUsesFocusedWindow() throws {
        // What happened: Grok Bot (`com.anysphere.sand`, Electron) was in
        // front the whole time, Accessibility said "no focused element"
        // because Chromium keeps its tree off until asked, and every
        // dictation went to the clipboard. Codex had the same problem and an
        // exception by bundle id; this is the same app shape.
        let app = try makeBundle(electron: true)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }

        let allowed = PasteboardTextInserter.allowsFocusedWindowFallback(
            bundleIdentifier: "com.anysphere.sand",
            bundleURL: app
        )
        #expect(allowed)
        #expect(PasteboardTextInserter.shouldAttemptPaste(
            focusedElement: .absent,
            focusedWindow: .present,
            allowsFocusedWindowFallback: allowed
        ))
    }

    @Test("A native app with nothing focused still keeps the dictation on the clipboard")
    func nativeAppWithoutFocusKeepsClipboard() throws {
        let app = try makeBundle(electron: false)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }

        #expect(!PasteboardTextInserter.allowsFocusedWindowFallback(
            bundleIdentifier: "com.example.native",
            bundleURL: app
        ))
        #expect(PasteboardTextInserter.allowsFocusedWindowFallback(
            bundleIdentifier: "com.openai.codex",
            bundleURL: nil
        ))
    }

    @Test("Plainsay in front at paste time is not a switch")
    func plainsayInFrontIsNotASwitch() {
        // Its HUD, menu or a window of its own can be in front for a moment;
        // none of that is the user going somewhere else.
        let observation = PasteTargetObservation(isTerminated: false, front: .plainsay, focusedWindowStillMatches: nil)
        #expect(FrontmostPasteTarget.decide(observation) == .paste)
    }

    @Test("No frontmost app at all is doubt, and doubt pastes")
    func unknownFrontPastes() {
        let observation = PasteTargetObservation(isTerminated: false, front: .unknown, focusedWindowStillMatches: nil)
        #expect(FrontmostPasteTarget.decide(observation) == .paste)
    }

    @Test("Plainsay is never captured as the paste target")
    @MainActor
    func plainsayIsNeverTheTarget() {
        // A target that is Plainsay would be "re-activated" at paste time,
        // pulling Plainsay over the app the user is actually in.
        #expect(FrontmostPasteTarget.target(for: NSRunningApplication.current) == nil)
    }

    @MainActor
    private final class MemoryBoard: InsertionPasteboard {
        var changeCount = 0
        var text = "old"

        func writeDictation(_ text: String, concealed: Bool) {
            self.text = text
            changeCount += 1
        }

        func restoreSnapshot(_ snapshot: PasteboardSnapshot) {
            text = "old"
            changeCount += 1
        }
    }

    @MainActor
    private final class FieldTarget: DictationPasteTargeting {
        let bundleIdentifier: String? = "example.editor"
        let captured: Int?
        var current: Int?

        init(_ field: Int?) {
            captured = field
            current = field
        }

        func reacquire() async -> PasteTargetDecision { revalidate() }

        func revalidate() -> PasteTargetDecision {
            FrontmostPasteTarget.decide(PasteTargetObservation(
                isTerminated: false, front: .target, focusedWindowStillMatches: true,
                focusedElementStillMatches: captured.flatMap { field in current.map { $0 == field } }
            ))
        }
    }

    @Test("The final check blocks a field switch during pasteDelay and tolerates missing AX identity")
    @MainActor
    func revalidateBeforePaste() async {
        for (start, end): (Int?, Int?) in [(1, 2), (1, 1), (1, nil), (nil, 2), (nil, nil)] {
            let target = FieldTarget(start)
            let initial = await target.reacquire()
            #expect(initial == .paste)
            let board = MemoryBoard()
            var events = 0
            let outcome = await PasteboardTextInserter().insert(
                "dictation", target: target, keepOnClipboard: false, concealed: false,
                pasteboard: board, isTrusted: { true },
                certaintyProbe: { end == nil ? .unconfirmed : .confirmed },
                captureSnapshot: { _ in PasteboardSnapshot(items: []) },
                sendPaste: { events += 1 },
                sleep: { _ in target.current = end }
            )
            if start == 1 && end == 2 {
                #expect(outcome == .targetUnavailable(.elementChanged))
                #expect(events == 0)
                #expect(board.text == "dictation")
            } else {
                #expect(outcome == (end == nil ? .insertedUnconfirmed : .inserted))
                #expect(events == 1)
            }
        }
    }

    @Test("Copy during pasteDelay wins without sending ⌘V or restoring a snapshot", arguments: [true, false])
    @MainActor
    func concurrentCopy(keep: Bool) async {
        let board = MemoryBoard()
        var events = 0
        var delays: [Duration] = []
        let outcome = await PasteboardTextInserter().insert(
            "dictation", keepOnClipboard: keep, concealed: false,
            pasteboard: board, isTrusted: { true }, certaintyProbe: { .confirmed },
            captureSnapshot: { _ in PasteboardSnapshot(items: []) },
            sendPaste: { events += 1 },
            sleep: { delay in
                delays.append(delay)
                #expect(board.text == "dictation")
                board.writeDictation("new copy", concealed: false)
            }
        )
        #expect(delays == [.milliseconds(20)])
        #expect(events == 0)
        #expect(!outcome.sentPaste)
        #expect(outcome == .interrupted(clipboardKept: false))
        #expect(board.text == "new copy")
    }

    @Test("Cancellation during pasteDelay skips the event and leaves the transcript recoverable")
    @MainActor
    func cancelledBeforePaste() async {
        let task = Task { @MainActor in
            let board = MemoryBoard()
            let outcome = await PasteboardTextInserter().insert(
                "dictation", keepOnClipboard: false, concealed: true,
                pasteboard: board, isTrusted: { true }, certaintyProbe: { .confirmed },
                captureSnapshot: { _ in PasteboardSnapshot(items: []) },
                sendPaste: { Issue.record("Unexpected paste") },
                sleep: { _ in withUnsafeCurrentTask { $0?.cancel() } }
            )
            #expect(board.text == "dictation")
            return outcome
        }
        let outcome = await task.value
        #expect(outcome == .interrupted(clipboardKept: true))
    }
}
