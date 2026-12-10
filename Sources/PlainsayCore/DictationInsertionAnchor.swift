import AppKit
import ApplicationServices

/// Exact before/after matching identifies a paste without searching for similar
/// text elsewhere in the document. Unsupported editors simply get Copy instead.
@MainActor
public final class DictationInsertionAnchor: DictationReplacementTarget {
    public let replacedText: String
    private let app: NSRunningApplication
    private let element: AXUIElement
    private let window: AXUIElement
    private var range: NSRange
    private var document: String
    private var usable = true
    private var updatedAt = Date()
    private var confirmed = false

    private init(app: NSRunningApplication, element: AXUIElement, window: AXUIElement, range: NSRange, document: String) {
        self.app = app
        self.element = element
        self.window = window
        self.range = range
        self.document = document
        self.replacedText = (document as NSString).substring(with: range)
    }

    public static func capture() -> DictationInsertionAnchor? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard let element = axElement(axApp, kAXFocusedUIElementAttribute),
              let window = axElement(axApp, kAXFocusedWindowAttribute),
              value(element, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole as String,
              let document = value(element, kAXValueAttribute) as? String, document.utf16.count <= 200_000,
              let range = selectedRange(element), checkedRange(range, in: document) != nil else { return nil }
        return DictationInsertionAnchor(app: app, element: element, window: window, range: range, document: document)
    }

    public func confirmInsertion(_ text: String) -> Bool {
        guard !confirmed, usable, focusMatches(),
              let expected = Self.replacing(document, range: range, with: text),
              Self.sameDocument(Self.value(element, kAXValueAttribute) as? String, expected: expected) else { usable = false; return false }
        document = expected
        range.length = text.utf16.count
        confirmed = true
        return true
    }

    /// Waits briefly for the target app to process a synthetic ⌘V before
    /// declaring the anchor unverified.
    ///
    /// When `keepOnClipboard` is enabled (or paste certainty is unconfirmed),
    /// `PasteboardTextInserter` skips its clipboard-restore sleep and returns
    /// immediately after posting ⌘V. Checking `kAXValueAttribute` synchronously
    /// then races the target app's event loop and breaks in-place correction
    /// even in native editors. When the clipboard-restore sleep already ran,
    /// the first check succeeds with zero added delay.
    public func confirmInsertionAfterPaste(
        _ text: String,
        maxAttempts: Int = 5,
        retryDelay: Duration = .milliseconds(50)
    ) async -> Bool {
        guard !confirmed, usable,
              let expected = Self.replacing(document, range: range, with: text) else {
            usable = false
            return false
        }
        let matched = await Self.awaitInsertionMatch(
            expected: expected,
            maxAttempts: maxAttempts,
            retryDelay: retryDelay,
            focusMatches: { self.focusMatches() },
            readValue: { Self.value(self.element, kAXValueAttribute) as? String },
            sleep: { try? await Task.sleep(for: $0) }
        )
        guard matched else {
            usable = false
            return false
        }
        document = expected
        range.length = text.utf16.count
        confirmed = true
        return true
    }

    static func awaitInsertionMatch(
        expected: String,
        maxAttempts: Int,
        retryDelay: Duration,
        focusMatches: @MainActor () -> Bool,
        readValue: @MainActor () -> String?,
        sleep: @MainActor (Duration) async -> Void
    ) async -> Bool {
        let attempts = max(1, maxAttempts)
        for attempt in 0..<attempts {
            guard focusMatches() else { return false }
            if sameDocument(readValue(), expected: expected) { return true }
            if attempt + 1 < attempts {
                await sleep(retryDelay)
            }
        }
        return false
    }

    public func replace(with text: String) async throws {
        guard usable, confirmed, Date().timeIntervalSince(updatedAt) <= 300, !app.isTerminated else {
            throw DictationCorrectionError.stale
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            _ = app.activate(options: [])
            try await Task.sleep(for: .milliseconds(200))
        }
        try Task.checkCancellation()
        guard focusMatches(), Self.sameDocument(Self.value(element, kAXValueAttribute) as? String, expected: document),
              let expected = Self.replacing(document, range: range, with: text) else {
            usable = false
            throw DictationCorrectionError.stale
        }
        var rangeSettable = DarwinBoolean(false), textSettable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &rangeSettable) == .success,
              AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &textSettable) == .success,
              rangeSettable.boolValue, textSettable.boolValue else { throw VoiceEditError.replacementUnsupported }
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let axRange = AXValueCreate(.cfRange, &cfRange) else { throw DictationCorrectionError.stale }
        // A failed or unconfirmed write must never be retried against the old anchor.
        usable = false
        guard AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axRange) == .success,
              Self.selectedRange(element) == range,
              Self.sameDocument(Self.value(element, kAXValueAttribute) as? String, expected: document),
              AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success else {
            throw VoiceEditError.replacementUnsupported
        }
        try await Task.sleep(for: .milliseconds(100))
        guard Self.sameDocument(Self.value(element, kAXValueAttribute) as? String, expected: expected) else { throw DictationCorrectionError.unverified }
        document = expected
        range.length = text.utf16.count
        updatedAt = Date()
        usable = true
    }

    /// AX ranges refer to UTF-16 offsets. Canonically equivalent strings can
    /// assign those offsets to different text.
    private static func sameDocument(_ actual: String?, expected: String) -> Bool {
        guard let actual else { return false }
        return actual.utf16.elementsEqual(expected.utf16)
    }

    static func replacing(_ document: String, range: NSRange, with text: String) -> String? {
        guard let swiftRange = checkedRange(range, in: document) else { return nil }
        return document.replacingCharacters(in: swiftRange, with: text)
    }

    private static func checkedRange(_ range: NSRange, in document: String) -> Range<String.Index>? {
        let utf16Count = document.utf16.count
        guard range.location >= 0, range.length >= 0,
              range.location <= utf16Count, range.length <= utf16Count - range.location,
              let converted = Range(range, in: document), NSRange(converted, in: document) == range,
              (converted.lowerBound == document.endIndex || document.indices.contains(converted.lowerBound)),
              (converted.upperBound == document.endIndex || document.indices.contains(converted.upperBound)) else { return nil }
        return converted
    }

    private func focusMatches() -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return false }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        guard let focused = Self.axElement(axApp, kAXFocusedUIElementAttribute), CFEqual(element, focused),
              let focusedWindow = Self.axElement(axApp, kAXFocusedWindowAttribute), CFEqual(window, focusedWindow) else { return false }
        return true
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var output: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &output) == .success else { return nil }
        return output
    }

    private static func axElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let result = value(element, attribute), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        let ax = result as! AXUIElement
        return ax
    }

    private static func selectedRange(_ element: AXUIElement) -> NSRange? {
        guard let result = value(element, kAXSelectedTextRangeAttribute), CFGetTypeID(result) == AXValueGetTypeID() else { return nil }
        let ax = result as! AXValue
        guard AXValueGetType(ax) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(ax, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }
}
