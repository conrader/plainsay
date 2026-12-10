#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Holds captured audio on disk between recording and transcription.
///
/// Until it is transcribed, a dictation exists only as a `[Float]` in memory.
/// Anything that ends the process in that window — a crash, a rebuild, a
/// force-quit — destroys it with no trace, and transcription is the slowest
/// stage, so that window is seconds wide on every single dictation.
///
/// Writing the samples down first makes the loss recoverable: whatever is still
/// here at the next launch never got transcribed, and can be picked up.
public struct PendingAudioStore: Sendable {
    private let directory: URL

    /// How long an un-recovered recording is kept before `prune` discards it,
    /// and how many are kept regardless of age. Recovery normally clears these
    /// within a launch or two; the caps bound the failure case where recovery
    /// cannot run (the model never becomes ready) or keeps failing, so raw voice
    /// audio does not accumulate on disk forever with no way to notice.
    public static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    public static let maxCount = 20

    public init(directory: URL? = nil) {
        let base = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Plainsay/pending", isDirectory: true)
        self.directory = base
        PrivateFiles.makePrivateDirectory(at: base)
    }

    /// Writes samples as raw little-endian Float32 and returns their handle.
    @discardableResult
    public func save(_ samples: [Float]) -> URL? {
        guard !samples.isEmpty else { return nil }
        PrivateFiles.makePrivateDirectory(at: directory)
        guard PrivateFiles.restrictToOwner(directory, isDirectory: true) else {
            Log.audio.error("could not stage audio: pending directory is not private")
            return nil
        }

        let id = UUID().uuidString
        let stageURL = directory.appendingPathComponent(".\(id).tmp")
        let url = directory.appendingPathComponent("\(id).f32")
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }

        do {
            try Self.writePrivateFile(data, to: stageURL)
            if rename(stageURL.path, url.path) != 0 {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                try? FileManager.default.removeItem(at: stageURL)
                throw POSIXError(code)
            }
            PrivateFiles.protectWrittenFile(url)
            return url
        } catch {
            try? FileManager.default.removeItem(at: stageURL)
            // Not fatal: the dictation still works, it just isn't recoverable.
            Log.audio.error("could not stage audio: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func writePrivateFile(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        defer {
            if !closed { _ = close(fd) }
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let count = write(fd, baseAddress.advanced(by: written), rawBuffer.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += count
            }
        }
        closed = true
        if close(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Called once the audio has been through the pipeline.
    public func discard(_ url: URL?) {
        guard let url, let url = pendingEntry(for: url) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func pendingEntry(for url: URL) -> URL? {
        let name = url.lastPathComponent
        guard url.isFileURL, !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              PrivateFiles.restrictToOwner(directory, isDirectory: true),
              url.deletingLastPathComponent().resolvingSymlinksInPath().path
                == directory.resolvingSymlinksInPath().path
        else { return nil }
        // Use the store's path even when enumeration returned a canonical URL.
        return directory.appendingPathComponent(name)
    }

    /// Anything left here was interrupted before it could be transcribed.
    public func recoverable() -> [URL] {
        guard PrivateFiles.restrictToOwner(directory, isDirectory: true) else { return [] }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        )) ?? []

        return urls
            .filter { url in
                guard url.pathExtension == "f32",
                      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                else { return false }
                return values.isSymbolicLink != true && values.isRegularFile == true
            }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return da < db
            }
    }

    public func load(_ url: URL) -> [Float]? {
        guard let url = pendingEntry(for: url) else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (Int(info.st_mode) & Int(S_IFMT)) == Int(S_IFREG),
              info.st_size > 0,
              let byteCount = Int(exactly: info.st_size),
              byteCount.isMultiple(of: MemoryLayout<Float>.stride)
        else {
            close(fd)
            return nil
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try? handle.readToEnd(),
              data.count == byteCount
        else { return nil }
        let sampleCount = data.count / MemoryLayout<Float>.stride
        var samples = [Float](repeating: 0, count: sampleCount)
        _ = samples.withUnsafeMutableBytes { destination in
            data.copyBytes(to: destination)
        }
        guard samples.allSatisfy(\.isFinite) else { return nil }
        return samples
    }

    private static func isStagingFilename(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".tmp") else { return false }
        let stem = name.dropFirst().dropLast(4)
        return UUID(uuidString: String(stem)) != nil
    }

    /// Discards staged audio older than `maxAge`, and the oldest beyond
    /// `maxCount`, so a machine where recovery cannot run does not keep raw
    /// voice audio indefinitely. Safe to call at every launch, before recovery.
    public func prune(maxAge: TimeInterval = PendingAudioStore.maxAge, maxCount: Int = PendingAudioStore.maxCount) {
        guard PrivateFiles.restrictToOwner(directory, isDirectory: true) else { return }
        let effectiveMaxAge: TimeInterval = if maxAge.isNaN {
            PendingAudioStore.maxAge
        } else {
            max(0, maxAge)
        }
        let cappedCount = max(0, maxCount)
        let now = Date()

        // Sweep stale staging files created by `save(_:)` (`.<UUID>.tmp` regular
        // files) left behind by an interrupted write, using a 60s grace period
        // unless `effectiveMaxAge` is smaller.
        let tempGrace = min(effectiveMaxAge, 60)
        let allEntries = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        )) ?? []
        for url in allEntries where Self.isStagingFilename(url.lastPathComponent) {
            guard let values = try? url.resourceValues(
                forKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
            ),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true
            else { continue }
            let modified = values.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > tempGrace {
                discard(url)
            }
        }

        // Oldest first, matching `recoverable()`.
        let files = recoverable()
        var survivors: [URL] = []
        for url in files {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > effectiveMaxAge {
                discard(url)
            } else {
                survivors.append(url)
            }
        }
        // Trim the oldest survivors past the count cap.
        if survivors.count > cappedCount {
            for url in survivors.prefix(survivors.count - cappedCount) {
                discard(url)
            }
        }
    }

    /// Removes every staged recording — the raw-audio counterpart to clearing
    /// transcript history.
    public func purgeAll() {
        guard PrivateFiles.restrictToOwner(directory, isDirectory: true) else { return }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []
        for url in urls {
            discard(url)
        }
    }
}
