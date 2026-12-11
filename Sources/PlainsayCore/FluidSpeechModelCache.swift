import FluidAudio
import Foundation

enum FluidSpeechModelCache {
    private static let installPinnedRevisions: Void = {
        var revisions = ModelRegistry.revisionOverrides
        let repositories: [(OnDeviceModel, Repo)] = [
            (.parakeetUltra, .parakeetUltra),
            (.cohereTranscribe2Nano, .cohereTranscribe2NanoCoreml),
            (.cohereTranscribe2, .cohereTranscribe2Coreml),
        ]
        for (model, repo) in repositories {
            revisions[repo.remotePath] = ModelIntegrity.pinnedRevision(for: model.rawValue)
        }
        ModelRegistry.revisionOverrides = revisions
    }()

    static func configureRegistry() {
        _ = installPinnedRevisions
    }

    static func downloadIfNeeded(
        model: OnDeviceModel,
        repo: Repo,
        directory: URL,
        progressHandler: @escaping ProgressHandler
    ) async throws {
        let pins = ModelIntegrity.pinnedPaths(for: model.rawValue)
        // The v3 cache predates exact download manifests. Its two redundant
        // metadata files are optional for users with an existing offline cache.
        let required = model == .parakeetTDT06BV3
            ? pins.filter { $0 != "config.json" && $0 != "parakeet_v3_vocab.json" }
            : pins
        guard !required.isEmpty else {
            throw ModelIntegrityError.verificationFailed(model: model.rawValue, problems: ["no pins"])
        }
        let fm = FileManager.default
        guard !required.allSatisfy({ fm.fileExists(atPath: directory.appending(path: $0).path) }) else {
            return
        }

        configureRegistry()
        if let precision = repo.subPath {
            // Cohere's default download also includes alignment assets. The
            // app uses the benchmarked text-only encoder, decoder and vocab.
            let prefix = precision + "/"
            let roots = Set(required.map { String($0.split(separator: "/", maxSplits: 1)[0]) })
            try await ModelHub.download(
                repo, subdirectory: precision, to: directory.deletingLastPathComponent(),
                progressHandler: progressHandler,
                shouldSkip: { path in
                    guard path.hasPrefix(prefix) else { return path != precision }
                    guard let root = path.dropFirst(prefix.count).split(separator: "/").first else { return false }
                    return !roots.contains(String(root))
                }
            )
        } else {
            try await ModelHub.download(
                repo, to: directory.deletingLastPathComponent(),
                variant: model == .parakeetTDT06BV3 ? "int8" : nil,
                progressHandler: progressHandler
            )
        }
    }
}
