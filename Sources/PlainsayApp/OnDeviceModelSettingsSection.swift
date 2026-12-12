import PlainsayCore
import SwiftUI

@MainActor
@Observable
final class ModelCacheListing {
    private(set) var models: [CachedOnDeviceModel] = []
    private var generation = 0
    private(set) var removalError: String?
    private var removalGeneration = 0

    func showsSeparateSection(for source: TranscriptionSource) -> Bool {
        source != .onDevice && !models.isEmpty
    }

    func bulkRemovalCandidates(coordinator: DictationCoordinator) -> [OnDeviceModel]? {
        let removable = models.map(\.model).filter { coordinator.canRemoveCachedModel($0) }
        return removable.count >= 2 ? removable : nil
    }

    func clearRemovalError() {
        removalGeneration &+= 1
        removalError = nil
    }

    func remove(_ operation: () async throws -> Void) async {
        clearRemovalError()
        let request = removalGeneration
        do {
            try await operation()
        } catch {
            guard request == removalGeneration else { return }
            removalError = error.localizedDescription
        }
    }

    func refresh(scan: @Sendable () async -> [CachedOnDeviceModel] = {
        await Task.detached(priority: .utility) { OnDeviceModelStorage.scanCachedModels() }.value
    }) async {
        generation &+= 1
        let request = generation
        let result = await scan()
        guard request == generation, !Task.isCancelled else { return }
        models = result
    }
}

struct OnDeviceModelSettingsSection: View {
    @Bindable var settings: PlainsaySettings
    let coordinator: DictationCoordinator
    let onRestart: () -> Void
    let listing: ModelCacheListing

    var body: some View {
        Section("On-device model") {
            Picker("Model", selection: Binding(
                get: { settings.model },
                set: { model in
                    guard model != settings.model, !coordinator.isRemovingCachedModel else { return }
                    settings.model = model
                    Task { await coordinator.reloadModel() }
                }
            )) {
                ForEach(OnDeviceModel.allCases, id: \.self) { model in
                    Text(model.displayName).tag(model)
                        .disabled(!model.isSupportedOnCurrentHardware)
                }
            }
            .disabled(coordinator.isRemovingCachedModel)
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

            if !listing.models.isEmpty {
                Divider()
                DownloadedModelsStorageView(settings: settings, coordinator: coordinator, listing: listing)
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
        OnDeviceModelCoveragePresentation.unsupportedLanguagesWarning(
            for: settings.model,
            spokenLanguages: settings.spokenLanguages,
            interfaceLanguage: settings.interfaceLanguage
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

struct DownloadedModelsStorageView: View {
    let settings: PlainsaySettings
    let coordinator: DictationCoordinator
    let listing: ModelCacheListing

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(Localization.appString("settings.downloadedModels.title", fallback: "Downloaded models"))
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(
                    Localization.appFormat(
                        "settings.downloadedModels.total",
                        fallback: "%@ total",
                        Self.formattedByteCount(totalCachedBytes)
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                if let models = listing.bulkRemovalCandidates(coordinator: coordinator) {
                    Button(Localization.appString("settings.downloadedModels.removeUnused", fallback: "Remove unused")) {
                        remove(models)
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundStyle(.red)
                }
            }

            ForEach(listing.models) { cached in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(cached.model.displayName)
                        .font(.callout)
                    Spacer()
                    Text(Self.formattedByteCount(cached.sizeBytes))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if cached.model == coordinator.activeOnDeviceModel {
                        Text(Localization.appString("settings.downloadedModels.inUse", fallback: "In use"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Button(Localization.appString("settings.downloadedModels.remove", fallback: "Remove")) {
                            remove([cached.model])
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                        .disabled(!coordinator.canRemoveCachedModel(cached.model))
                    }
                }
            }

            if let removalError = listing.removalError {
                Label(removalError, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
        .padding(.top, 4)
    }

    private var totalCachedBytes: Int64 {
        listing.models.reduce(0) { $0 + $1.sizeBytes }
    }

    private static func formattedByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func remove(_ models: [OnDeviceModel]) {
        let source = settings.transcriptionSource
        let selected = settings.model
        Task {
            guard source == settings.transcriptionSource, selected == settings.model else { return }
            await listing.remove { try await coordinator.removeUnusedCachedModels(models) }
        }
    }
}

enum OnDeviceModelCoveragePresentation {
    static func unsupportedLanguagesWarning(
        for model: OnDeviceModel,
        spokenLanguages: [String],
        interfaceLanguage: String?
    ) -> String? {
        let unsupported = model.unsupportedSpokenLanguages(in: spokenLanguages)
        guard !unsupported.isEmpty else { return nil }

        let locale = Locale(identifier: Localization.resolvedCode(override: interfaceLanguage))
        let formatter = ListFormatter()
        formatter.locale = locale
        let names = unsupported.map { locale.localizedString(forLanguageCode: $0) ?? $0 }
        let languages = formatter.string(from: names) ?? names.joined(separator: ", ")
        let recommendation = OnDeviceModel.recommended(for: spokenLanguages)
        let modelName = recommendation.displayName
        return Localization.appFormat(
            "settings.modelCoverage.unsupportedLanguages",
            fallback: "This model does not support %@. Try %@.",
            languages,
            modelName
        )
    }
}
