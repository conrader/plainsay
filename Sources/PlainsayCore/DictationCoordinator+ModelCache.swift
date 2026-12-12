import Foundation

extension DictationCoordinator {
    public var isRemovingCachedModel: Bool { cacheRemoval != nil }

    public func canRemoveCachedModel(_ model: OnDeviceModel) -> Bool {
        settings.transcriptionSource == .onDevice && model != settings.model &&
            model != residentModel && modelReloadTask == nil && !phase.isBusy && !isRemovingCachedModel
    }

    public func removeCachedModel(_ model: OnDeviceModel) async throws {
        try await removeCachedModel(model) { model, selected in
            try OnDeviceModelStorage.removeCachedModel(model, activeModel: selected)
        }
    }

    // Reserve the cache on the main actor before dispatching filesystem work.
    // Even a reload initiated outside Settings must wait for deletion to finish.
    func removeCachedModel(
        _ model: OnDeviceModel,
        remove: @escaping @Sendable (OnDeviceModel, OnDeviceModel) async throws -> Void
    ) async throws {
        guard canRemoveCachedModel(model) else { return }
        let selected = settings.model
        let removal = Task.detached(priority: .utility) { try await remove(model, selected) }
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
