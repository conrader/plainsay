#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import AppKit
import CoreGraphics
import Foundation
import Observation
import Testing
@testable import PlainsayCore

@Suite("Core history, private files, paste target, and hotkey hardening")
@MainActor
struct CoreHistoryPasteHardeningTests {
    private let day: TimeInterval = 24 * 60 * 60
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    nonisolated private static let notRoot = getuid() != 0

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("plainsay-hardening-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            _ = chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        try body(dir)
    }

    private func mode(_ url: URL) throws -> Int {
        try #require(
            (FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        )
    }

    private func record(_ text: String, age: TimeInterval = 0, duration: Double = 1) -> TranscriptRecord {
        TranscriptRecord(
            date: fixedNow.addingTimeInterval(-age),
            text: text,
            rawText: text,
            outcome: .inserted,
            durationSeconds: duration,
            targetApp: "com.example.app"
        )
    }

    // MARK: - PrivateFiles symlink & type guards

    @Test("PrivateFiles refuses file symlinks without modifying the target")
    func privateFilesRefusesFileSymlink() throws {
        try withDirectory { dir in
            let target = dir.appendingPathComponent("target.txt")
            try Data("secret".utf8).write(to: target)
            #expect(chmod(target.path, 0o644) == 0)

            let link = dir.appendingPathComponent("link.txt")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

            #expect(!PrivateFiles.restrictToOwner(link, isDirectory: false))
            #expect(!PrivateFiles.excludeFromBackup(link))
            #expect(!PrivateFiles.isExcludedFromBackup(link))
            #expect(!PrivateFiles.protectWrittenFile(link))
            #expect(try mode(target) == 0o644)
        }
    }

    @Test("PrivateFiles refuses directory symlinks and mismatched entry types")
    func privateFilesRefusesDirectorySymlinkAndMismatchedType() throws {
        try withDirectory { dir in
            let targetDir = dir.appendingPathComponent("target-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            #expect(chmod(targetDir.path, 0o755) == 0)

            let dirLink = dir.appendingPathComponent("dir-link")
            try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: targetDir)

            PrivateFiles.makePrivateDirectory(at: dirLink)
            #expect(!PrivateFiles.restrictToOwner(dirLink, isDirectory: true))
            #expect(try mode(targetDir) == 0o755)

            let file = dir.appendingPathComponent("regular.txt")
            try Data("data".utf8).write(to: file)
            #expect(!PrivateFiles.restrictToOwner(file, isDirectory: true))
            #expect(!PrivateFiles.restrictToOwner(targetDir, isDirectory: false))
            #expect(PrivateFiles.protectWrittenFile(file))
            #expect(try mode(file) == 0o600)
        }
    }

    // MARK: - TranscriptHistory edge cases

    @Test("Non-finite or negative maxAge normalizes to nil without wiping history")
    func invalidMaxAgeDoesNotWipeHistory() throws {
        try withDirectory { dir in
            for invalid in [TimeInterval.nan, .infinity, -.infinity, -1, -day] {
                let history = TranscriptHistory(
                    limit: 100,
                    maxAge: invalid,
                    isEnabled: true,
                    directory: dir,
                    now: { [fixedNow] in fixedNow },
                    backUp: { HistoryFile.backUp($0, original: $1, now: $2) }
                )
                #expect(history.maxAge == nil)
            }

            let history = TranscriptHistory(
                limit: 100,
                maxAge: 30 * day,
                isEnabled: true,
                directory: dir,
                now: { [fixedNow] in fixedNow },
                backUp: { HistoryFile.backUp($0, original: $1, now: $2) }
            )
            history.add(record("keep me", age: 5 * day))
            #expect(history.records.count == 1)

            let stage = dir.appendingPathComponent("history.json" + HistoryFile.stagingMarker + "leftover")
            try Data("stale".utf8).write(to: stage)
            history.maxAge = .nan
            #expect(history.maxAge == nil)
            #expect(history.records.map(\.text) == ["keep me"])
            #expect(!FileManager.default.fileExists(atPath: stage.path))

            final class ObservationFlag: @unchecked Sendable {
                var fired = false
            }
            for invalid: TimeInterval in [.infinity, -.infinity, -10, .nan] {
                let flag = ObservationFlag()
                withObservationTracking {
                    _ = history.maxAge
                } onChange: {
                    flag.fired = true
                }
                history.maxAge = invalid
                #expect(!flag.fired)
                #expect(history.maxAge == nil)
                #expect(history.records.map(\.text) == ["keep me"])
            }
        }
    }

    @Test("Non-finite or negative record durationSeconds clamps safely so JSON save succeeds")
    func nonFiniteDurationDoesNotBreakSave() throws {
        try withDirectory { dir in
            let history = TranscriptHistory(
                limit: 100,
                maxAge: nil,
                isEnabled: true,
                directory: dir,
                now: { [fixedNow] in fixedNow },
                backUp: { HistoryFile.backUp($0, original: $1, now: $2) }
            )
            for badDuration in [Double.nan, .infinity, -.infinity, -3.5] {
                history.add(record("dur \(badDuration)", duration: badDuration))
            }
            #expect(!history.saveFailed)
            #expect(!history.unsavedInMemory)
            #expect(history.records.allSatisfy { $0.durationSeconds == 0 })

            let reopened = TranscriptHistory(directory: dir)
            #expect(reopened.records.count == 4)
        }
    }

    @Test("Negative limit clamps to zero without crashing")
    func negativeLimitDoesNotCrash() throws {
        try withDirectory { dir in
            let history = TranscriptHistory(
                limit: -5,
                maxAge: nil,
                isEnabled: true,
                directory: dir,
                now: { [fixedNow] in fixedNow },
                backUp: { HistoryFile.backUp($0, original: $1, now: $2) }
            )
            history.add(record("entry"))
            #expect(history.records.isEmpty)
        }
    }

    @Test("Re-enabling history after a failed off-switch purge retries deleting stale files",
          .enabled(if: notRoot, "root ignores directory modes"))
    func reenableAfterFailedPurgeCleansLeftovers() throws {
        try withDirectory { dir in
            let history = TranscriptHistory(
                limit: 100,
                maxAge: nil,
                isEnabled: true,
                directory: dir,
                now: { [fixedNow] in fixedNow },
                backUp: { HistoryFile.backUp($0, original: $1, now: $2) }
            )
            history.add(record("sensitive dictation"))
            let fileURL = dir.appendingPathComponent("history.json")
            #expect(FileManager.default.fileExists(atPath: fileURL.path))

            #expect(chmod(dir.path, 0o500) == 0)
            #expect(!history.setEnabled(false))
            #expect(history.deletionFailed)
            #expect(FileManager.default.fileExists(atPath: fileURL.path))

            // Even if re-enabling initially fails to purge while dir is still read-only,
            // calling setEnabled(true) / applyPolicy again after recovery must retry the purge.
            #expect(!history.setEnabled(true))
            #expect(history.isEnabled)
            #expect(history.deletionFailed)
            #expect(FileManager.default.fileExists(atPath: fileURL.path))

            #expect(chmod(dir.path, 0o700) == 0)
            #expect(history.applyPolicy(isEnabled: true, maxAge: nil))
            #expect(history.isEnabled)
            #expect(!history.deletionFailed)
            #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        }
    }

    // MARK: - EphemeralDictation lifetime guards

    @Test("EphemeralDictation rejects non-finite or non-positive lifetimes without crashing or leaking text")
    func ephemeralInvalidLifetimeDoesNotCrashOrLeak() {
        for badLifetime in [TimeInterval.nan, .infinity, -.infinity, 0, -10] {
            let ephemeral = EphemeralDictation(lifetime: badLifetime, now: { [fixedNow] in fixedNow })
            ephemeral.set("private secret")
            #expect(ephemeral.text == nil)
            #expect(!ephemeral.hasText)
            #expect(ephemeral.expiresAt == nil)
        }

        // Huge finite lifetime clamps the Task.sleep duration without trapping Duration.seconds.
        let huge = EphemeralDictation(lifetime: 1e20, now: { [fixedNow] in fixedNow })
        huge.set("still works")
        #expect(huge.text == "still works")
        huge.wipe()
        #expect(huge.text == nil)
    }

    // MARK: - FocusedWindow timeout and invalid PID guards

    @Test("FocusedWindow rejects non-positive or non-finite timeouts and invalid PIDs safely")
    func focusedWindowGuards() {
        let current = NSRunningApplication.current
        #expect(FocusedWindow.defaultMessagingTimeout.isFinite)
        #expect(FocusedWindow.defaultMessagingTimeout > 0)
        for badTimeout in [Float(0), -1, .nan, .infinity, -.infinity] {
            #expect(FocusedWindow.accessibilityFrame(of: current, messagingTimeout: badTimeout) == nil)
            #expect(FocusedWindow.title(of: current, messagingTimeout: badTimeout) == nil)
        }
        // Valid calls on the current process must never crash regardless of AX state.
        _ = FocusedWindow.title(of: current)
        _ = FocusedWindow.accessibilityFrame(of: current, messagingTimeout: 0.25)
    }

    // MARK: - TranslationHotkey modifier matching

    @Test("TranslationHotkey respects required flags outside the basic four modifiers")
    func translationHotkeyChecksRequiredSecondaryFn() {
        let chord = TranslationHotkey(
            keyCode: 17,
            requiredFlags: [.maskControl, .maskCommand, .maskSecondaryFn]
        )
        let withoutFn: CGEventFlags = [.maskControl, .maskCommand]
        let withFn: CGEventFlags = [.maskControl, .maskCommand, .maskSecondaryFn]
        let withExtraShift: CGEventFlags = [.maskControl, .maskCommand, .maskSecondaryFn, .maskShift]

        #expect(!chord.matches(flags: withoutFn.rawValue))
        #expect(chord.matches(flags: withFn.rawValue))
        #expect(!chord.matches(flags: withExtraShift.rawValue))
    }
}
