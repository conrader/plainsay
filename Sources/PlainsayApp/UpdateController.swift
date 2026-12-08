import Foundation
import Observation
import PlainsayCore
import Sparkle
import SwiftUI

/// Minimal seam over Sparkle's updater so `UpdateController`'s Observation
/// tracking can be unit-tested without launching a real Sparkle updater.
@MainActor
protocol UpdateDriver: AnyObject {
    var canCheckForUpdates: Bool { get }
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    var lastUpdateCheckDate: Date? { get }
    func checkForUpdates()
    func observeCanCheckForUpdates(_ onChange: @escaping @MainActor (Bool) -> Void) -> AnyObject
    func observeLastUpdateCheckDate(_ onChange: @escaping @MainActor (Date?) -> Void) -> AnyObject
}

@MainActor
private final class SparkleUpdateDriver: UpdateDriver {
    private let controller: SPUStandardUpdaterController

    init() {
        // Start the updater explicitly rather than via `startingUpdater: true`:
        // `SPUStandardUpdaterController.startUpdater` pops up a blocking modal
        // NSAlert on failure (e.g. unbundled dev runs), whereas `updater.start()`
        // returns an error we can log while leaving `canCheckForUpdates == false`.
        // SUEnableAutomaticChecks in Info.plist still defaults scheduled checks
        // on — outside the App Store, opt-out beats opt-in.
        controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        do {
            try controller.updater.start()
        } catch {
            Log.pipeline.error("Sparkle updater failed to start: \(error.localizedDescription, privacy: .public)")
        }
    }

    var canCheckForUpdates: Bool { controller.updater.canCheckForUpdates }

    var automaticallyChecksForUpdates: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { controller.updater.automaticallyDownloadsUpdates }
        set { controller.updater.automaticallyDownloadsUpdates = newValue }
    }

    var lastUpdateCheckDate: Date? { controller.updater.lastUpdateCheckDate }

    func checkForUpdates() {
        controller.updater.checkForUpdates()
    }

    func observeCanCheckForUpdates(_ onChange: @escaping @MainActor (Bool) -> Void) -> AnyObject {
        // Sparkle exposes this via KVO; returning the token lets
        // UpdateController keep observation alive for its lifetime. Read the
        // live property on the main actor rather than capturing `change.newValue`
        // so out-of-order async tasks cannot overwrite newer state with a stale value.
        controller.updater.observe(
            \.canCheckForUpdates,
            options: [.new]
        ) { @Sendable [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                onChange(self.controller.updater.canCheckForUpdates)
            }
        }
    }

    func observeLastUpdateCheckDate(_ onChange: @escaping @MainActor (Date?) -> Void) -> AnyObject {
        controller.updater.observe(
            \.lastUpdateCheckDate,
            options: [.new]
        ) { @Sendable [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                onChange(self.controller.updater.lastUpdateCheckDate)
            }
        }
    }
}

/// Software updates, via Sparkle.
///
/// Plainsay is distributed outside the App Store, so nothing updates it unless
/// the app does it itself. Without this, a fix ships and the people running the
/// broken build never hear about it.
@MainActor
@Observable
final class UpdateController {
    @ObservationIgnored private let driver: any UpdateDriver
    @ObservationIgnored private var canCheckObservation: AnyObject?
    @ObservationIgnored private var lastCheckDateObservation: AnyObject?

    /// Mirrors Sparkle's own gate so the menu item can disable itself while a
    /// check is already running.
    private(set) var canCheck = true

    /// Mirrors Sparkle's `lastUpdateCheckDate` so SwiftUI observes updates
    /// when a manual or scheduled check finishes.
    private(set) var lastCheckDate: Date?

    convenience init() {
        self.init(driver: SparkleUpdateDriver())
    }

    init(driver: any UpdateDriver) {
        self.driver = driver
        canCheck = driver.canCheckForUpdates
        lastCheckDate = driver.lastUpdateCheckDate
        canCheckObservation = driver.observeCanCheckForUpdates { [weak self] newValue in
            guard let self else { return }
            if self.canCheck != newValue {
                self.canCheck = newValue
            }
            let updatedDate = self.driver.lastUpdateCheckDate
            if self.lastCheckDate != updatedDate {
                self.lastCheckDate = updatedDate
            }
        }
        lastCheckDateObservation = driver.observeLastUpdateCheckDate { [weak self] updatedDate in
            guard let self else { return }
            if self.lastCheckDate != updatedDate {
                self.lastCheckDate = updatedDate
            }
        }
    }

    /// The user asked. Always shows UI, including "you're up to date".
    func checkForUpdates() {
        guard canCheck, driver.canCheckForUpdates else { return }
        driver.checkForUpdates()
    }

    var automaticallyChecks: Bool {
        get {
            access(keyPath: \.automaticallyChecks)
            return driver.automaticallyChecksForUpdates
        }
        set {
            withMutation(keyPath: \.automaticallyChecks) {
                driver.automaticallyChecksForUpdates = newValue
            }
        }
    }

    /// Whether a found update is downloaded and installed without asking.
    /// SUAutomaticallyUpdate in Info.plist defaults this on; Sparkle only
    /// honors it while automatic checks are on.
    var automaticallyInstalls: Bool {
        get {
            access(keyPath: \.automaticallyInstalls)
            return driver.automaticallyDownloadsUpdates
        }
        set {
            withMutation(keyPath: \.automaticallyInstalls) {
                driver.automaticallyDownloadsUpdates = newValue
            }
        }
    }

    /// Human-readable time of the last check, for the settings screen.
    var lastCheckDescription: String {
        guard let date = lastCheckDate else {
            return Localization.appString("updates.never", fallback: "Never")
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    var currentVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}
