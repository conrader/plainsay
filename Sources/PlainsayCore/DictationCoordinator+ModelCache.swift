import Foundation

extension DictationCoordinator {
    public var isRemovingCachedModel: Bool { cacheRemoval != nil }

    public var activeOnDeviceModel: OnDeviceModel? {
        settings.transcriptionSource == .onDevice ? settings.model : nil
    }

    private func isUnused(_ model: OnDeviceModel) -> Bool {
        model != activeOnDeviceModel && model != residentModel && modelReloadTask == nil && !phase.isBusy
    }

    public func canRemoveCachedModel(_ model: OnDeviceModel) -> Bool {
        !isRemovingCachedModel && isUnused(model)
    }

    public func removeCachedModel(_ model: OnDeviceModel) async throws {
        try await removeUnusedCachedModels([model])
    }

    public func removeUnusedCachedModels(_ models: [OnDeviceModel]) async throws {
        try await removeUnusedCachedModels(models) { model, active in
            try OnDeviceModelStorage.removeCachedModel(model, activeModel: active)
        }
    }

    func removeCachedModel(
        _ model: OnDeviceModel,
        remove: @escaping @Sendable (OnDeviceModel, OnDeviceModel?) async throws -> Void
    ) async throws {
        try await removeUnusedCachedModels([model], remove: remove)
    }

    // Reserve the entire batch before yielding. A queued reload waits for this
    // task, and a change of selection can still protect a later item.
    func removeUnusedCachedModels(
        _ models: [OnDeviceModel],
        remove: @escaping @Sendable (OnDeviceModel, OnDeviceModel?) async throws -> Void
    ) async throws {
        var seen = Set<OnDeviceModel>()
        let candidates = models.filter { canRemoveCachedModel($0) && seen.insert($0).inserted }
        guard !candidates.isEmpty else { return }
        let removal = Task { @MainActor in
            for model in candidates {
                guard isUnused(model) else { continue }
                let active = activeOnDeviceModel
                try await Task.detached(priority: .utility) { try await remove(model, active) }.value
            }
        }
        cacheRemoval = removal
        defer {
            cacheRemoval = nil
            cacheRemovalRevision &+= 1
        }
        try await removal.value
    }

    struct LocalReload: Equatable {
        let model: OnDeviceModel
        let languages: [String]
        let needsCloud: Bool
    }

    var requestedLocalReload: LocalReload? {
        guard (usesInjectedEngine ? injectedSource : settings.transcriptionSource) == .onDevice else { return nil }
        return LocalReload(model: settings.model, languages: settings.spokenLanguages, needsCloud: needsCloudAccount)
    }

    public func reloadModel() async {
        if let requested = requestedLocalReload, requested == localReload {
            await waitForLatestReload()
            return
        }
        // A model/language change can arrive while Core ML is still preparing
        // the previous choice. Keep that attempt's watchdog visible until its
        // cancellation really unwinds, otherwise Settings can fall back to an
        // untimed "Starting…" state indefinitely.
        await queueModelReload(preserveProgressWhileCancelling: modelLoadTiming != nil)
    }

    /// User-initiated retry keeps the stalled timer and its recovery controls
    /// visible until the old network operation has actually stopped. If that
    /// cancellation itself hangs, the watchdog can still escalate to restart.
    public func retryModel() async {
        await queueModelReload(preserveProgressWhileCancelling: true)
    }

    func waitForLatestReload() async {
        // A caller such as `start()` must not continue into crash recovery just
        // because its own generation was superseded. Follow the queue until the
        // latest requested model has either become ready or failed.
        while let reload = modelReloadTask {
            await reload.value
        }
    }
}
