import Foundation

/// Turns settings into the backends the pipeline actually runs.
///
/// One place decides which engine and which cleanup service you get, so the
/// coordinator never has to know a provider exists.
@MainActor
public enum ProviderFactory {
    /// Session token for `CloudTranscriptionEngine` and `CloudCleanupService`.
    ///
    /// Held here rather than in settings because it must never be persisted:
    /// settings write through to `UserDefaults`, and this authenticates every
    /// proxied call to our own server for as long as it's in memory.
    public static var cloudSessionToken: String?

    private static var trimmedCloudSessionToken: String? {
        guard let token = cloudSessionToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            return nil
        }
        return token
    }

    public static func makeEditor(_ settings: PlainsaySettings) throws -> any TextEditing {
        let provider = settings.cleanupProvider
        guard provider != .plainsay else { throw VoiceEditError.cloudUnsupported }
        let key = settings.apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        // OpenAI-compatible local servers commonly have no authentication.
        guard !key.isEmpty || provider == .custom else { throw CleanupError.missingAPIKey }
        if provider.usesOpenAIDialect {
            return OpenAICompatibleCleanupService(baseURL: settings.resolvedCleanupBaseURL,
                apiKey: key.isEmpty ? "local" : key, model: settings.resolvedCleanupModel, timeout: 30)
        }
        if provider == .anthropic {
            return AnthropicCleanupService(apiKey: key, model: settings.resolvedCleanupModel, timeout: 30)
        }
        return GeminiCleanupService(apiKey: key, model: settings.resolvedCleanupModel, timeout: 30)
    }

    public static func makeCleaner(_ settings: PlainsaySettings) -> any TextCleaning {
        // One rule with the profile editor and the HUD chip (PolishingReadiness):
        // off, a missing key or no live subscription all mean no cleanup.
        // Polishing via Plainsay itself is independent of which transcription
        // source is active — someone dictating entirely on-device can still
        // pick this as their editing provider.
        let provider = settings.cleanupProvider
        let key = settings.cleanupEnabled && provider != .plainsay
            ? settings.apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let token = trimmedCloudSessionToken
        let readiness = polishingReadiness(cleanupEnabled: settings.cleanupEnabled, provider: provider,
                                           hasKey: !key.isEmpty, cloudSessionToken: token)
        guard readiness.runs else { return NoCleanup() }

        if provider == .plainsay, let token {
            return CloudCleanupService(baseURL: PlainsayCloudClient.defaultBaseURL, sessionToken: token)
        }

        if provider.usesOpenAIDialect {
            return OpenAICompatibleCleanupService(
                baseURL: settings.resolvedCleanupBaseURL,
                apiKey: key,
                model: settings.resolvedCleanupModel
            )
        }

        if provider == .anthropic {
            return AnthropicCleanupService(
                apiKey: key,
                model: settings.resolvedCleanupModel
            )
        }

        return GeminiCleanupService(
            apiKey: key,
            model: settings.resolvedCleanupModel
        )
    }

    public static func makeEngine(
        _ settings: PlainsaySettings,
        cloudUnavailableReason: String? = nil,
        onState: @escaping @Sendable (SpeechModelLoadState) -> Void
    ) -> any TranscriptionEngine {
        switch settings.transcriptionSource {
        case .onDevice:
            return makeOnDeviceEngine(settings, onState: onState)

        case .cloud:
            guard let token = trimmedCloudSessionToken else {
                // Signed out, unsubscribed, or the key fetch failed. Say so
                // rather than silently transcribing on-device: the user picked
                // Cloud, and quietly doing something else hides a billing
                // problem behind working dictation.
                let message = cloudUnavailableReason ?? Localization.coreString(
                    "cloud.signInRequired", fallback: "Sign in to Plainsay Cloud in Settings › Speech."
                )
                onState(.failed(message))
                return UnavailableTranscriptionEngine(message: message)
            }
            onState(.ready)
            // Proxied through Plainsay's own server, not deAPI directly — see
            // CloudTranscriptionEngine for why.
            return CloudTranscriptionEngine(
                baseURL: PlainsayCloudClient.defaultBaseURL,
                sessionToken: token,
                language: settings.singleSpokenLanguage
            )

        case .remote:
            let provider = settings.asrProvider
            let key = settings.apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else {
                // Falling back silently would be worse: dictation would keep
                // working while quietly ignoring the setting you chose.
                let message = Localization.coreFormat(
                    "engine.noApiKeyFor", fallback: "No API key for %@", provider.displayName
                )
                onState(.failed(message))
                return UnavailableTranscriptionEngine(message: message)
            }
            // Remote needs no loading, so report ready immediately or the
            // hotkey would refuse to record.
            onState(.ready)
            return RemoteWhisperEngine(
                baseURL: settings.resolvedASRBaseURL,
                apiKey: key,
                model: settings.resolvedASRModel,
                language: settings.singleSpokenLanguage,
                uploadFormat: provider.uploadFormat
            )
        }
    }

    public static func makeOnDeviceEngine(
        _ settings: PlainsaySettings,
        modelCache: URL? = nil,
        onState: @escaping @Sendable (SpeechModelLoadState) -> Void
    ) -> any TranscriptionEngine {
        switch settings.model {
        case .parakeetUltra, .parakeetTDT06BV3:
            ParakeetEngine(
                model: settings.model == .parakeetUltra ? .ultra : .v3,
                language: settings.singleSpokenLanguage,
                spokenLanguages: settings.spokenLanguages,
                modelCache: modelCache,
                onStateChange: onState
            )
        case .cohereTranscribe2Nano, .cohereTranscribe2:
            CohereEngine(
                model: settings.model == .cohereTranscribe2Nano ? .transcribe2Nano : .transcribe2,
                language: settings.singleSpokenLanguage,
                spokenLanguages: settings.spokenLanguages,
                modelCache: modelCache,
                onStateChange: onState
            )
        default:
            WhisperKitEngine(
                model: settings.model,
                spokenLanguages: settings.spokenLanguages,
                modelCache: modelCache,
                onStateChange: onState
            )
        }
    }
}

private struct UnavailableTranscriptionEngine: TranscriptionEngine {
    let message: String

    func prepare() async throws {
        throw TranscriptionError.failed(message)
    }

    func transcribe(samples: [Float], prompt: String?) async throws -> String {
        throw TranscriptionError.failed(message)
    }
}
