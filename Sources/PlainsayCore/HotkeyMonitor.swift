import AppKit
import Foundation
import IOKit.hid

public enum HotkeyMonitorError: LocalizedError {
    case tapCreationFailed

    public var errorDescription: String? {
        switch self {
        case .tapCreationFailed:
            Localization.coreString(
                "hotkey.tapCreationFailed",
                fallback: "Could not listen for the hotkey. Grant Plainsay Accessibility and Input Monitoring access in System Settings › Privacy & Security, then restart it."
            )
        }
    }
}

/// Watches for the dictation hotkey system-wide via a `CGEventTap`.
///
/// A tap is required rather than `NSEvent.addGlobalMonitorForEvents` because we
/// need key *release*, and because modifier-only bindings arrive as
/// `flagsChanged` rather than key events.
@MainActor
public final class HotkeyMonitor {
    public var binding: HotkeyBinding {
        didSet {
            guard binding != oldValue else { return }
            // A binding swap mid-press would otherwise strand us mid-recording.
            if isDown {
                isDown = false
                emit(.up(at: ProcessInfo.processInfo.systemUptime))
            }
        }
    }

    /// Called on the main actor for every press and release of the bound key.
    public var onEdge: ((HotkeyEdge) -> Void)?
    /// The chord that toggles translation, or nil to watch for none.
    public var translationHotkey: TranslationHotkey? = .controlOptionCommandT {
        didSet {
            guard translationHotkey != oldValue else { return }
            consumesTranslationSequence = false
        }
    }
    /// Called on key-down of `translationHotkey`. The event is consumed, so
    /// nothing is typed into whatever is in front.
    public var onTranslationToggle: (() -> Void)?
    private var consumesTranslationSequence = false
    public var onVoiceEdit: (() -> Void)?
    private var consumesVoiceEditSequence = false
    public var onCorrectLastDictation: (() -> Void)?
    private var consumesCorrectionSequence = false

    /// Called once when Escape is pressed. Returning `true` means an active
    /// dictation was cancelled and the complete Escape press should be kept
    /// away from the frontmost app. Returning `false` leaves Escape alone.
    public var onCancel: (() -> Bool)?

    /// `nonisolated(unsafe)` because mutations happen only on `@MainActor`,
    /// while `deinit` tears them down exclusively when no other references remain.
    private nonisolated(unsafe) var tap: CFMachPort?
    private nonisolated(unsafe) var runLoopSource: CFRunLoopSource?
    private var isDown = false
    /// If the cancelling key-down was consumed, consume its repeats and key-up
    /// too. Delivering only half a key press to another app can strand its own
    /// keyboard state or trigger an unrelated Escape action on release.
    private var consumesEscapeSequence = false

    static let escapeKeyCode: UInt16 = 53
    private static let correctionChord = TranslationHotkey(
        keyCode: 15, requiredFlags: [.maskControl, .maskAlternate, .maskCommand]
    )
    private static let voiceEditChord = TranslationHotkey(
        keyCode: 14, requiredFlags: [.maskControl, .maskAlternate, .maskCommand]
    )

    public private(set) var isRunning = false

    public init(binding: HotkeyBinding = .rightCommandKey) {
        self.binding = binding
    }

    deinit {
        Self.tearDown(tap: tap, runLoopSource: runLoopSource)
    }

    public static func inputMonitoringAuthorized() -> Bool {
        // A tap can be created but stays disabled without permission; asking
        // the HID system directly is the reliable check.
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    @discardableResult
    public static func requestInputMonitoringAccess() -> Bool {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }

    public func start() throws {
        guard !isRunning else { return }

        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue)

        let context = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            // Active so an Escape that really cancels dictation can be kept
            // from also dismissing a sheet or modal in the destination app.
            // Every hotkey event and every idle Escape is still returned.
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: hotkeyTapCallback,
            userInfo: context
        ) else {
            throw HotkeyMonitorError.tapCreationFailed
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            throw HotkeyMonitorError.tapCreationFailed
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.tap = tap
        self.runLoopSource = source
        isRunning = true
    }

    private nonisolated static func tearDown(tap: CFMachPort?, runLoopSource: CFRunLoopSource?) {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            CFRunLoopSourceInvalidate(runLoopSource)
        }
    }

    public func stop() {
        if isRunning {
            Self.tearDown(tap: tap, runLoopSource: runLoopSource)
            tap = nil
            runLoopSource = nil
            isRunning = false
        }
        resetTransientState()
    }

    /// Clears in-flight pressed/consumed key state without stopping the tap or
    /// emitting synthetic edges (used before system sleep).
    public func resetTransientState() {
        isDown = false
        consumesEscapeSequence = false
        consumesTranslationSequence = false
        consumesVoiceEditSequence = false
        consumesCorrectionSequence = false
    }

    /// Re-arms the tap after the system disables it (which it does if our main
    /// thread ever blocks long enough to time out).
    func reenable() {
        // Clear any in-flight chord consumption flags in case the matching key-up
        // arrived while the tap was disabled, so a later plain press is never swallowed.
        consumesEscapeSequence = false
        consumesTranslationSequence = false
        consumesVoiceEditSequence = false
        consumesCorrectionSequence = false
        if isDown {
            isDown = false
            emit(.up(at: ProcessInfo.processInfo.systemUptime))
        }
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    /// Takes plain scalars rather than the `CGEvent` itself: the event is not
    /// `Sendable`, and everything we need from it is read on the tap's thread.
    @discardableResult
    func handle(type: CGEventType, keyCode: UInt16, flags: UInt64, isAutorepeat: Bool) -> Bool {
        if let consumed = handleChord(
            Self.correctionChord,
            type: type,
            keyCode: keyCode,
            flags: flags,
            isAutorepeat: isAutorepeat,
            consumesSequence: &consumesCorrectionSequence,
            hasHandler: onCorrectLastDictation != nil,
            perform: { $0.onCorrectLastDictation?() }
        ) {
            return consumed
        }
        // Consume the whole E sequence, even if modifiers are released first.
        if let consumed = handleChord(
            Self.voiceEditChord,
            type: type,
            keyCode: keyCode,
            flags: flags,
            isAutorepeat: isAutorepeat,
            consumesSequence: &consumesVoiceEditSequence,
            hasHandler: onVoiceEdit != nil,
            // Accessibility selection reads must not block the event tap.
            perform: { $0.onVoiceEdit?() }
        ) {
            return consumed
        }
        if keyCode == Self.escapeKeyCode {
            switch type {
            case .keyDown:
                if isAutorepeat { return consumesEscapeSequence }
                consumesEscapeSequence = onCancel?() == true
                return consumesEscapeSequence
            case .keyUp:
                let consume = consumesEscapeSequence
                consumesEscapeSequence = false
                return consume
            default:
                return false
            }
        }

        // Checked before the dictation binding: a chord is a discrete command,
        // not something with a meaningful press duration. Consume the whole
        // key sequence (repeats and key-up, even if modifiers are released
        // first) so the "t" never reaches the foreground app.
        if let translationHotkey, let consumed = handleChord(
            translationHotkey,
            type: type,
            keyCode: keyCode,
            flags: flags,
            isAutorepeat: isAutorepeat,
            consumesSequence: &consumesTranslationSequence,
            perform: { $0.onTranslationToggle?() }
        ) {
            return consumed
        }

        // If the bound modifier was released without its own flagsChanged
        // arriving (e.g. coalesced with another modifier or dropped across
        // focus/secure-input transitions), recover as soon as any flagsChanged
        // shows the modifier bit is no longer held.
        if type == .flagsChanged, binding.isModifier, isDown, !binding.isPressed(flags: flags) {
            isDown = false
            emit(.up(at: ProcessInfo.processInfo.systemUptime))
            return false
        }

        guard keyCode == binding.keyCode else { return false }

        let now = ProcessInfo.processInfo.systemUptime

        switch type {
        case .flagsChanged:
            guard binding.isModifier else { return false }
            let pressed = binding.isPressed(flags: flags)
            guard pressed != isDown else { return false }
            isDown = pressed
            emit(pressed ? .down(at: now) : .up(at: now))

        case .keyDown:
            guard !binding.isModifier else { return false }
            // Ignore auto-repeat: a held key must read as one long press.
            guard !isAutorepeat, !isDown else { return false }
            isDown = true
            emit(.down(at: now))

        case .keyUp:
            guard !binding.isModifier, isDown else { return false }
            isDown = false
            emit(.up(at: now))

        default:
            break
        }

        // The configured dictation hotkey must always remain available to the
        // foreground app (for example Right Command in normal shortcuts).
        return false
    }

    private func handleChord(
        _ chord: TranslationHotkey,
        type: CGEventType,
        keyCode: UInt16,
        flags: UInt64,
        isAutorepeat: Bool,
        consumesSequence: inout Bool,
        hasHandler: Bool = true,
        perform: @escaping @MainActor @Sendable (HotkeyMonitor) -> Void
    ) -> Bool? {
        guard keyCode == chord.keyCode else { return nil }
        if type == .keyUp, consumesSequence {
            consumesSequence = false
            return true
        }
        if type == .keyDown {
            if isAutorepeat {
                return consumesSequence ? true : nil
            }
            // A fresh non-autorepeat press ends any stale sequence whose keyUp was dropped.
            consumesSequence = false
            if hasHandler, chord.matches(flags: flags) {
                consumesSequence = true
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    perform(self)
                }
                return true
            }
        }
        return nil
    }

    private func emit(_ edge: HotkeyEdge) {
        onEdge?(edge)
    }
}

/// C callback trampoline. Runs on the main run loop, since that is where the
/// tap's source is attached.
private func hotkeyTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()

    // Read everything off the event here; only scalars cross into the closure.
    let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
    let flags = event.flags.rawValue
    let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

    let shouldConsume = MainActor.assumeIsolated {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            monitor.reenable()
            return false
        default:
            return monitor.handle(type: type, keyCode: keyCode, flags: flags, isAutorepeat: isAutorepeat)
        }
    }

    return shouldConsume ? nil : Unmanaged.passUnretained(event)
}
