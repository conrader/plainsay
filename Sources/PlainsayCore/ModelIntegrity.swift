#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import CryptoKit
import Foundation
import os

/// Checks a downloaded speech model against digests shipped inside the app.
///
/// Everything Plainsay runs is signed and notarised except one thing: the
/// speech model, which is fetched over the network at first run and then
/// executed. Neither library we depend on closes that gap. WhisperKit hashes a
/// file only to decide whether an *already cached* copy can be reused, and
/// enforces a hash strictly only in offline mode — a freshly downloaded file is
/// written and returned unverified. FluidAudio uses ETags purely to resume
/// interrupted transfers and never hashes anything. Raised in the external
/// security review (#1, finding 6).
///
/// The digests live in `model-digests.json`, which travels inside the signed
/// app bundle. That is what makes this worth doing: an attacker who can change
/// what the model host serves cannot also change what we expect it to be.
/// Verifying against a hash fetched from the same host over the same connection
/// would prove only that the download was not corrupted in transit — which TLS
/// already tells us.
///
/// It remains a lockfile, not a signature. The pins record what the
/// repositories served when they were taken, exactly as `Package.resolved`
/// records what a dependency resolved to. It cannot say the upstream model was
/// honest that day; it says any later change is caught.
public enum ModelIntegrity {
    private static let logger = Logger(subsystem: Log.subsystem, category: "model-integrity")

    public enum Result: Equatable, Sendable {
        /// Every pinned file was present and matched.
        case verified(fileCount: Int)
        /// No pins are recorded for this model.
        case unpinned(model: String)
        /// A pinned file is missing, or its contents differ.
        case failed(model: String, problems: [String])

        public var isAcceptable: Bool {
            switch self {
            case .verified, .unpinned: true
            case .failed: false
            }
        }
    }

    struct Pin: Decodable, Equatable, Sendable {
        enum Algorithm: String, Decodable, Sendable {
            case sha256
            case gitBlobSHA1 = "git-blob-sha1"
        }
        let algorithm: Algorithm
        let digest: String
        let size: Int?
    }

    private enum FileOutcome: Sendable {
        case verified
        case changed
        case unreadable
    }

    /// Fixed-size buffer whose elements are written at disjoint indices from
    /// `DispatchQueue.concurrentPerform` and read once the barrier returns.
    private final class DisjointSlots<Element: Sendable>: @unchecked Sendable {
        private let storage: UnsafeMutableBufferPointer<Element>

        init(repeating value: Element, count: Int) {
            storage = .allocate(capacity: count)
            storage.initialize(repeating: value)
        }

        deinit {
            _ = storage.deinitialize()
            storage.deallocate()
        }

        subscript(index: Int) -> Element {
            get { storage[index] }
            set { storage[index] = newValue }
        }
    }

    private struct Manifest: Decodable {
        struct Model: Decodable {
            let repo: String
            let commit: String
            let files: [String: Pin]
        }
        let models: [String: Model]
    }

    /// Compiled in, not loaded from the bundle.
    ///
    /// This used to read a resource through `Bundle.module`, and that shipped
    /// broken. The accessor SwiftPM generates checks a build-directory path
    /// baked in at compile time, so it resolved on the machine that built the
    /// app and called `fatalError` on every other one — the app crashed on
    /// model load for every user except the one who could not see it.
    /// `Localization.swift` had already avoided `Bundle.module` for exactly
    /// this reason, and said so in a comment.
    ///
    /// Compiling the digests in also strengthens what they are for: the
    /// expected hashes now live inside the signed, notarised executable
    /// rather than in a file beside it.
    private static let manifest: Manifest? = {
        guard let data = ModelDigests.json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(Manifest.self, from: data)
        else {
            logger.error("compiled-in model digests could not be decoded — downloads cannot be verified")
            return nil
        }
        return decoded
    }()

    /// How many files are pinned for `model`. Zero means none are.
    ///
    /// Separate from `verify` on purpose: verification answers "is what is on
    /// disk what we expect", which is unanswerable when nothing was downloaded.
    /// This answers "did anyone record what to expect", which is a fact about
    /// the shipped manifest and is the thing worth failing a build over.
    static func pinnedFileCount(for model: String) -> Int {
        pinnedPaths(for: model).count
    }

    /// The relative paths pinned for `model`, so tests can hold the manifest
    /// to the layout the downloading library actually produces.
    static func pinnedPaths(for model: String) -> [String] {
        manifest?.models[model]?.files.keys.sorted() ?? []
    }

    /// Verifies `directory` against the pins recorded for `model`.
    ///
    /// Pinned files must be present and match. Files with no pin are reported
    /// but not treated as failures: the libraries write their own sidecars
    /// (`.cache/huggingface/…`, `.metadata`) next to the weights, and Core ML
    /// may leave artifacts of its own. An added file is not loaded by name and
    /// so does not execute, whereas failing on one would let a harmless
    /// packaging change brick transcription for everybody.
    public static func verify(model: String, in directory: URL) -> Result {
        guard let pins = manifest?.models[model]?.files, !pins.isEmpty else {
            logger.notice("no digests pinned for \(model, privacy: .public) — loading unverified")
            return .unpinned(model: model)
        }
        return verify(model: model, pins: pins, in: directory)
    }

    static func verify(model: String, pins: [String: Pin], in directory: URL) -> Result {
        guard !pins.isEmpty else {
            logger.notice("no digests pinned for \(model, privacy: .public) — loading unverified")
            return .unpinned(model: model)
        }

        var existing: [(relativePath: String, file: URL, pin: Pin)] = []
        var problems: [String] = []
        var absent = 0
        for (relativePath, pin) in pins.sorted(by: { $0.key < $1.key }) {
            guard isSafeRelativePath(relativePath) else {
                problems.append("invalid-path: \(relativePath)")
                continue
            }
            let file = directory.appending(path: relativePath)
            guard FileManager.default.fileExists(atPath: file.path) else {
                // Not a failure. A library that downloads a subset of a
                // repository, or lays it out differently from the repository
                // tree, leaves pinned paths with nothing behind them — and
                // that is a mistake in *our* manifest, not evidence about the
                // bytes that did arrive. Treating it as tampering is what
                // turned a wrong pin into an app that deleted its own model
                // and re-downloaded it on every launch, for ever.
                //
                // Nothing is lost by being lenient here: a model missing a
                // file it needs fails to load anyway, on its own terms and
                // with its own error.
                absent += 1
                continue
            }
            existing.append((relativePath, file, pin))
        }

        let outcomes: [FileOutcome]
        if existing.count > 1 {
            let items = existing
            let slots = DisjointSlots<FileOutcome>(repeating: .verified, count: items.count)
            let workerCount = min(items.count, min(max(ProcessInfo.processInfo.activeProcessorCount, 1), 4))
            DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
                var index = worker
                while index < items.count {
                    let item = items[index]
                    slots[index] = verifyFile(item.file, pin: item.pin)
                    index += workerCount
                }
            }
            outcomes = (0..<items.count).map { slots[$0] }
        } else {
            outcomes = existing.map { verifyFile($0.file, pin: $0.pin) }
        }

        var checked = 0
        for (item, outcome) in zip(existing, outcomes) {
            switch outcome {
            case .verified:
                checked += 1
            case .changed:
                // The one thing this exists to catch: a file that is present
                // and is not what we pinned.
                checked += 1
                problems.append("changed: \(item.relativePath)")
            case .unreadable:
                problems.append("unreadable: \(item.relativePath)")
            }
        }

        guard problems.isEmpty else {
            logger.error("\(model, privacy: .public) failed verification: \(problems.count) problem(s)")
            return .failed(model: model, problems: problems)
        }

        if absent > 0 {
            logger.error(
                "\(model, privacy: .public): \(absent) pinned file(s) not on disk — the manifest does not describe this layout; verified the \(checked) that are"
            )
        }
        guard checked > 0 else {
            // Every pinned path was empty. Nothing was actually verified, and
            // saying "verified" here would be a lie told in the one place
            // where the whole point is not lying about coverage.
            logger.error("\(model, privacy: .public): no pinned file was found on disk — nothing was verified")
            return .unpinned(model: model)
        }
        logger.info("\(model, privacy: .public) verified — \(checked) files")
        return .verified(fileCount: checked)
    }

    private static func isSafeRelativePath(_ relativePath: String) -> Bool {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\0")
        else { return false }
        return !relativePath.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    private static func verifyFile(_ file: URL, pin: Pin) -> FileOutcome {
        switch readAndVerify(file: file, algorithm: pin.algorithm, expectedSize: pin.size) {
        case .unreadable:
            return .unreadable
        case .sizeMismatch:
            return .changed
        case .digest(let actual):
            return actual == pin.digest ? .verified : .changed
        }
    }

    /// Verifies, and removes the model on failure.
    ///
    /// Deleting is the part that is easy to leave out and important to get
    /// right. Both libraries treat "the files are already here" as a reason to
    /// skip downloading, so a rejected model left on disk would be reused on
    /// the next launch — and would fail verification again for ever, with no
    /// way for the user to recover short of finding the cache by hand.
    /// Removing it means the next attempt re-downloads.
    @discardableResult
    public static func verifyOrDiscard(model: String, in directory: URL) throws -> Result {
        let result = verify(model: model, in: directory)
        guard case let .failed(_, problems) = result else { return result }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            logger.error("failed to discard unverified model \(model, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        throw ModelIntegrityError.verificationFailed(model: model, problems: problems)
    }

    private static let hashChunkBytes = 1_048_576

    private enum ReadOutcome {
        case unreadable
        case sizeMismatch
        case digest(String)
    }

    static func digest(of file: URL, using algorithm: Pin.Algorithm) -> String? {
        guard case let .digest(value) = readAndVerify(file: file, algorithm: algorithm, expectedSize: nil) else {
            return nil
        }
        return value
    }

    private static func readAndVerify(
        file: URL,
        algorithm: Pin.Algorithm,
        expectedSize: Int?
    ) -> ReadOutcome {
        // Follows valid symlinks (used by Hugging Face hub snapshots), while
        // O_NONBLOCK + S_ISREG prevent blocking on FIFOs or reading directories.
        let fd = open(file.path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return .unreadable }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (Int(info.st_mode) & Int(S_IFMT)) == Int(S_IFREG),
              let fileSize = Int(exactly: info.st_size),
              fileSize >= 0
        else {
            close(fd)
            return .unreadable
        }

        if let expectedSize, fileSize != expectedSize {
            close(fd)
            return .sizeMismatch
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            switch algorithm {
            case .sha256:
                var hasher = SHA256()
                var totalRead = 0
                while true {
                    let chunk = try autoreleasepool {
                        try handle.read(upToCount: hashChunkBytes)
                    }
                    guard let chunk, !chunk.isEmpty else { break }
                    totalRead += chunk.count
                    hasher.update(data: chunk)
                }
                if let expectedSize, totalRead != expectedSize {
                    return .sizeMismatch
                }
                return .digest(hex(hasher.finalize()))
            case .gitBlobSHA1:
                // Git hashes "blob <byte count>\0" followed by the contents. This
                // is the only digest Hugging Face publishes for files stored
                // outside LFS, so matching it means reproducing that framing
                // exactly rather than hashing the bytes alone.
                var hasher = Insecure.SHA1()
                hasher.update(data: Data("blob \(fileSize)\0".utf8))
                var totalRead = 0
                while true {
                    let chunk = try autoreleasepool {
                        try handle.read(upToCount: hashChunkBytes)
                    }
                    guard let chunk, !chunk.isEmpty else { break }
                    totalRead += chunk.count
                    hasher.update(data: chunk)
                }
                guard totalRead == fileSize else { return .unreadable }
                return .digest(hex(hasher.finalize()))
            }
        } catch {
            return .unreadable
        }
    }

    private static func hex(_ digest: some Sequence<UInt8>) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

public enum ModelIntegrityError: LocalizedError {
    case verificationFailed(model: String, problems: [String])

    public var errorDescription: String? {
        guard case let .verificationFailed(model, problems) = self else { return nil }
        let detail = problems.prefix(3).joined(separator: ", ")
        let more = problems.count > 3 ? " (+\(problems.count - 3) more)" : ""
        return Localization.coreFormat(
            "model.integrityFailed",
            fallback: """
                The downloaded speech model does not match what this version of Plainsay expects, \
                so it was discarded rather than run: %@%@. Plainsay will download it again next \
                time. If this keeps happening, check your network — %@
                """,
            detail, more, model
        )
    }
}
