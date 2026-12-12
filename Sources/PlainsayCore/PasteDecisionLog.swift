import Foundation

/// The one line per dictation that says whether it was pasted, and why.
///
/// Written at default level so it is still in the unified log when someone
/// reports "it did not paste" hours later; info and debug lines are gone by
/// then. Takes no dictated text, so it cannot leak any:
/// `log show --predicate 'subsystem == "com.plainsay.dictation" AND category == "insertion"'`.
enum PasteDecisionLog {
    static func message(
        outcome: TextInsertionOutcome,
        report: PasteTargetReport?,
        targetBundleIdentifier: String?,
        frontmostBundleIdentifier: String?,
        keepOnClipboardSetting: Bool,
        // A private dictation's log line names no app. Redacted here rather
        // than by the caller passing nil, because the frontmost identifier
        // also arrives inside `report`.
        redactsBundleIdentifiers: Bool = false
    ) -> String {
        let decision: String
        let reason: String
        // Whether the dictation is still on the clipboard afterwards, rather
        // than the contents from before it.
        let clipboardKept: Bool
        switch outcome {
        case .inserted:
            decision = "paste"
            reason = report?.reason ?? "noTarget"
            clipboardKept = keepOnClipboardSetting
        case .insertedUnconfirmed:
            decision = "paste"
            reason = report?.reason ?? "noTarget"
            clipboardKept = true
        case .noFocusedElement:
            decision = "keepOnClipboard"
            reason = "nothingFocused"
            clipboardKept = true
        case .interrupted(let kept):
            decision = "interrupted"
            reason = kept ? "cancelled" : "clipboardChanged"
            clipboardKept = kept
        case .targetUnavailable(let loss):
            decision = "keepOnClipboard"
            reason = loss.rawValue
            clipboardKept = true
        }
        let frontmost = redactsBundleIdentifiers
            ? "redacted" : report?.frontmostBundleIdentifier ?? frontmostBundleIdentifier
        let target = redactsBundleIdentifiers ? "redacted" : targetBundleIdentifier
        return "paste decision=\(decision) reason=\(reason)"
            + " target=\(target ?? "none")"
            + " reactivationAttempted=\(report?.reactivationAttempted ?? false)"
            + " frontmost=\(frontmost ?? "unknown")"
            + " clipboardKept=\(clipboardKept)"
    }

    /// An app profile's "Copy only": no paste was attempted, by design. Takes
    /// no profile name; the target is nil when it must be redacted.
    static func copyOnlyMessage(targetBundleIdentifier: String?) -> String {
        "paste decision=keepOnClipboard reason=profile output=copy-only"
            + " target=\(targetBundleIdentifier ?? "redacted")"
            + " reactivationAttempted=false clipboardKept=true"
    }
}
