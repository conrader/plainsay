import PlainsayCore
import SwiftUI

struct OnDeviceModelSettingsSection: View {
    @Bindable var settings: PlainsaySettings
    let coordinator: DictationCoordinator
    let onRestart: () -> Void

    var body: some View {
        Section("On-device model") {
            Picker("Model", selection: $settings.model) {
                ForEach(OnDeviceModel.allCases, id: \.self) { model in
                    Text(model.displayName).tag(model)
                        .disabled(!model.isSupportedOnCurrentHardware)
                }
            }
            ModelLoadStatusView(
                state: coordinator.modelState,
                timing: coordinator.modelLoadTiming,
                totalSize: settings.model.approximateSize,
                onRetry: { Task { await coordinator.retryModel() } },
                onRestart: onRestart
            )
            Text(modelDownloadNote)
                .font(.callout)
                .foregroundStyle(.secondary)

            if let modelLanguageWarning {
                Label(modelLanguageWarning, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let modelCoverageNote {
                Text(modelCoverageNote)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// What a first run actually costs, said before it starts rather than
    /// discovered by waiting. The preparation sentence only appears for a
    /// model whose preparation has been timed — see
    /// `OnDeviceModel.approximatePreparationTime` (conrader/plainsay#46).
    private var modelDownloadNote: String {
        guard let preparation = settings.model.approximatePreparationTime else {
            return Localization.appFormat(
                "settings.modelDownloadNote", fallback: "%@ download, then it runs entirely on this Mac.",
                settings.model.approximateSize
            )
        }
        return Localization.appFormat(
            "settings.modelDownloadNoteWithPreparation",
            fallback: "%@ download, then a one-time preparation for this Mac — %@. After that it runs entirely on this Mac.",
            settings.model.approximateSize,
            preparation
        )
    }

    private var modelLanguageWarning: String? {
        let unsupported = settings.model.unsupportedSpokenLanguages(in: settings.spokenLanguages)
        guard !unsupported.isEmpty else { return nil }

        let locale = Locale(identifier: Localization.resolvedCode(override: settings.interfaceLanguage))
        let formatter = ListFormatter()
        formatter.locale = locale
        let names = unsupported.map { locale.localizedString(forLanguageCode: $0) ?? $0 }
        let languages = formatter.string(from: names) ?? names.joined(separator: ", ")
        let recommendation = OnDeviceModel.recommended(for: settings.spokenLanguages)
        let modelName = recommendation == .parakeetUltra ? "Parakeet Ultra" : "Whisper Large v3 Turbo"
        return Localization.appFormat(
            "settings.modelCoverage.unsupportedLanguages",
            fallback: "This model does not support %@. Try %@.",
            languages,
            modelName
        )
    }

    private var modelCoverageNote: String? {
        switch settings.model {
        case .parakeetUltra:
            Localization.appString(
                "settings.modelCoverage.parakeetUltra",
                fallback: "Default for 25 European languages on Apple silicon. CC BY 4.0."
            )
        case .parakeetTDT06BV3:
            Localization.appString(
                "settings.modelCoverage.parakeetV3", fallback: "Supports 25 European languages. CC BY 4.0."
            )
        case .cohereTranscribe2Nano:
            Localization.appString(
                "settings.modelCoverage.cohereNano", fallback: "Faster Cohere model with 14 supported languages. Apache 2.0."
            )
        case .cohereTranscribe2:
            Localization.appString(
                "settings.modelCoverage.cohereFull", fallback: "Higher-accuracy Cohere model with 14 supported languages. Apache 2.0."
            )
        default:
            nil
        }
    }
}
