import Foundation

extension DictationCoordinator {
    @discardableResult
    public func ensureHotkeysStarted(
        accessibilityGranted: Bool = Permission.accessibility.isGranted,
        inputMonitoringGranted: Bool = Permission.inputMonitoring.isGranted
    ) -> Bool {
        if hotkeys.isRunning {
            clearHotkeyError()
            return true
        }
        do {
            if let startHotkeysOverride {
                try startHotkeysOverride()
            } else {
                try hotkeys.start()
            }
            clearHotkeyError()
            return true
        } catch {
            guard accessibilityGranted && inputMonitoringGranted else {
                Log.pipeline.info("hotkey monitor deferred until Accessibility and Input Monitoring are granted")
                clearHotkeyError()
                return false
            }
            Log.pipeline.error("hotkey monitor failed to start: \(error.localizedDescription, privacy: .public)")
            hotkeyErrorMessage = error.localizedDescription
            lastErrorMessage = error.localizedDescription
            lastErrorCameFromModelLoad = false
            lastErrorCameFromHotkey = true
            return false
        }
    }

    private func clearHotkeyError() {
        hotkeyErrorMessage = nil
        guard lastErrorCameFromHotkey else { return }
        lastErrorMessage = nil
        lastErrorCameFromHotkey = false
    }

    /// Cancels any in-progress capture before the Mac sleeps so the recorder
    /// is never stranded across sleep and system output is unmuted promptly.
    public func handleSystemWillSleep() {
        hotkeys.resetTransientState()
        guard phase == .recording else { return }
        Log.pipeline.info("system going to sleep mid-recording — cancelling dictation")
        _ = cancelDictation()
    }
}
