import FluidAudio
import Foundation

public struct CachedOnDeviceModel: Equatable, Identifiable, Sendable {
    public var id: OnDeviceModel { model }
    public let model: OnDeviceModel
    public let directory: URL
    public let sizeBytes: Int64

    public init(model: OnDeviceModel, directory: URL, sizeBytes: Int64) {
        self.model = model
        self.directory = directory
        self.sizeBytes = sizeBytes
    }
}

public enum OnDeviceModelStorageError: Error, Equatable, LocalizedError, Sendable {
    case cannotRemoveActiveModel(OnDeviceModel)
    case unsafeRemovalPath(String)

    public var errorDescription: String? {
        switch self {
        case .cannotRemoveActiveModel(let model):
            Localization.coreFormat(
                "storage.error.cannotRemoveActiveModel",
                fallback: "Cannot remove %@ while it is currently selected.",
                model.displayName
            )
        case .unsafeRemovalPath(let path):
            Localization.coreFormat(
                "storage.error.unsafeRemovalPath",
                fallback: "Refused to remove unexpected model cache path: %@",
                path
            )
        }
    }
}

public enum OnDeviceModelStorage {
    private static let whisperKitRepoSubpath = "huggingface/models/argmaxinc/whisperkit-coreml"

    /// Default on-disk cache directory for each on-device speech model.
    public static func defaultDirectory(
        for model: OnDeviceModel,
        fileManager: FileManager = .default
    ) -> URL? {
        switch model {
        case .parakeetUltra:
            return AsrModels.defaultCacheDirectory(for: .ultra)
        case .parakeetTDT06BV3:
            return AsrModels.defaultCacheDirectory(for: .v3)
        case .cohereTranscribe2Nano:
            return MLModelConfigurationUtils.defaultModelsDirectory(for: CohereAsrConfig.Model.transcribe2Nano.repo)
        case .cohereTranscribe2:
            return MLModelConfigurationUtils.defaultModelsDirectory(for: CohereAsrConfig.Model.transcribe2.repo)
        case .baseEN, .smallEN, .distilLargeV3Turbo, .largeV3Turbo:
            guard let modelID = model.whisperKitModelID,
                  let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            else {
                return nil
            }
            return documents
                .appending(path: whisperKitRepoSubpath, directoryHint: .isDirectory)
                .appending(path: modelID, directoryHint: .isDirectory)
        }
    }

    public static func expectedDirectoryName(for model: OnDeviceModel) -> String {
        switch model {
        case .parakeetUltra:
            AsrModels.defaultCacheDirectory(for: .ultra).lastPathComponent
        case .parakeetTDT06BV3:
            AsrModels.defaultCacheDirectory(for: .v3).lastPathComponent
        case .cohereTranscribe2Nano:
            MLModelConfigurationUtils.defaultModelsDirectory(for: CohereAsrConfig.Model.transcribe2Nano.repo)
                .lastPathComponent
        case .cohereTranscribe2:
            MLModelConfigurationUtils.defaultModelsDirectory(for: CohereAsrConfig.Model.transcribe2.repo)
                .lastPathComponent
        case .baseEN, .smallEN, .distilLargeV3Turbo, .largeV3Turbo:
            model.rawValue
        }
    }

    public static func scanCachedModels(
        models: [OnDeviceModel] = OnDeviceModel.allCases,
        fileManager: FileManager = .default,
        directoryResolver: ((OnDeviceModel) -> URL?)? = nil
    ) -> [CachedOnDeviceModel] {
        let requested = Set(models)
        let orderedModels = OnDeviceModel.allCases.filter { requested.contains($0) }
        var results: [CachedOnDeviceModel] = []

        for model in orderedModels {
            guard let directory = resolveDirectory(
                for: model,
                fileManager: fileManager,
                directoryResolver: directoryResolver
            ) else {
                continue
            }

            guard let sizeBytes = directorySizeBytes(at: directory, fileManager: fileManager),
                  sizeBytes > 0
            else {
                continue
            }

            results.append(CachedOnDeviceModel(model: model, directory: directory, sizeBytes: sizeBytes))
        }

        return results
    }

    public static func removeCachedModel(
        _ model: OnDeviceModel,
        activeModel: OnDeviceModel?,
        fileManager: FileManager = .default,
        directoryResolver: ((OnDeviceModel) -> URL?)? = nil
    ) throws {
        guard model != activeModel else {
            throw OnDeviceModelStorageError.cannotRemoveActiveModel(model)
        }

        guard let rawDirectory = resolveDirectory(
            for: model,
            fileManager: fileManager,
            directoryResolver: directoryResolver
        ) else {
            throw OnDeviceModelStorageError.unsafeRemovalPath("")
        }

        let directory = rawDirectory.standardizedFileURL
        let expectedName = expectedDirectoryName(for: model)
        guard directory.isFileURL,
              directory.path != "/",
              directory.pathComponents.count > 1,
              directory.lastPathComponent == expectedName
        else {
            throw OnDeviceModelStorageError.unsafeRemovalPath(directory.path)
        }

        guard let attributes = try? fileManager.attributesOfItem(atPath: directory.path) else {
            // Directory does not exist: succeed idempotently.
            return
        }

        let fileType = attributes[.type] as? FileAttributeType
        guard fileType == .typeDirectory else {
            // Refuses symlinks (including broken symlinks) and regular files.
            throw OnDeviceModelStorageError.unsafeRemovalPath(directory.path)
        }

        try fileManager.removeItem(at: directory)
    }

    private static func resolveDirectory(
        for model: OnDeviceModel,
        fileManager: FileManager,
        directoryResolver: ((OnDeviceModel) -> URL?)?
    ) -> URL? {
        if let directoryResolver {
            return directoryResolver(model)
        }
        return defaultDirectory(for: model, fileManager: fileManager)
    }

    private static func directorySizeBytes(at directory: URL, fileManager: FileManager) -> Int64? {
        let standardized = directory.standardizedFileURL
        guard let attributes = try? fileManager.attributesOfItem(atPath: standardized.path),
              (attributes[.type] as? FileAttributeType) == .typeDirectory
        else {
            return nil
        }

        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = fileManager.enumerator(
            at: standardized,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: nil
        ) else {
            return nil
        }

        var total: Int64 = 0
        for case let itemURL as URL in enumerator {
            guard let values = try? itemURL.resourceValues(forKeys: Set(keys)) else {
                continue
            }
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            if values.isRegularFile == true, let fileSize = values.fileSize {
                total += Int64(fileSize)
            }
        }

        return total
    }
}
