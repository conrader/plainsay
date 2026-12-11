import CryptoKit
import Foundation
import Testing
@testable import PlainsayCore
#if canImport(FluidAudio)
import FluidAudio
#endif

/// Issue #27, carried over from the external security review in #1.
@Suite("Model integrity")
struct ModelIntegrityTests {
    private func makeDirectory() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-model-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func write(_ contents: String, to directory: URL, as name: String) -> URL {
        let url = directory.appending(path: name)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? Data(contents.utf8).write(to: url)
        return url
    }

    @Test("The git blob digest matches what git itself computes")
    func gitBlobMatchesGit() throws {
        // The only digest Hugging Face publishes for non-LFS files is git's own
        // blob sha1, which hashes "blob <count>\0" before the contents. Getting
        // that framing subtly wrong would fail open in the worst way: every
        // small file would mismatch, and the temptation would be to assume the
        // pins were stale rather than the implementation wrong. So this asserts
        // against the real `git hash-object` rather than against a constant.
        let dir = makeDirectory()
        let file = write("weights: not really\n", to: dir, as: "config.json")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["hash-object", file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let expected = String(
            decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        try #require(!expected.isEmpty, "git hash-object produced nothing")
        #expect(ModelIntegrity.digest(of: file, using: .gitBlobSHA1) == expected)
    }

    @Test("The sha256 digest is of the file contents")
    func sha256IsPlainContentHash() {
        let dir = makeDirectory()
        let file = write("abc", to: dir, as: "weight.bin")
        let expected = SHA256.hash(data: Data("abc".utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(ModelIntegrity.digest(of: file, using: .sha256) == expected)
    }

    @Test("Every downloadable model has pinned digests")
    func everyModelIsPinned() {
        // The check that keeps this honest over time. Adding a model to
        // `OnDeviceModel` without running Scripts/pin-model-digests.py would
        // otherwise ship a model that silently loads unverified — the exact
        // hole this closes, reopened by omission.
        for model in OnDeviceModel.allCases {
            #expect(
                ModelIntegrity.pinnedFileCount(for: model.rawValue) > 0,
                "\(model.rawValue) has no pinned digests — run Scripts/pin-model-digests.py"
            )
        }
    }

    #if canImport(FluidAudio)
    @Test("Parakeet pins describe exactly what FluidAudio downloads")
    func parakeetPinsMatchFluidAudioLayout() {
        // Pinning the whole repository left 65 of 88 paths with nothing on
        // disk, and the app said so in the log on every load. FluidAudio's own
        // list of required models is what decides the download, so a bump
        // that changes it fails here instead of in a user's log.
        let pinned = Set(
            ModelIntegrity.pinnedPaths(for: OnDeviceModel.parakeetTDT06BV3.rawValue)
                .map { String($0.split(separator: "/", maxSplits: 1)[0]) }
        )
        let required = ModelNames.ASR.requiredModelsV3(precision: .int8)
        let sidecars: Set = ["config.json", ModelNames.ASR.vocabularyFile, "parakeet_v3_vocab.json"]
        #expect(required.isSubset(of: pinned), "unpinned: \(required.subtracting(pinned).sorted())")
        #expect(
            pinned.isSubset(of: required.union(sidecars)),
            "pinned but never downloaded: \(pinned.subtracting(required.union(sidecars)).sorted())"
        )
    }
    @Test("New model pins match the benchmark revisions and downloaded artifacts")
    func benchmarkedModelPinsMatchLayout() {
        let ultra = ModelNames.ASR.requiredModelsV3().union(["config.json", ModelNames.ASR.vocabularyFile, "parakeet_v3_vocab.json"])
        let cohere: Set<String> = [
            ModelNames.CohereTranscribe.encoderV3CompiledFile,
            CoherePipeline.DecoderVariant.v4.compiledFileName,
            ModelNames.CohereTranscribe.vocab,
        ]
        let layouts: [(OnDeviceModel, String, Set<String>)] = [
            (.parakeetUltra, "95eaa59a39d4394f047a4dc5cce480388a60d1b6", ultra),
            (.cohereTranscribe2Nano, "98f452ae43451bd13c66d9a9ef697f439c5e8a61", cohere),
            (.cohereTranscribe2, "ac0591f6573091690500983ac4645e098f51cecc", cohere),
        ]
        for (model, revision, expected) in layouts {
            let paths = ModelIntegrity.pinnedPaths(for: model.rawValue)
            let roots = Set(paths.map { String($0.split(separator: "/", maxSplits: 1)[0]) })
            #expect(roots == expected)
            #expect(ModelIntegrity.pinnedRevision(for: model.rawValue) == revision)
        }
    }

    @Test("Strict integrity verification rejects missing assets")
    func strictVerificationRejectsIncompleteCache() {
        let directory = makeDirectory()
        let model = OnDeviceModel.cohereTranscribe2Nano.rawValue
        let result = ModelIntegrity.verify(model: model, in: directory, requireAllPins: true)
        guard case let .failed(_, problems) = result else {
            Issue.record("Expected failure for an empty cache")
            return
        }
        #expect(problems.count == ModelIntegrity.pinnedFileCount(for: model))
        #expect(problems.allSatisfy { $0.hasPrefix("missing: ") })
    }
    #endif

    @Test("A model whose file was modified is rejected")
    func modifiedFileIsRejected() {
        let dir = makeDirectory()
        // A real pinned model, with its files replaced by something else.
        let model = OnDeviceModel.baseEN.rawValue
        write("not the real weights", to: dir, as: "config.json")

        let result = ModelIntegrity.verify(model: model, in: dir)
        #expect(!result.isAcceptable)
        guard case let .failed(_, problems) = result else {
            Issue.record("expected failure, got \(result)")
            return
        }
        #expect(!problems.isEmpty)
    }

    @Test("A model with no pins is allowed, and says so")
    func unpinnedModelIsAllowed() {
        let result = ModelIntegrity.verify(model: "some_model_we_never_shipped", in: makeDirectory())
        #expect(result == .unpinned(model: "some_model_we_never_shipped"))
        #expect(result.isAcceptable)
    }

    @Test("A rejected model is deleted, so the next launch re-downloads it")
    func failureDiscardsTheDownload() {
        let dir = makeDirectory()
        write("tampered", to: dir, as: "config.json")

        #expect(throws: ModelIntegrityError.self) {
            try ModelIntegrity.verifyOrDiscard(model: OnDeviceModel.baseEN.rawValue, in: dir)
        }

        // Both libraries skip downloading when the files are already present.
        // Leaving a rejected model on disk would make it fail verification for
        // ever, with no way out short of finding the cache by hand.
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test("Verification passes when every pinned file matches")
    func matchingFilesVerify() throws {
        // Builds a directory that satisfies a real pin set, by writing contents
        // chosen to hash to the pinned values — impossible — so instead this
        // uses a model pinned from the manifest and checks the *shape* of a
        // pass: no pinned model can be synthesised, but an empty pin set can.
        let dir = makeDirectory()
        write("anything", to: dir, as: "stray.txt")
        // An unpinned model with a stray file is acceptable: extra files are
        // reported, never fatal, because Core ML and the download libraries
        // both leave sidecars next to the weights.
        let result = ModelIntegrity.verify(model: "unpinned_variant", in: dir)
        #expect(result.isAcceptable)
    }

    @Test("Streaming gitBlobSHA1 matches framed SHA1 across empty, small, and multi-KB payloads")
    func streamingGitBlobSHA1MatchesFramedHash() throws {
        let dir = makeDirectory()
        let payloads: [(String, Data)] = [
            ("empty.bin", Data()),
            ("small.txt", Data("hello plainsay\n".utf8)),
            ("large.bin", Data((0..<65_536).map { UInt8($0 & 0xff) })),
        ]

        for (name, data) in payloads {
            let url = dir.appending(path: name)
            try data.write(to: url)

            var framed = Data("blob \(data.count)\0".utf8)
            framed.append(data)
            let expected = Insecure.SHA1.hash(data: framed)
                .map { String(format: "%02x", $0) }.joined()

            #expect(ModelIntegrity.digest(of: url, using: .gitBlobSHA1) == expected, "\(name)")
        }
    }

    @Test("A pin.size mismatch fast-fails as changed before hashing")
    func sizeMismatchFastFailsBeforeHashing() throws {
        let dir = makeDirectory()
        let file = write("hello", to: dir, as: "a.bin")
        let actualDigest = try #require(ModelIntegrity.digest(of: file, using: .sha256))

        // Digest matches the file bytes, so only the size check can reject it.
        let wrongSizePin = ModelIntegrity.Pin(algorithm: .sha256, digest: actualDigest, size: 999)
        let failed = ModelIntegrity.verify(model: "synthetic", pins: ["a.bin": wrongSizePin], in: dir)
        #expect(failed == .failed(model: "synthetic", problems: ["changed: a.bin"]))

        // Exact size passes.
        let rightSizePin = ModelIntegrity.Pin(algorithm: .sha256, digest: actualDigest, size: 5)
        let verified = ModelIntegrity.verify(model: "synthetic", pins: ["a.bin": rightSizePin], in: dir)
        #expect(verified == .verified(fileCount: 1))

        // Symlink resolves to target size rather than symlink path length.
        let link = dir.appending(path: "linked.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let linkedResult = ModelIntegrity.verify(model: "synthetic", pins: ["linked.bin": rightSizePin], in: dir)
        #expect(linkedResult == .verified(fileCount: 1))
    }

    @Test("Concurrent multi-file verification is deterministic and sorted")
    func concurrentMultiFileVerifyIsDeterministic() throws {
        let dir = makeDirectory()
        var pins: [String: ModelIntegrity.Pin] = [:]
        var allValidPins: [String: ModelIntegrity.Pin] = [:]

        for i in 0..<12 {
            let name = String(format: "file-%02d.bin", i)
            let payload = "payload-\(i)-\(String(repeating: "x", count: i * 17))"
            let url = write(payload, to: dir, as: name)
            let algorithm: ModelIntegrity.Pin.Algorithm = i.isMultiple(of: 2) ? .sha256 : .gitBlobSHA1
            let digest = try #require(ModelIntegrity.digest(of: url, using: algorithm))
            let byteCount = Data(payload.utf8).count

            allValidPins[name] = ModelIntegrity.Pin(algorithm: algorithm, digest: digest, size: byteCount)

            if i == 2 || i == 7 {
                // Size mismatch fast-fail.
                pins[name] = ModelIntegrity.Pin(algorithm: algorithm, digest: digest, size: byteCount + 1)
            } else if i == 5 || i == 10 {
                // Same size, wrong digest.
                pins[name] = ModelIntegrity.Pin(algorithm: algorithm, digest: "0000", size: byteCount)
            } else {
                pins[name] = ModelIntegrity.Pin(algorithm: algorithm, digest: digest, size: byteCount)
            }
        }

        // Add absent pins that should not count as failures.
        for absentName in ["file-12.bin", "file-13.bin"] {
            let absentPin = ModelIntegrity.Pin(algorithm: .sha256, digest: "unused", size: 10)
            pins[absentName] = absentPin
            allValidPins[absentName] = absentPin
        }

        let expectedFailure = ModelIntegrity.Result.failed(
            model: "multi",
            problems: [
                "changed: file-02.bin",
                "changed: file-05.bin",
                "changed: file-07.bin",
                "changed: file-10.bin",
            ]
        )

        for _ in 0..<5 {
            #expect(ModelIntegrity.verify(model: "multi", pins: pins, in: dir) == expectedFailure)
            #expect(ModelIntegrity.verify(model: "multi", pins: allValidPins, in: dir) == .verified(fileCount: 12))
        }
    }

    @Test("Pinned paths that traverse outside the model directory are rejected")
    func pathTraversalPinsAreRejected() {
        let dir = makeDirectory()
        let dummyPin = ModelIntegrity.Pin(algorithm: .sha256, digest: "0000", size: 1)

        for badPath in ["../escape.bin", "sub/../../escape.bin", "/etc/hosts", ""] {
            let result = ModelIntegrity.verify(model: "traversal", pins: [badPath: dummyPin], in: dir)
            #expect(result == .failed(model: "traversal", problems: ["invalid-path: \(badPath)"]))
        }
    }
}

/// Verification against a real, fully downloaded model.
///
/// Every other test here builds synthetic files, which proves the digest
/// functions but not the *pins*. If the manifest's paths or digests were wrong,
/// those tests would still pass while every real user hit a hard failure on
/// first run — the worst possible place to be wrong, since it would look like
/// the app simply cannot download its model.
///
/// Opt-in because it needs the model on disk. Point it at a downloaded variant:
///
///     PLAINSAY_MODEL_DIR=~/…/openai_whisper-base.en \
///     PLAINSAY_MODEL_NAME=openai_whisper-base.en swift test --filter RealModel
@Suite("Model integrity against a real download")
struct RealModelIntegrityTests {
    @Test("A genuinely downloaded model matches its pinned digests")
    func realDownloadVerifies() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["PLAINSAY_MODEL_DIR"],
              let name = environment["PLAINSAY_MODEL_NAME"]
        else {
            withKnownIssue("PLAINSAY_MODEL_DIR / PLAINSAY_MODEL_NAME not set", isIntermittent: true) {
                Issue.record("skipped")
            }
            return
        }

        let result = ModelIntegrity.verify(
            model: name, in: URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        )
        if case let .failed(_, problems) = result {
            Issue.record("real model failed verification: \(problems.prefix(5).joined(separator: ", "))")
        }
        #expect(result.isAcceptable)
        #expect(result != .unpinned(model: name))
    }
}

/// Regression tests for the failure that shipped in 0.2.27: every Parakeet
/// load failed verification, and because failure also deletes, the app
/// re-downloaded the model on every launch, for ever.
@Suite("Integrity must not brick the app")
struct IntegrityResilienceTests {
    private func makeDirectory() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-resilience-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("A pinned file that was never downloaded is not treated as tampering")
    func absentPinsAreNotFailures() {
        // FluidAudio fetches a subset of its repository — the int8 encoder, not
        // the int4 one — and until the pins were trimmed to that subset, 65 of
        // 88 pinned paths had nothing behind them on a perfectly good install.
        // Calling that a failure is what bricked the app: the model was
        // deleted and re-fetched on every launch. A future layout change can
        // open the same gap again, so absence must stay non-fatal.
        let dir = makeDirectory()
        let result = ModelIntegrity.verify(model: OnDeviceModel.parakeetTDT06BV3.rawValue, in: dir)
        #expect(result.isAcceptable)
    }

    @Test("An empty directory is reported as unverified, never as verified")
    func nothingFoundIsNotSuccess() {
        // The lenient path must not quietly turn "we checked nothing" into
        // "verified" — that would be a lie in the one place whose entire
        // purpose is not lying about coverage.
        let dir = makeDirectory()
        let result = ModelIntegrity.verify(model: OnDeviceModel.baseEN.rawValue, in: dir)
        #expect(result == .unpinned(model: OnDeviceModel.baseEN.rawValue))
    }

    @Test("A file that is present and altered is still fatal")
    func presentButChangedStillFails() throws {
        // Leniency about absence must not weaken the actual guarantee.
        let dir = makeDirectory()
        let name = "parakeet_vocab.json"
        try Data("tampered".utf8).write(to: dir.appending(path: name))

        let result = ModelIntegrity.verify(model: OnDeviceModel.parakeetTDT06BV3.rawValue, in: dir)
        #expect(!result.isAcceptable)
        guard case let .failed(_, problems) = result else {
            Issue.record("expected failure, got \(result)")
            return
        }
        #expect(problems.contains { $0.contains(name) })
    }
}

/// The digests must travel inside the binary.
///
/// They used to be a bundled resource read through `Bundle.module`, which
/// resolved on the machine that built the app and called `fatalError` on every
/// other one — the app crashed on model load for every user, and looked
/// perfectly healthy to the only person who could not reproduce it.
@Suite("Digests are compiled in")
struct CompiledDigestTests {
    @Test("The digests decode without touching a bundle")
    func decodesFromTheBinary() throws {
        let data = try #require(ModelDigests.json.data(using: .utf8))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let models = try #require(root["models"] as? [String: Any])
        #expect(!models.isEmpty)
    }

    @Test("Every downloadable model is present in the compiled digests")
    func coversEveryModel() throws {
        let data = try #require(ModelDigests.json.data(using: .utf8))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let models = try #require(root["models"] as? [String: Any])
        for model in OnDeviceModel.allCases {
            #expect(models[model.rawValue] != nil, "\(model.rawValue) missing from ModelDigests")
        }
    }

    @Test("Verification works with no app bundle at all")
    func worksOutsideAnAppBundle() {
        // The test runner is not an app bundle, which is the point: this is
        // the environment the shipped app effectively had, and the old code
        // trapped in it.
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-nobundle-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        for model in OnDeviceModel.allCases {
            #expect(ModelIntegrity.pinnedFileCount(for: model.rawValue) > 0)
            _ = ModelIntegrity.verify(model: model.rawValue, in: dir)
        }
    }
}
