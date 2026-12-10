import CoreAudio
import Foundation

/// Silences the Mac's speakers while a dictation is being recorded.
///
/// Injectable so tests never touch the output of the machine running them.
@MainActor
public protocol SystemOutputMuting: AnyObject {
    func mute()
    /// Undoes `mute()`. Safe to call when nothing was muted.
    func restore()
}

/// Mutes the default output device through CoreAudio, not by pausing players:
/// a play/pause key toggles, so it would *start* music for anyone who had
/// none playing, and it does nothing for a browser tab or a call.
@MainActor
public final class SystemOutputMute: SystemOutputMuting {
    struct Backend: Sendable {
        let defaultOutputDevice: @Sendable () -> AudioDeviceID?
        let isDevicePresent: @Sendable (AudioDeviceID) -> Bool
        let isMuted: @Sendable (AudioDeviceID) -> Bool?
        let setMuted: @Sendable (Bool, AudioDeviceID) -> Bool

        static let coreAudio = Backend(
            defaultOutputDevice: { SystemOutputMute.defaultOutputDevice() },
            isDevicePresent: { SystemOutputMute.isDevicePresent($0) },
            isMuted: { SystemOutputMute.isMuted($0) },
            setMuted: { SystemOutputMute.setMuted($0, $1) }
        )
    }

    /// The device we muted, so the same one is unmuted even if the default
    /// output changes mid-dictation (headphones plugged in, AirPods connect).
    /// `nonisolated(unsafe)` because mutations happen only on `@MainActor`,
    /// while `deinit` reads it exclusively when no other references remain.
    private nonisolated(unsafe) var mutedDevice: AudioDeviceID?
    private let backend: Backend

    public init() {
        self.backend = .coreAudio
    }

    init(backend: Backend) {
        self.backend = backend
    }

    deinit {
        if let device = mutedDevice {
            mutedDevice = nil
            _ = backend.setMuted(false, device)
        }
    }

    public func mute() {
        guard mutedDevice == nil, let device = backend.defaultOutputDevice() else { return }
        // Already muted by the user: leave it, and leave it muted afterwards.
        guard backend.isMuted(device) == false else { return }
        guard backend.setMuted(true, device) else {
            // shortcut: devices without a settable mute (some HDMI/USB outputs) are left playing, add a volume fallback if anyone asks.
            Log.audio.info("default output has no settable mute; leaving it playing")
            return
        }
        mutedDevice = device
    }

    public func restore() {
        guard let device = mutedDevice else { return }
        if backend.setMuted(false, device) {
            mutedDevice = nil
        } else if backend.isMuted(device) == false || !backend.isDevicePresent(device) {
            mutedDevice = nil
        } else {
            Log.audio.error("could not unmute the output muted for dictation")
        }
    }

    private nonisolated static func makeMuteAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private nonisolated static func defaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        )
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private nonisolated static func isDevicePresent(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(device, &address) else { return false }
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive)
        if status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError {
            return false
        }
        guard status == noErr else { return true }
        return alive != 0
    }

    private nonisolated static func isMuted(_ device: AudioDeviceID) -> Bool? {
        var address = makeMuteAddress()
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    private nonisolated static func setMuted(_ muted: Bool, _ device: AudioDeviceID) -> Bool {
        var address = makeMuteAddress()
        var settable = DarwinBoolean(false)
        guard AudioObjectHasProperty(device, &address),
              AudioObjectIsPropertySettable(device, &address, &settable) == noErr,
              settable.boolValue
        else { return false }
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(
            device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value
        ) == noErr
    }
}
