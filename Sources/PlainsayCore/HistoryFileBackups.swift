#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Damage backups: `history.json.damaged-<UTC stamp>[-n]`, beside the history.
///
/// A backup is a copy of transcripts, so it is held to the same promises as
/// the history itself:
///
/// - It is private: an independent regular file (never a link to anything),
///   owner-only, and on macOS excluded from backups. A candidate that is not
///   is never trusted to hold the only copy of a damaged file.
/// - Clear and the off switch delete it, along with `history.json`.
/// - The age window applies to it (see `HistoryFileRetention.swift`).
///
/// Every file that replaces one of these, or the live file, is first written
/// in full to a staging file and renamed into place. All stages share one
/// namespace, `history.json.staging-<uuid>`, whatever they replace: a stage
/// is a copy of transcripts too, so it is named where Clear, the off switch
/// and every retention pass (with or without an age window) find it. One
/// left by a crash is deleted, never adopted and never aged as a backup.
extension HistoryFile {
    /// Suffix for damage backups: `history.json.damaged-<UTC timestamp>`.
    static let backupMarker = ".damaged-"

    /// Suffix for staging files: `history.json.staging-<uuid>`.
    static let stagingMarker = ".staging-"

    /// Owner-only, for files that hold transcripts.
    private static let privateMode: mode_t = 0o600

    // MARK: - Making a backup

    /// Writes `original` beside `url` as `<name>.damaged-<timestamp>[-n]`, and
    /// returns where it went — or nil if no verified, private copy exists.
    ///
    /// Never overwrites anything: the file is created exclusively (`O_EXCL`,
    /// `O_NOFOLLOW`) with owner-only permissions, and a clash moves on to the
    /// next suffix. The copy is written from the bytes that were read, so a
    /// link at `url` cannot make it an alias of the live file, and it is read
    /// back before it counts. If an independent, private backup with identical
    /// bytes already exists — the same damaged file seen on an earlier launch —
    /// that one is reused rather than piling up copies.
    static func backUp(_ url: URL, original: Data, now: Date) -> URL? {
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + backupMarker

        if let existing = existingBackup(in: directory, prefix: prefix, of: url, matching: original) {
            return existing
        }

        let stamp = timestamp(now)
        for attempt in 0..<100 {
            let name = prefix + stamp + (attempt == 0 ? "" : "-\(attempt)")
            let destination = directory.appendingPathComponent(name)
            switch createExclusively(destination, with: original) {
            case .exists:
                continue
            case .failed:
                Log.history.error("history backup could not be written: \(name, privacy: .public)")
                return nil
            case .created:
                guard isTrustedBackup(destination, of: url, matching: original) else {
                    // Ours, and a copy of bytes still in the live file: removing
                    // it loses nothing, and leaves no unverified transcript copy.
                    try? FileManager.default.removeItem(at: destination)
                    Log.history.error("history backup failed verification: \(name, privacy: .public)")
                    return nil
                }
                return destination
            }
        }
        return nil
    }

    private static func existingBackup(
        in directory: URL, prefix: String, of live: URL, matching original: Data
    ) -> URL? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return nil
        }
        for name in names.sorted() where name.hasPrefix(prefix) && !name.contains(stagingMarker) {
            let candidate = directory.appendingPathComponent(name)
            if isTrustedBackup(candidate, of: live, matching: original) { return candidate }
        }
        return nil
    }

    /// Whether `candidate` can stand in for the live file: a regular file of
    /// our own, not a link or another name for the live file, holding exactly
    /// `original`, and private — protection is applied if missing, then checked.
    static func isTrustedBackup(_ candidate: URL, of live: URL, matching original: Data) -> Bool {
        let fd = open(candidate.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              Int(info.st_mode) & Int(S_IFMT) == Int(S_IFREG),
              info.st_nlink == 1,             // no second name, live or otherwise
              info.st_uid == getuid(),
              info.st_size == off_t(original.count) else { return false }
        if let target = status(live.path), target.st_dev == info.st_dev, target.st_ino == info.st_ino {
            return false
        }
        guard readAllBytes(from: fd, expectedSize: info.st_size) == original else { return false }
        return makePrivate(candidate, fd: fd, initialInfo: info)
    }

    /// Applies owner-only permissions and backup exclusion, then reads both
    /// back. A copy we cannot make private is not a copy we may rely on.
    static func makePrivate(_ url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              Int(info.st_mode) & Int(S_IFMT) == Int(S_IFREG) else { return false }
        return makePrivate(url, fd: fd, initialInfo: info)
    }

    static func makePrivate(_ url: URL, fd: Int32, initialInfo: stat) -> Bool {
        if Int(initialInfo.st_mode) & 0o077 != 0 {
            _ = fchmod(fd, privateMode)
        }
        var after = stat()
        guard fstat(fd, &after) == 0,
              Int(after.st_mode) & Int(S_IFMT) == Int(S_IFREG),
              Int(after.st_mode) & 0o077 == 0,
              pathMatchesDescriptor(url.path, descriptorStat: after) else { return false }
        PrivateFiles.excludeFromBackup(url)
        guard PrivateFiles.isExcludedFromBackup(url) else { return false }
        return pathMatchesDescriptor(url.path, descriptorStat: after)
    }

    private static func pathMatchesDescriptor(_ path: String, descriptorStat: stat) -> Bool {
        guard let current = linkStatus(path) else { return false }
        return Int(current.st_mode) & Int(S_IFMT) == Int(S_IFREG)
            && current.st_dev == descriptorStat.st_dev
            && current.st_ino == descriptorStat.st_ino
    }

    // MARK: - Deleting

    /// Every directory entry named as a backup of `url`, of whatever type —
    /// not a stage, even one named after a backup. Nil if the directory
    /// exists but cannot be listed.
    static func backupEntries(of url: URL) -> [URL]? {
        entries(of: url) { $0.hasPrefix(url.lastPathComponent + backupMarker) && !$0.contains(stagingMarker) }
    }

    /// Every staging file of `url`. Writes are synchronous and single-writer,
    /// so any that exists between two operations was abandoned by a crash.
    ///
    /// Includes `history.json.damaged-<stamp>.staging-<uuid>`, the name a
    /// backup's stage had before all stages shared one namespace, so one left
    /// by that build is swept too rather than aged as a backup.
    static func stagingEntries(of url: URL) -> [URL]? {
        let name = url.lastPathComponent
        return entries(of: url) {
            $0.hasPrefix(name + stagingMarker)
                || ($0.hasPrefix(name + backupMarker) && $0.contains(stagingMarker))
        }
    }

    private static func entries(of url: URL, where matches: (String) -> Bool) -> [URL]? {
        let directory = url.deletingLastPathComponent()
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter(matches).sorted()
                .map { directory.appendingPathComponent($0) }
        } catch {
            return isAbsent(directory.path) ? [] : nil
        }
    }

    /// Removes the entry at `url` itself (a link, not what it points to).
    /// True only once nothing is left there.
    @discardableResult
    static func remove(_ url: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            // Fall through: "already gone" is success, anything else is not.
        }
        return isAbsent(url.path)
    }

    /// Removes `url`, every backup of it and every abandoned stage. True only
    /// if all of them are gone.
    static func removeWithBackups(_ url: URL) -> Bool {
        let liveGone = remove(url)
        return removeCopies(of: url) && liveGone
    }

    /// Removes every backup and staging file of `url`, leaving `url` itself.
    static func removeCopies(of url: URL) -> Bool {
        // Both, whatever the first one did.
        let stagesGone = removeAbandonedStages(of: url)
        let backupsGone = removeAll(backupEntries(of: url))
        return stagesGone && backupsGone
    }

    /// Removes every staging file of `url`. True only if none is left.
    static func removeAbandonedStages(of url: URL) -> Bool {
        removeAll(stagingEntries(of: url))
    }

    private static func removeAll(_ entries: [URL]?) -> Bool {
        guard let entries else { return false }
        return entries.map { remove($0) }.allSatisfy { $0 }
    }

    // MARK: - Replacing

    /// Replaces `url` with `data`, all or nothing: the bytes are written in
    /// full to an owner-only staging file beside it, flushed, and renamed over
    /// `url`. On failure `url` is as it was and no stage is left behind (and
    /// one left by a crash is swept by the next launch, Clear or retention
    /// pass, see `stagingURL(for:)`).
    ///
    /// Takes the place of `Data.write(options: .atomic)`, whose temporary file
    /// is named and placed where nothing here could find it again.
    static func replace(_ url: URL, with data: Data) -> Bool {
        let directory = url.deletingLastPathComponent()
        let stage = stagingURL(for: url)
        guard createExclusively(stage, with: data) == .created else { return false }
        // Attempted on the stage so the replacement normally arrives already
        // excluded. Not required here: if it did not take, the result can be
        // unexcluded until the caller's check on it, which reports a failure.
        PrivateFiles.excludeFromBackup(stage)
        guard rename(stage.path, url.path) == 0 else {
            remove(stage)
            return false
        }
        syncDirectory(directory)
        return true
    }

    /// Where a replacement of `destination` is staged: always
    /// `history.json.staging-<uuid>`, the live file's own namespace, even when
    /// the destination is one of its backups (`history.json.damaged-…`).
    static func stagingURL(for destination: URL) -> URL {
        var owner = destination.lastPathComponent
        if let marker = owner.range(of: backupMarker) { owner = String(owner[..<marker.lowerBound]) }
        return destination.deletingLastPathComponent()
            .appendingPathComponent(owner + stagingMarker + UUID().uuidString)
    }

    /// Makes a rename durable. Best effort: the data itself is already synced.
    private static func syncDirectory(_ directory: URL) {
        let descriptor = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        _ = fsync(descriptor)
        _ = close(descriptor)
    }

    // MARK: - Low level

    private enum CreateResult { case created, exists, failed }

    /// Creates `url` owner-only, refusing an existing entry or a link, and
    /// writes all of `data` to it. A partial file is removed.
    private static func createExclusively(_ url: URL, with data: Data) -> CreateResult {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, privateMode)
        guard descriptor >= 0 else { return errno == EEXIST ? .exists : .failed }
        var written = 0
        let complete = data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return true }
            while written < buffer.count {
                let count = write(descriptor, base + written, buffer.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                // No progress and no error: give up rather than spin.
                if count == 0 { return false }
                written += count
            }
            return true
        }
        let synced = fsync(descriptor) == 0
        let closed = close(descriptor) == 0
        guard complete, synced, closed else {
            _ = unlink(url.path)
            return .failed
        }
        return .created
    }

    /// Opens `url` with `O_NONBLOCK` so a FIFO or device node never hangs,
    /// verifies `fstat` reports a regular file, and reads all bytes from `fd`.
    static func readRegularFile(at url: URL, followSymlinks: Bool) -> Data? {
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followSymlinks ? 0 : O_NOFOLLOW)
        let fd = open(url.path, flags)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              Int(info.st_mode) & Int(S_IFMT) == Int(S_IFREG) else { return nil }
        return readAllBytes(from: fd, expectedSize: info.st_size)
    }

    private static func readAllBytes(from fd: Int32, expectedSize: off_t) -> Data? {
        guard expectedSize >= 0 else { return nil }
        var data = Data()
        if let capacity = Int(exactly: expectedSize), capacity > 0 {
            data.reserveCapacity(min(capacity, 16 * 1024 * 1024))
        }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { rawBuffer in
                read(fd, rawBuffer.baseAddress, rawBuffer.count)
            }
            if count == 0 {
                return data
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return nil
            }
            data.append(buffer, count: count)
        }
    }

    static func linkStatus(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    private static func status(_ path: String) -> stat? {
        var info = stat()
        return stat(path, &info) == 0 ? info : nil
    }

    /// Absent means `lstat` says no such entry — not merely that a lookup failed.
    static func isAbsent(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) != 0 && errno == ENOENT
    }

    static func timestampFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter
    }

    static func timestamp(_ date: Date) -> String {
        timestampFormatter().string(from: date)
    }
}
