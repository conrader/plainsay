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

    // Publish these restrictions atomically with the audio via renameat.
    // No sidecar can get lost, outlive a purge, or expose a profile name.
    struct RecoveryPolicy: Equatable, Sendable {
        let source: TranscriptionSource
        let requiresVoiceFilter: Bool
        let allowsCleanup: Bool

        var suffix: String {
            ".v1.\(source.rawValue).\(requiresVoiceFilter).\(allowsCleanup)"
        }

        static func read(from url: URL) -> Self {
            let parts = url.lastPathComponent.components(separatedBy: ".")
            guard parts.count == 6, UUID(uuidString: parts[0]) != nil, parts[1] == "v1",
                  let source = TranscriptionSource(rawValue: parts[2]),
                  let filter = Bool(parts[3]), let cleanup = Bool(parts[4]), parts[5] == "f32"
            else {
                // Older builds stored only a UUID. Never upload audio or text
                // without an explicit policy, including for unknown versions.
                return Self(source: .onDevice, requiresVoiceFilter: false, allowsCleanup: false)
            }
            return Self(source: source, requiresVoiceFilter: filter, allowsCleanup: cleanup)
        }
    }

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
        save(samples, policy: nil)
    }

    func save(_ samples: [Float], policy: RecoveryPolicy?) -> URL? {
        guard !samples.isEmpty else { return nil }
        PrivateFiles.makePrivateDirectory(at: directory)
        guard let dirFD = openStoreDirectory() else {
            Log.audio.error("could not stage audio: pending directory is not private")
            return nil
        }
        defer { close(dirFD) }

        let id = UUID().uuidString
        let stageName = ".\(id).tmp"
        let finalName = "\(id)\(policy?.suffix ?? "").f32"
        let url = directory.appendingPathComponent(finalName)
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }

        do {
            try Self.writePrivateFile(data, name: stageName, in: dirFD)
            if renameat(dirFD, stageName, dirFD, finalName) != 0 {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                _ = unlinkat(dirFD, stageName, 0)
                throw POSIXError(code)
            }
            PrivateFiles.protectWrittenFile(url)
            return url
        } catch {
            _ = unlinkat(dirFD, stageName, 0)
            // Not fatal: the dictation still works, it just isn't recoverable.
            Log.audio.error("could not stage audio: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func writePrivateFile(_ data: Data, name: String, in dirFD: Int32) throws {
        let fd = openat(dirFD, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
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

    private func openStoreDirectory() -> Int32? {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (Int(info.st_mode) & Int(S_IFMT)) == Int(S_IFDIR)
        else {
            close(fd)
            return nil
        }
        if (info.st_mode & 0o777) != 0o700 {
            _ = fchmod(fd, 0o700)
        }
        var after = stat()
        guard fstat(fd, &after) == 0,
              (Int(after.st_mode) & Int(S_IFMT)) == Int(S_IFDIR),
              (Int(after.st_mode) & 0o077) == 0
        else {
            close(fd)
            return nil
        }
        return fd
    }

    private func entryName(for url: URL, in dirFD: Int32) -> String? {
        let name = url.lastPathComponent
        guard url.isFileURL, !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            return nil
        }
        var dirStat = stat()
        var parentStat = stat()
        guard fstat(dirFD, &dirStat) == 0,
              stat(url.deletingLastPathComponent().path, &parentStat) == 0,
              dirStat.st_dev == parentStat.st_dev,
              dirStat.st_ino == parentStat.st_ino
        else {
            return nil
        }
        return name
    }

    private struct DirectoryEntry {
        let name: String
        let isRegularFile: Bool
        let isDirectory: Bool
        let modified: Date
    }

    private func listEntries(in dirFD: Int32) -> [DirectoryEntry]? {
        let dupFD = dup(dirFD)
        guard dupFD >= 0 else { return nil }
        guard let dir = fdopendir(dupFD) else {
            close(dupFD)
            return nil
        }
        defer { closedir(dir) }

        var entries: [DirectoryEntry] = []
        while true {
            errno = 0
            guard let entry = readdir(dir) else { return errno == 0 ? entries : nil }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            var info = stat()
            guard fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                return nil
            }
            let kind = Int(info.st_mode) & Int(S_IFMT)
            #if canImport(Darwin)
            let ts = info.st_mtimespec
            #else
            let ts = info.st_mtim
            #endif
            let modified = Date(timeIntervalSince1970: Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000)
            entries.append(DirectoryEntry(
                name: name,
                isRegularFile: kind == Int(S_IFREG),
                isDirectory: kind == Int(S_IFDIR),
                modified: modified
            ))
        }
    }

    /// Called once the audio has been through the pipeline.
    public func discard(_ url: URL?) {
        guard let url, let dirFD = openStoreDirectory() else { return }
        defer { close(dirFD) }
        guard let name = entryName(for: url, in: dirFD) else { return }
        _ = unlinkat(dirFD, name, 0)
    }

    /// Anything left here was interrupted before it could be transcribed.
    public func recoverable() -> [URL] {
        guard let dirFD = openStoreDirectory() else { return [] }
        defer { close(dirFD) }

        return (listEntries(in: dirFD) ?? [])
            .filter { $0.isRegularFile && ($0.name as NSString).pathExtension == "f32" }
            .sorted { $0.modified < $1.modified }
            .map { directory.appendingPathComponent($0.name) }
    }

    public func load(_ url: URL) -> [Float]? {
        guard let dirFD = openStoreDirectory() else { return nil }
        defer { close(dirFD) }
        guard let name = entryName(for: url, in: dirFD) else { return nil }
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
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
        guard let dirFD = openStoreDirectory() else { return }
        defer { close(dirFD) }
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
        guard let allEntries = listEntries(in: dirFD) else { return }
        for entry in allEntries where entry.isRegularFile && Self.isStagingFilename(entry.name) {
            if now.timeIntervalSince(entry.modified) > tempGrace {
                _ = unlinkat(dirFD, entry.name, 0)
            }
        }

        // Oldest first, matching `recoverable()`.
        let files = allEntries
            .filter { $0.isRegularFile && ($0.name as NSString).pathExtension == "f32" }
            .sorted { $0.modified < $1.modified }
        var survivors: [DirectoryEntry] = []
        for entry in files {
            if now.timeIntervalSince(entry.modified) > effectiveMaxAge {
                _ = unlinkat(dirFD, entry.name, 0)
            } else {
                survivors.append(entry)
            }
        }
        // Trim the oldest survivors past the count cap.
        if survivors.count > cappedCount {
            for entry in survivors.prefix(survivors.count - cappedCount) {
                _ = unlinkat(dirFD, entry.name, 0)
            }
        }
    }

    // Keep the marker outside the directory being swept. Even if that
    // directory cannot be opened, a retry must precede the next recovery.
    private var purgeMarker: String {
        directory.deletingLastPathComponent()
            .appendingPathComponent(".\(directory.lastPathComponent).purge-pending").path
    }

    // If the parent itself is read-only, persist intent independently of
    // the audio volume. Scope it to this store, just like the marker.
    private var purgeFallbackKey: String { "pendingAudioPurge:" + purgeMarker }

    var purgePending: Bool {
        var info = stat()
        if lstat(purgeMarker, &info) == 0 { return true }
        guard errno == ENOENT else { return true }
        return UserDefaults.standard.bool(forKey: purgeFallbackKey)
    }

    /// Removes every staged recording — the raw-audio counterpart to clearing
    /// transcript history.
    @discardableResult
    public func purgeAll() -> Bool {
        let marker = purgeMarker
        let fd = open(marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 {
            close(fd)
        } else if errno != EEXIST {
            UserDefaults.standard.set(true, forKey: purgeFallbackKey)
        }
        guard removeAllEntries(), unlink(marker) == 0 || errno == ENOENT else { return false }
        UserDefaults.standard.removeObject(forKey: purgeFallbackKey)
        return true
    }

    private func removeAllEntries() -> Bool {
        guard let dirFD = openStoreDirectory() else { return errno == ENOENT }
        defer { close(dirFD) }
        guard let entries = listEntries(in: dirFD) else { return false }
        var removed = true
        for entry in entries {
            let flags: Int32 = entry.isDirectory ? AT_REMOVEDIR : 0
            if unlinkat(dirFD, entry.name, flags) != 0 && errno != ENOENT { removed = false }
        }
        guard removed, let checkFD = openStoreDirectory() else { return false }
        defer { close(checkFD) }
        return listEntries(in: checkFD)?.isEmpty == true
    }
}
