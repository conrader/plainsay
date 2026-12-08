import AppKit
import SwiftUI
import PlainsayCore

/// Minimal seam over `NSWindow` so window-controller lifecycle (deminiaturize,
/// close teardown, dictation replacement) can be tested headless without a
/// WindowServer session.
@MainActor
protocol ManagedWindow: AnyObject {
    var isMiniaturized: Bool { get }
    var isVisible: Bool { get }
    var delegate: (any NSWindowDelegate)? { get set }
    func deminiaturize(_ sender: Any?)
    func makeKeyAndOrderFront(_ sender: Any?)
    func close()
}

extension NSWindow: ManagedWindow {}

/// Owns the settings window directly rather than using SwiftUI's `Settings`
/// scene.
///
/// The scene's `showSettingsWindow:` action needs a responder chain to travel
/// up, and a menu-bar-only app has no main window to provide one — so the
/// action silently finds no target and nothing opens. An `NSWindow` we hold
/// ourselves always works.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let settings: PlainsaySettings
    private let coordinator: DictationCoordinator
    private let permissionStatus: PermissionStatus
    private let updates: UpdateController
    private let voiceEnrollment: VoiceEnrollment
    private let makeWindow: @MainActor () -> any ManagedWindow
    private let activateApp: @MainActor () -> Void
    private let restoreAccessoryPolicy: @MainActor () -> Void
    private(set) var window: (any ManagedWindow)?

    init(
        settings: PlainsaySettings,
        coordinator: DictationCoordinator,
        permissionStatus: PermissionStatus,
        updates: UpdateController,
        voiceEnrollment: VoiceEnrollment,
        makeWindow: (@MainActor () -> any ManagedWindow)? = nil,
        activateApp: @escaping @MainActor () -> Void = { NSApp?.activate(ignoringOtherApps: true) },
        restoreAccessoryPolicy: @escaping @MainActor () -> Void = { _ = NSApp?.setActivationPolicy(.accessory) }
    ) {
        self.settings = settings
        self.coordinator = coordinator
        self.permissionStatus = permissionStatus
        self.updates = updates
        self.voiceEnrollment = voiceEnrollment
        self.makeWindow = makeWindow ?? {
            let window = NSWindow(
                // Five tabs need the width; below ~600pt the toolbar collapses
                // them into an overflow menu. Resizable so the history list is
                // usable when it fills up.
                contentRect: NSRect(x: 0, y: 0, width: 660, height: 520),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.contentMinSize = NSSize(width: 660, height: 460)
            window.title = Localization.appString("window.settingsTitle", fallback: "Plainsay Settings")
            window.contentView = NSHostingView(
                rootView: SettingsView(
                    settings: settings,
                    coordinator: coordinator,
                    permissionStatus: permissionStatus,
                    updates: updates,
                    voiceEnrollment: voiceEnrollment
                )
            )
            window.isReleasedWhenClosed = false
            window.center()
            return window
        }
        self.activateApp = activateApp
        self.restoreAccessoryPolicy = restoreAccessoryPolicy
    }

    func show() {
        if window == nil {
            let window = makeWindow()
            window.delegate = self
            self.window = window
        }

        // An accessory app has to ask for focus explicitly, or the window opens
        // behind whatever the user is looking at. If the window was minimized,
        // `makeKeyAndOrderFront` alone leaves it in the Dock.
        activateApp()
        if let window, window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as AnyObject?, closing === window else { return }
        // Release the closed window so its SwiftUI view hierarchy (including
        // Permissions polling) tears down cleanly and reopening picks up any
        // interface-language change in the window title.
        window?.delegate = nil
        window = nil
        // Drop back out of the way; this app has no business holding focus.
        restoreAccessoryPolicy()
    }
}
