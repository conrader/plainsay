import AppKit
import SwiftUI
import PlainsayCore

/// Owns first-run setup independently from Settings so closing the assistant
/// can never accidentally count as completing it.
@MainActor
final class SetupAssistantWindowController: NSObject, NSWindowDelegate {
    private let settings: PlainsaySettings
    private let coordinator: DictationCoordinator
    private let permissionStatus: PermissionStatus
    private let voiceEnrollment: VoiceEnrollment
    private let onSpeechConfirmed: @MainActor (Bool) -> Void
    private let makeWindow: @MainActor (@escaping @MainActor () -> Void) -> any ManagedWindow
    private let activateApp: @MainActor () -> Void
    private let restoreAccessoryPolicy: @MainActor () -> Void
    private(set) var window: (any ManagedWindow)?

    init(
        settings: PlainsaySettings,
        coordinator: DictationCoordinator,
        permissionStatus: PermissionStatus,
        voiceEnrollment: VoiceEnrollment,
        onSpeechConfirmed: @escaping @MainActor (Bool) -> Void,
        makeWindow: (@MainActor (@escaping @MainActor () -> Void) -> any ManagedWindow)? = nil,
        activateApp: @escaping @MainActor () -> Void = { NSApp?.activate(ignoringOtherApps: true) },
        restoreAccessoryPolicy: @escaping @MainActor () -> Void = { _ = NSApp?.setActivationPolicy(.accessory) }
    ) {
        self.settings = settings
        self.coordinator = coordinator
        self.permissionStatus = permissionStatus
        self.voiceEnrollment = voiceEnrollment
        self.onSpeechConfirmed = onSpeechConfirmed
        self.makeWindow = makeWindow ?? { onFinish in
            // What used to be one crowded Speech step (plan cards, the
            // on-device model list, languages, and editing all on one page,
            // forcing scrolling no other step needed) is now three steps —
            // Speech, Configure, Refine — each sized to fit at this height
            // without scrolling on any display this app's macOS 15+
            // requirement runs on.
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 780),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = Localization.appString("window.setupTitle", fallback: "Set Up Plainsay")
            window.contentView = NSHostingView(
                rootView: SetupAssistantView(
                    settings: settings,
                    coordinator: coordinator,
                    permissionStatus: permissionStatus,
                    voiceEnrollment: voiceEnrollment,
                    onSpeechConfirmed: onSpeechConfirmed,
                    onFinish: onFinish
                )
            )
            window.minSize = NSSize(width: 700, height: 660)
            window.setContentSize(NSSize(width: 760, height: 780))
            window.isReleasedWhenClosed = false
            window.center()
            return window
        }
        self.activateApp = activateApp
        self.restoreAccessoryPolicy = restoreAccessoryPolicy
    }

    func show() {
        settings.onboardingWasPresented = true

        if window == nil {
            let window = makeWindow { [weak self] in self?.finish() }
            window.delegate = self
            self.window = window
        }

        activateApp()
        if let window, window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window?.makeKeyAndOrderFront(nil)
    }

    func finish() {
        settings.onboardingVersion = PlainsaySettings.currentOnboardingVersion
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as AnyObject?, closing === window else { return }
        // Closing before the final page remains incomplete. Reaching Ready or
        // pressing Done persists the version, so the assistant will not come
        // back merely because its red window control was used.
        window?.delegate = nil
        window = nil
        restoreAccessoryPolicy()
    }
}
