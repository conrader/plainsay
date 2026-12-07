import Foundation

// Moved verbatim out of DictationCoordinator.swift to keep that file from
// growing (oneshot/R1 line budget). Behaviour unchanged; only `private` became
// internal so the main file can still call it.
extension DictationCoordinator {
    /// What to say when someone presses the hotkey before the model is up.
    var modelStatusMessage: String {
        switch modelState {
        case .idle:
            Localization.coreString("coordinator.modelStatus.starting", fallback: "Starting the speech model…")
        case .downloading:
            Localization.coreFormat(
                "coordinator.modelStatus.downloading",
                fallback: "Downloading the speech model (%@). This happens once.",
                settings.model.approximateSize
            )
        case .loading:
            // The Neural Engine compile runs once per model and takes minutes.
            // Quitting restarts it from scratch, so say not to.
            Localization.coreString(
                "coordinator.modelStatus.preparing",
                fallback: "Preparing the speech model for the Neural Engine. This takes a few minutes the first time — leave Plainsay running."
            )
        case .ready:
            Localization.coreString("coordinator.modelStatus.ready", fallback: "Ready")
        case .failed(let message):
            Localization.coreFormat(
                "coordinator.modelStatus.failed", fallback: "Speech model failed to load: %@", message
            )
        }
    }

    /// The single technical answer to "will the hotkey work right now?" Setup
    /// completion is deliberately not part of this: after the user confirms a
    /// speech choice, the pipeline may already be usable while the assistant is
    /// still open on its final page.
    public var isReadyForDictation: Bool {
        guard modelState == .ready, Permissions.allGranted, hotkeyErrorMessage == nil else { return false }
        if case .error = phase { return false }
        return true
    }
}

/// Truthful summary of the final onboarding step so the Ready screen never
/// claims "Plainsay is getting ready" while waiting on missing permissions or
/// a failed model load.
public enum SetupReadinessState: Equatable, Sendable {
    case ready
    case preparing
    case missingPermissions([Permission])
    case needsAttention

    public static func resolve(
        modelState: SpeechModelLoadState,
        phase: DictationCoordinator.Phase,
        missingPermissions: [Permission],
        hotkeyErrorMessage: String? = nil
    ) -> SetupReadinessState {
        if case .error = phase { return .needsAttention }
        if case .failed = modelState { return .needsAttention }
        if hotkeyErrorMessage != nil { return .needsAttention }
        if modelState == .ready {
            return missingPermissions.isEmpty ? .ready : .missingPermissions(missingPermissions)
        }
        return .preparing
    }
}
