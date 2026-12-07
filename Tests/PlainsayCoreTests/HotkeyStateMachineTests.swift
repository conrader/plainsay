import CoreGraphics
import Testing
@testable import PlainsayCore

@Suite("Hotkey hold-vs-tap")
struct HotkeyStateMachineTests {
    @Test("A long press records for exactly as long as it is held")
    func longPressIsPushToTalk() {
        var machine = HotkeyStateMachine(mode: .hybrid, tapThreshold: 0.25)

        #expect(machine.handle(.down(at: 0)) == .start)
        #expect(machine.isRecording)
        #expect(machine.recordingStyle == .releaseToFinish)
        #expect(machine.handle(.up(at: 1.5)) == .stop)
        #expect(!machine.isRecording)
        #expect(machine.recordingStyle == nil)
    }

    @Test("A quick tap latches recording on until the next press")
    func quickTapLatches() {
        var machine = HotkeyStateMachine(mode: .hybrid, tapThreshold: 0.25)

        #expect(machine.handle(.down(at: 0)) == .start)
        // Released quickly: keep recording rather than stopping.
        #expect(machine.handle(.up(at: 0.1)) == .none)
        #expect(machine.isRecording)
        #expect(machine.recordingStyle == .tapToFinish)

        // Second tap ends it...
        #expect(machine.handle(.down(at: 5.0)) == .stop)
        #expect(!machine.isRecording)
        // ...and its release must not start a new recording.
        #expect(machine.handle(.up(at: 5.05)) == .none)
        #expect(!machine.isRecording)
    }

    @Test("A press exactly at the threshold counts as a hold")
    func thresholdBoundaryIsHold() {
        var machine = HotkeyStateMachine(mode: .hybrid, tapThreshold: 0.25)

        _ = machine.handle(.down(at: 0))
        #expect(machine.handle(.up(at: 0.25)) == .stop)
    }

    @Test("Latched recording survives a stray release")
    func strayReleaseWhileLatchedIsIgnored() {
        var machine = HotkeyStateMachine(mode: .hybrid, tapThreshold: 0.25)

        _ = machine.handle(.down(at: 0))
        _ = machine.handle(.up(at: 0.1))
        #expect(machine.handle(.up(at: 0.2)) == .none)
        #expect(machine.isRecording)
    }

    @Test("Hold-only mode never latches")
    func holdOnlyIgnoresTaps() {
        var machine = HotkeyStateMachine(mode: .holdOnly, tapThreshold: 0.25)

        #expect(machine.handle(.down(at: 0)) == .start)
        #expect(machine.handle(.up(at: 0.01)) == .stop)
        #expect(!machine.isRecording)
    }

    @Test("Toggle-only mode ignores releases entirely")
    func toggleOnlyUsesPressesOnly() {
        var machine = HotkeyStateMachine(mode: .toggleOnly)

        #expect(machine.handle(.down(at: 0)) == .start)
        #expect(machine.recordingStyle == .tapToFinish)
        #expect(machine.handle(.up(at: 0.01)) == .none)
        #expect(machine.isRecording)
        #expect(machine.handle(.down(at: 3)) == .stop)
        #expect(!machine.isRecording)
    }

    @Test("Reset abandons an in-flight press without emitting a command")
    func resetClearsState() {
        var machine = HotkeyStateMachine(mode: .hybrid)

        _ = machine.handle(.down(at: 0))
        machine.reset()

        #expect(!machine.isRecording)
        // The stranded release must not be read as the end of a recording.
        #expect(machine.handle(.up(at: 1)) == .none)
    }
}

@Suite("Hotkey monitor")
@MainActor
struct HotkeyMonitorTests {
    @Test("A handled Escape consumes its whole key sequence and cancels once")
    func handledEscapeIsConsumed() {
        let monitor = HotkeyMonitor()
        var cancellationCount = 0
        monitor.onCancel = {
            cancellationCount += 1
            return true
        }

        #expect(monitor.handle(type: .keyDown, keyCode: 53, flags: 0, isAutorepeat: false))
        #expect(monitor.handle(type: .keyDown, keyCode: 53, flags: 0, isAutorepeat: true))
        #expect(monitor.handle(type: .keyUp, keyCode: 53, flags: 0, isAutorepeat: false))

        #expect(cancellationCount == 1)
    }

    @Test("Escape stays available to the frontmost app while Plainsay is idle")
    func idleEscapePassesThrough() {
        let monitor = HotkeyMonitor()
        monitor.onCancel = { false }

        #expect(!monitor.handle(type: .keyDown, keyCode: 53, flags: 0, isAutorepeat: false))
        #expect(!monitor.handle(type: .keyDown, keyCode: 53, flags: 0, isAutorepeat: true))
        #expect(!monitor.handle(type: .keyUp, keyCode: 53, flags: 0, isAutorepeat: false))
    }

    @Test("The dictation hotkey is observed but never consumed")
    func dictationHotkeyPassesThrough() {
        let monitor = HotkeyMonitor(binding: .f13Key)
        var edges: [HotkeyEdge] = []
        monitor.onEdge = { edges.append($0) }

        #expect(!monitor.handle(type: .keyDown, keyCode: monitor.binding.keyCode, flags: 0, isAutorepeat: false))
        #expect(!monitor.handle(type: .keyUp, keyCode: monitor.binding.keyCode, flags: 0, isAutorepeat: false))
        #expect(edges.count == 2)
    }

    @Test("Translation hotkey consumes keyDown, autorepeat, and keyUp and dispatches asynchronously once")
    func translationHotkeyConsumesWholeSequence() async {
        let monitor = HotkeyMonitor()
        var toggleCount = 0
        monitor.onTranslationToggle = { toggleCount += 1 }
        let chord = TranslationHotkey.controlOptionCommandT
        let flags = chord.requiredFlags.rawValue

        #expect(monitor.handle(type: .keyDown, keyCode: chord.keyCode, flags: flags, isAutorepeat: false))
        // Dispatched asynchronously via Task so it never blocks the CGEventTap callback.
        #expect(toggleCount == 0)
        // Autorepeat and keyUp (even after modifiers are released) must also be consumed.
        #expect(monitor.handle(type: .keyDown, keyCode: chord.keyCode, flags: flags, isAutorepeat: true))
        #expect(monitor.handle(type: .keyDown, keyCode: chord.keyCode, flags: 0, isAutorepeat: true))
        #expect(monitor.handle(type: .keyUp, keyCode: chord.keyCode, flags: 0, isAutorepeat: false))

        // After keyUp, plain 't' passes through normally.
        #expect(!monitor.handle(type: .keyDown, keyCode: chord.keyCode, flags: 0, isAutorepeat: false))
        #expect(!monitor.handle(type: .keyUp, keyCode: chord.keyCode, flags: 0, isAutorepeat: false))

        for _ in 0..<10 where toggleCount == 0 { await Task.yield() }
        #expect(toggleCount == 1)
    }

    @Test("stop() resets an in-flight translation hotkey sequence")
    func translationHotkeyResetsOnStop() {
        let monitor = HotkeyMonitor()
        let chord = TranslationHotkey.controlOptionCommandT
        let flags = chord.requiredFlags.rawValue

        #expect(monitor.handle(type: .keyDown, keyCode: chord.keyCode, flags: flags, isAutorepeat: false))
        monitor.stop()

        #expect(!monitor.handle(type: .keyDown, keyCode: chord.keyCode, flags: 0, isAutorepeat: true))
        #expect(!monitor.handle(type: .keyUp, keyCode: chord.keyCode, flags: 0, isAutorepeat: false))
    }

    @Test("Changing translationHotkey resets an in-flight sequence")
    func translationHotkeyResetsOnChordChange() {
        let monitor = HotkeyMonitor()
        let chord = TranslationHotkey.controlOptionCommandT
        let flags = chord.requiredFlags.rawValue

        #expect(monitor.handle(type: .keyDown, keyCode: chord.keyCode, flags: flags, isAutorepeat: false))
        // Assigning the same chord does not clear the in-flight sequence.
        monitor.translationHotkey = chord
        #expect(monitor.handle(type: .keyDown, keyCode: chord.keyCode, flags: 0, isAutorepeat: true))

        // Changing to a different chord resets the sequence.
        monitor.translationHotkey = TranslationHotkey(keyCode: 16, requiredFlags: chord.requiredFlags)
        monitor.translationHotkey = chord
        #expect(!monitor.handle(type: .keyUp, keyCode: chord.keyCode, flags: 0, isAutorepeat: false))
    }

    @Test("Swapping binding while pressed emits up and continues handling the new binding")
    func bindingSwapWhileDownEmitsUpAndHandlesNewBinding() {
        let monitor = HotkeyMonitor(binding: .f13Key)
        var edges: [HotkeyEdge] = []
        monitor.onEdge = { edges.append($0) }

        #expect(!monitor.handle(type: .keyDown, keyCode: HotkeyBinding.f13Key.keyCode, flags: 0, isAutorepeat: false))
        #expect(edges.count == 1)
        if case .down = edges[0] { } else { Issue.record("Expected initial .down edge") }

        monitor.binding = .rightOptionKey
        #expect(edges.count == 2)
        if case .up = edges[1] { } else { Issue.record("Expected synthetic .up edge on binding swap") }

        // Stray release of the old binding is ignored.
        #expect(!monitor.handle(type: .keyUp, keyCode: HotkeyBinding.f13Key.keyCode, flags: 0, isAutorepeat: false))
        #expect(edges.count == 2)

        // Subsequent presses and releases of the new binding work normally.
        let rightOptionMask = HotkeyBinding.rightOptionKey.modifierMask ?? 0
        #expect(!monitor.handle(type: .flagsChanged, keyCode: HotkeyBinding.rightOptionKey.keyCode, flags: rightOptionMask, isAutorepeat: false))
        #expect(!monitor.handle(type: .flagsChanged, keyCode: HotkeyBinding.rightOptionKey.keyCode, flags: 0, isAutorepeat: false))
        #expect(edges.count == 4)
        if case .down = edges[2] { } else { Issue.record("Expected .down for new binding") }
        if case .up = edges[3] { } else { Issue.record("Expected .up for new binding") }
    }
}
