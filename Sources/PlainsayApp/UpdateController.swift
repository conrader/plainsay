import Foundation
import Observation
import PlainsayCore
import Sparkle
import SwiftUI

/// Software updates, via Sparkle.
///
/// Plainsay is distributed outside the App Store, so nothing updates it unless
/// the app does it itself. Without this, a fix ships and the people running the
/// broken build never hear about it.
@MainActor
@Observable
final class UpdateController {
    private let updater: SPUStandardUpdaterController
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?

    /// Mirrors Sparkle's own gate so the menu item can disable itself while a
    /// check is already running.
    private(set) var canCheck = true

    init() {
        // `startingUpdater: true` begins the scheduled-check timer.
        // SUEnableAutomaticChecks in Info.plist defaults this on — outside
        // the App Store, this is the only way a fix reaches anyone, so
        // opt-out (a Settings toggle, bound to `automaticallyChecks` below)
        // beats opt-in here, not the reverse.
        updater = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        observeCanCheck()
    }

    /// The user asked. Always shows UI, including "you're up to date".
    func checkForUpdates() {
        updater.updater.checkForUpdates()
    }

    var automaticallyChecks: Bool {
        get { updater.updater.automaticallyChecksForUpdates }
        set { updater.updater.automaticallyChecksForUpdates = newValue }
    }

    /// Whether a found update is downloaded and installed without asking.
    /// SUAutomaticallyUpdate in Info.plist defaults this on; Sparkle only
    /// honors it while automatic checks are on.
    var automaticallyInstalls: Bool {
        get { updater.updater.automaticallyDownloadsUpdates }
        set { updater.updater.automaticallyDownloadsUpdates = newValue }
    }

    /// Human-readable time of the last check, for the settings screen.
    var lastCheckDescription: String {
        guard let date = updater.updater.lastUpdateCheckDate else {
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

    private func observeCanCheck() {
        // Sync initial value immediately on init so menu state is accurate
        // before the first asynchronous KVO callback arrives.
        canCheck = updater.updater.canCheckForUpdates
        // Sparkle exposes this via KVO; storing the token keeps observation
        // alive for UpdateController's lifetime and invalidates on deinit.
        canCheckObservation = updater.updater.observe(
            \.canCheckForUpdates,
            options: [.new]
        ) { @Sendable [weak self] _, change in
            let observed = change.newValue
            Task { @MainActor [weak self] in
                guard let self else { return }
                let newValue = observed ?? self.updater.updater.canCheckForUpdates
                if self.canCheck != newValue {
                    self.canCheck = newValue
                }
            }
        }
    }
}
