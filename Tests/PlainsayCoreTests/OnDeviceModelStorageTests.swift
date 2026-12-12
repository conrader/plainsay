import Foundation
@testable import PlainsayCore
import XCTest

final class OnDeviceModelStorageTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appending(path: "plainsay-model-storage-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    private func resolver(root: URL) -> (OnDeviceModel) -> URL? {
        { model in
            root.appending(path: OnDeviceModelStorage.expectedDirectoryName(for: model), directoryHint: .isDirectory)
        }
    }

    func testScanEmptyCacheReturnsEmpty() {
        let scanned = OnDeviceModelStorage.scanCachedModels(directoryResolver: resolver(root: tempRoot))
        XCTAssertTrue(scanned.isEmpty)
    }

    func testScanSumsNestedCoreMLFoldersAndSkipsEmptyOrMissingDirectories() throws {
        let fm = FileManager.default
        let resolve = resolver(root: tempRoot)

        // Empty directory should be skipped.
        let emptyDir = try XCTUnwrap(resolve(.baseEN))
        try fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)

        // Nested Core ML structure for Parakeet Ultra.
        let parakeetDir = try XCTUnwrap(resolve(.parakeetUltra))
        let nestedWeights = parakeetDir.appending(path: "Encoder.mlmodelc/weights", directoryHint: .isDirectory)
        try fm.createDirectory(at: nestedWeights, withIntermediateDirectories: true)
        try Data(repeating: 0x1, count: 1200).write(to: nestedWeights.appending(path: "weight.bin"))
        try Data(repeating: 0x2, count: 345).write(to: parakeetDir.appending(path: "config.json"))

        // Nested file for Whisper Large v3 Turbo + symlink pointing outside (must be ignored).
        let outsideFile = tempRoot.appending(path: "outside-large.bin")
        try Data(repeating: 0x9, count: 50_000).write(to: outsideFile)

        let whisperDir = try XCTUnwrap(resolve(.largeV3Turbo))
        try fm.createDirectory(at: whisperDir, withIntermediateDirectories: true)
        try Data(repeating: 0x3, count: 800).write(to: whisperDir.appending(path: "MelSpectrogram.mlmodelc"))
        try fm.createSymbolicLink(at: whisperDir.appending(path: "escape.bin"), withDestinationURL: outsideFile)

        let scanned = OnDeviceModelStorage.scanCachedModels(directoryResolver: resolve)
        XCTAssertEqual(scanned.map(\.model), [.largeV3Turbo, .parakeetUltra])
        XCTAssertEqual(scanned[0].sizeBytes, 800)
        XCTAssertEqual(scanned[1].sizeBytes, 1545)
    }

    func testRemoveRefusesActiveModel() throws {
        let fm = FileManager.default
        let resolve = resolver(root: tempRoot)
        let activeDir = try XCTUnwrap(resolve(.parakeetUltra))
        try fm.createDirectory(at: activeDir, withIntermediateDirectories: true)
        try Data(repeating: 0x1, count: 64).write(to: activeDir.appending(path: "model.bin"))

        XCTAssertThrowsError(
            try OnDeviceModelStorage.removeCachedModel(
                .parakeetUltra,
                activeModel: .parakeetUltra,
                directoryResolver: resolve
            )
        ) { error in
            XCTAssertEqual(error as? OnDeviceModelStorageError, .cannotRemoveActiveModel(.parakeetUltra))
        }
        XCTAssertTrue(fm.fileExists(atPath: activeDir.path))
    }

    func testRemoveDeletesInactiveModelCleanly() throws {
        let fm = FileManager.default
        let resolve = resolver(root: tempRoot)
        let inactiveDir = try XCTUnwrap(resolve(.smallEN))
        try fm.createDirectory(at: inactiveDir, withIntermediateDirectories: true)
        try Data(repeating: 0x4, count: 256).write(to: inactiveDir.appending(path: "weights.bin"))

        try OnDeviceModelStorage.removeCachedModel(
            .smallEN,
            activeModel: .parakeetUltra,
            directoryResolver: resolve
        )

        XCTAssertFalse(fm.fileExists(atPath: inactiveDir.path))
    }

    func testRemoveIsIdempotentWhenDirectoryAlreadyMissing() throws {
        let resolve = resolver(root: tempRoot)
        XCTAssertNoThrow(
            try OnDeviceModelStorage.removeCachedModel(
                .cohereTranscribe2Nano,
                activeModel: .parakeetUltra,
                directoryResolver: resolve
            )
        )
    }

    func testRemoveWithoutActiveModelDeletesCache() throws {
        let resolve = resolver(root: tempRoot)
        let directory = try XCTUnwrap(resolve(.baseEN))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([1]).write(to: directory.appending(path: "weights.bin"))
        try OnDeviceModelStorage.removeCachedModel(.baseEN, activeModel: nil, directoryResolver: resolve)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testRemoveRefusesSymlinkAndUnsafePaths() throws {
        let fm = FileManager.default
        let resolve = resolver(root: tempRoot)

        // Real target directory outside model path.
        let victim = tempRoot.appending(path: "victim", directoryHint: .isDirectory)
        try fm.createDirectory(at: victim, withIntermediateDirectories: true)
        try Data(repeating: 0x7, count: 32).write(to: victim.appending(path: "keep.txt"))

        // Symlink at the expected model directory path.
        let symlinkPath = try XCTUnwrap(resolve(.baseEN))
        try fm.createSymbolicLink(at: symlinkPath, withDestinationURL: victim)

        XCTAssertThrowsError(
            try OnDeviceModelStorage.removeCachedModel(
                .baseEN,
                activeModel: nil,
                directoryResolver: resolve
            )
        ) { error in
            guard case .unsafeRemovalPath = error as? OnDeviceModelStorageError else {
                return XCTFail("Expected unsafeRemovalPath, got \(error)")
            }
        }
        XCTAssertTrue(fm.fileExists(atPath: victim.appending(path: "keep.txt").path))

        // Unexpected directory name (e.g., root or mismatched folder name).
        XCTAssertThrowsError(
            try OnDeviceModelStorage.removeCachedModel(
                .smallEN,
                activeModel: nil,
                directoryResolver: { _ in URL(fileURLWithPath: "/") }
            )
        ) { error in
            guard case .unsafeRemovalPath = error as? OnDeviceModelStorageError else {
                return XCTFail("Expected unsafeRemovalPath for root, got \(error)")
            }
        }
    }

    func testDefaultDirectoryResolvesForAllModels() {
        for model in OnDeviceModel.allCases {
            let dir = OnDeviceModelStorage.defaultDirectory(for: model)
            XCTAssertNotNil(dir, "Missing default directory for \(model)")
            XCTAssertEqual(dir?.lastPathComponent, OnDeviceModelStorage.expectedDirectoryName(for: model))
            if let whisperID = model.whisperKitModelID {
                XCTAssertTrue(
                    dir?.path.hasSuffix("huggingface/models/argmaxinc/whisperkit-coreml/\(whisperID)") == true,
                    "Unexpected WhisperKit path for \(model): \(dir?.path ?? "nil")"
                )
            }
        }
    }
}
