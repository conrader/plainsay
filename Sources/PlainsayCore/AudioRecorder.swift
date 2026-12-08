// The macOS 15 AVFAudio SDK predates Swift sendability annotations. Access to
// these objects is confined to the main actor or the explicitly serial audio
// tap processor below.
#if canImport(Accelerate)
import Accelerate
#endif
import AppKit
@preconcurrency import AVFoundation
import CoreAudio
import Foundation

public enum AudioRecorderError: LocalizedError {
    case microphoneDenied
    case noInputDevice
    case converterUnavailable(sampleRate: Double)
    case engineFailed(String)

    public var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            Localization.coreString(
                "audio.microphoneDenied",
                fallback: "Microphone access denied. Enable it in System Settings › Privacy & Security › Microphone."
            )
        case .noInputDevice:
            Localization.coreString("audio.noInputDevice", fallback: "No audio input device available.")
        case .converterUnavailable(let sampleRate):
            Localization.coreFormat(
                "audio.converterUnavailable", fallback: "Cannot convert audio from %@Hz to 16kHz mono.",
                String(sampleRate)
            )
        case .engineFailed(let message):
            Localization.coreFormat("audio.engineFailed", fallback: "Audio engine failed: %@", message)
        }
    }
}

/// Local speech models expect 16kHz mono float samples; hardware rarely provides them directly.
public let whisperSampleRate: Double = 16_000

/// Owns the converter and output buffer used on the realtime audio thread.
///
/// Unchecked `Sendable` because it is only ever touched from CoreAudio's tap
/// callback, which is serial. Nothing else may call `process`.
final class AudioTapProcessor: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let outputBuffer: AVAudioPCMBuffer
    private let sink: AudioSampleSink

    init?(inputFormat: AVAudioFormat, targetFormat: AVAudioFormat, sink: AudioSampleSink, maxInputFrames: AVAudioFrameCount) {
        guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0,
              targetFormat.sampleRate.isFinite, targetFormat.sampleRate > 0,
              let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        else { return nil }
        // Downsampling only shrinks the frame count, but reserve the input size
        // anyway so an upsampling input device cannot overrun the buffer.
        let ratio = targetFormat.sampleRate / inputFormat.sampleRate
        let scaled = Double(maxInputFrames) * max(1, ratio)
        guard scaled.isFinite, scaled + 1024 <= Double(AVAudioFrameCount.max) else { return nil }
        let capacity = AVAudioFrameCount(scaled) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }

        self.converter = converter
        self.outputBuffer = output
        self.sink = sink
    }

    /// Upper bounds on converter drain iterations so a misbehaving CoreAudio
    /// converter can never spin forever on the realtime audio thread.
    private static let maxProcessDrainIterations = 1024
    private static let maxFinishDrainIterations = 64

    func process(_ input: AVAudioPCMBuffer) {
        guard input.frameLength > 0 else { return }

        var consumed = false
        for _ in 0..<Self.maxProcessDrainIterations {
            outputBuffer.frameLength = 0

            var error: NSError?
            let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return input
            }

            if status == .error || error != nil {
                return
            }

            if let channel = outputBuffer.floatChannelData?[0], outputBuffer.frameLength > 0 {
                sink.append(channel, count: Int(outputBuffer.frameLength))
            }

            // CoreAudio treats `installTap`'s bufferSize as a hint and may deliver
            // larger buffers than `maxInputFrames` (or upsampling may exceed
            // `outputBuffer.frameCapacity`). Drain every remaining chunk from the
            // converter without allocating on the realtime thread.
            guard status == .haveData, outputBuffer.frameLength > 0 else {
                return
            }
        }
    }

    /// Flushes any tail frames buffered inside `AVAudioConverter` at stop time.
    /// Must only be called after the tap has been removed and the engine stopped.
    func finish() {
        for _ in 0..<Self.maxFinishDrainIterations {
            outputBuffer.frameLength = 0

            var error: NSError?
            let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }

            if status == .error || error != nil {
                return
            }

            if let channel = outputBuffer.floatChannelData?[0], outputBuffer.frameLength > 0 {
                sink.append(channel, count: Int(outputBuffer.frameLength))
            }

            guard status == .haveData, outputBuffer.frameLength > 0 else {
                return
            }
        }
    }
}

/// Microphone capture, behind a protocol so the pipeline can be driven by a
/// fake in tests without touching CoreAudio.
@MainActor
public protocol AudioRecording: AnyObject {
    var isRecording: Bool { get }
    /// 0...1, for the HUD meter.
    var normalizedLevel: Float { get }
    var elapsed: TimeInterval { get }
    /// Becomes true at the capture boundary, before another audio callback has
    /// to discard samples. The coordinator turns this into an automatic stop.
    var hasReachedMaximumDuration: Bool { get }
    /// Whether the same tail-speech check used at stop still hears speech.
    var isEndingMidSpeech: Bool { get }

    func start() throws
    /// Stops and returns the recording as 16kHz mono floats.
    @discardableResult func stop() -> [Float]
    /// Stops and throws the audio away.
    func cancel()
    /// Everything captured so far, without stopping. Safe to call repeatedly
    /// mid-recording — for a live transcription preview, not for `stop()`.
    func peek() -> [Float]
}

public extension AudioRecording {
    /// Custom recorders that are not duration-bounded remain compatible; the
    /// production `AudioRecorder` overrides this with its sample-buffer state.
    var hasReachedMaximumDuration: Bool { false }

    /// Keeps custom recorders compatible; the production recorder reads only
    /// the tail instead of copying the whole recording on each grace poll.
    var isEndingMidSpeech: Bool { AudioRecorder.endedMidSpeech(peek()) }
}

/// Captures microphone audio as 16kHz mono float samples.
@MainActor
public final class AudioRecorder: AudioRecording {
    public static let maximumDuration: TimeInterval = 10 * 60

    public private(set) var isRecording = false

    /// Rebuilt whenever the audio hardware changes underneath us.
    ///
    /// `AVAudioEngine` binds to the input device it saw when its `inputNode`
    /// was first touched. If the default input changes afterwards — headphones
    /// connect, a dock is plugged in, a call ends — the engine keeps pulling
    /// from the old device and quietly delivers silence forever. A single
    /// long-lived engine therefore breaks permanently the first time hardware
    /// changes, which looks exactly like "dictation randomly stopped working".
    private var engine = AVAudioEngine()
    private let sink = AudioSampleSink(seconds: AudioRecorder.maximumDuration)
    private var processor: AudioTapProcessor?
    private var startedAtUptime: TimeInterval?
    private let defaultInputDeviceID: @MainActor () -> AudioDeviceID?
    private let uptime: @MainActor () -> TimeInterval
    private var boundInputDeviceID: AudioDeviceID?
    private var engineWasTouched = false
    // Written once in `init()` and only read in `deinit` after all references are gone.
    nonisolated(unsafe) private var configurationObserver: (any NSObjectProtocol)?
    nonisolated(unsafe) private var wakeObserver: (any NSObjectProtocol)?

    /// Frames requested per tap callback. 4096 at 48kHz is ~85ms — small enough
    /// for a responsive level meter, large enough to keep overhead low.
    private static let tapBufferSize: AVAudioFrameCount = 4096

    public convenience init() {
        self.init(
            defaultInputDeviceID: { Self.systemDefaultInputDeviceID() },
            uptime: { ProcessInfo.processInfo.systemUptime }
        )
    }

    init(
        defaultInputDeviceID: @escaping @MainActor () -> AudioDeviceID?,
        uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.defaultInputDeviceID = defaultInputDeviceID
        self.uptime = uptime
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let senderID = (notification.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self else { return }
                if let senderID, senderID != ObjectIdentifier(self.engine) { return }
                self.handleConfigurationChange()
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSystemWake()
            }
        }
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    /// Throws away the engine so the next recording binds to the current device.
    func handleConfigurationChange() {
        guard !isRecording else {
            // Not merely "the next recording needs a fresh engine". The engine
            // stops its own graph on a configuration change and drops the
            // installed tap with it, so from this instant the sink stops
            // growing: every word spoken after it is gone, and the recording
            // ends wherever the device changed rather than where the speaker
            // stopped. Keeping quiet about that produces a transcript that
            // ends mid-sentence with nothing anywhere saying why.
            Log.audio.error("audio configuration changed mid-recording — capture has stopped; audio after this point is lost")
            captureWasInterrupted = true
            needsEngineRebuild = true
            return
        }
        Log.audio.info("audio configuration changed — rebuilding engine")
        rebuildEngine()
    }

    /// Marks the engine for rebuild after sleep/wake, when CoreAudio HAL
    /// units and Bluetooth audio routes frequently reset without notifying a
    /// stopped `AVAudioEngine`.
    func handleSystemWake() {
        if isRecording {
            Log.audio.error("system woke mid-recording — capture was interrupted; scheduling engine rebuild")
            captureWasInterrupted = true
            needsEngineRebuild = true
        } else if engineWasTouched {
            Log.audio.info("system woke — scheduling audio engine rebuild")
            needsEngineRebuild = true
        }
    }

    private(set) var needsEngineRebuild = false

    /// True when capture was cut short by the audio hardware changing under
    /// the recording rather than by the speaker stopping it.
    public private(set) var captureWasInterrupted = false

    func shouldRebuildEngineBeforeStart(currentInputDeviceID: AudioDeviceID?) -> Bool {
        Self.shouldRebuildEngine(
            needsRebuild: needsEngineRebuild,
            boundInputDeviceID: boundInputDeviceID,
            currentInputDeviceID: currentInputDeviceID
        )
    }

    nonisolated static func shouldRebuildEngine(
        needsRebuild: Bool,
        boundInputDeviceID: AudioDeviceID?,
        currentInputDeviceID: AudioDeviceID?
    ) -> Bool {
        if needsRebuild { return true }
        guard let boundInputDeviceID else { return false }
        return currentInputDeviceID != boundInputDeviceID
    }

    private func rebuildEngine() {
        if engineWasTouched {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = AVAudioEngine()
        processor = nil
        boundInputDeviceID = nil
        engineWasTouched = false
        needsEngineRebuild = false
    }

    /// Builds the tap callback in a `nonisolated` context.
    ///
    /// This must not be a closure written inline in `start()`. `AudioRecorder`
    /// is `@MainActor`, so a closure created there inherits main-actor
    /// isolation and Swift emits a runtime isolation assertion inside it.
    /// CoreAudio invokes this block on the realtime audio thread, the
    /// assertion fails, and the process traps in `dispatch_assert_queue_fail`
    /// the instant recording starts.
    private nonisolated static func makeTapBlock(
        _ processor: AudioTapProcessor
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            processor.process(buffer)
        }
    }

    /// Live input level, 0...1, for the recording HUD.
    public var normalizedLevel: Float { sink.normalizedLevel }

    /// Ten minutes of 16kHz mono audio is the bounded in-memory capture. The
    /// coordinator observes this exact sample boundary and stops the recorder;
    /// it does not infer the cutoff from wall-clock time.
    public var hasReachedMaximumDuration: Bool { sink.isAtCapacity }

    public var elapsed: TimeInterval {
        guard let startedAtUptime else { return 0 }
        return max(0, uptime() - startedAtUptime)
    }

    public static func microphoneAuthorized() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// Whether to put the question to macOS at all.
    ///
    /// Only an already-granted microphone is worth skipping. Asking when the
    /// answer is already no costs nothing — `requestAccess` returns false
    /// without showing a dialog — and it is the only call that registers
    /// Plainsay as a requester, which is what puts the switch in System
    /// Settings in the first place.
    ///
    /// Skipping it for every status except `.notDetermined` produced
    /// conrader/plainsay#49: no prompt, no entry in Privacy & Security ›
    /// Microphone, and therefore no way to grant it from inside the app *or*
    /// from System Settings. Accessibility and Input Monitoring registered
    /// fine on the same install, which is what made it look like a signing
    /// or entitlement fault rather than our own gate.
    nonisolated static func shouldAskSystemForMicrophone(_ status: AVAuthorizationStatus) -> Bool {
        status != .authorized
    }

    public static func requestMicrophoneAccess() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        guard shouldAskSystemForMicrophone(status) else { return true }
        return await AVCaptureDevice.requestAccess(for: .audio)
    }

    public func start() throws {
        guard !isRecording else { return }
        guard Self.microphoneAuthorized() else { throw AudioRecorderError.microphoneDenied }

        let currentDeviceID = defaultInputDeviceID()
        if shouldRebuildEngineBeforeStart(currentInputDeviceID: currentDeviceID) {
            rebuildEngine()
        }

        captureWasInterrupted = false
        sink.reset()

        engineWasTouched = true
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            needsEngineRebuild = true
            throw AudioRecorderError.noInputDevice
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: whisperSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            needsEngineRebuild = true
            throw AudioRecorderError.converterUnavailable(sampleRate: inputFormat.sampleRate)
        }

        guard let processor = AudioTapProcessor(
            inputFormat: inputFormat,
            targetFormat: targetFormat,
            sink: sink,
            maxInputFrames: Self.tapBufferSize
        ) else {
            needsEngineRebuild = true
            throw AudioRecorderError.converterUnavailable(sampleRate: inputFormat.sampleRate)
        }
        self.processor = processor

        input.removeTap(onBus: 0)
        input.installTap(
            onBus: 0,
            bufferSize: Self.tapBufferSize,
            format: inputFormat,
            block: Self.makeTapBlock(processor)
        )

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            self.processor = nil
            needsEngineRebuild = true
            throw AudioRecorderError.engineFailed(error.localizedDescription)
        }

        boundInputDeviceID = currentDeviceID
        startedAtUptime = uptime()
        isRecording = true
    }

    /// Stops capture and returns everything recorded, as 16kHz mono floats.
    @discardableResult
    public func stop() -> [Float] {
        guard isRecording else { return [] }
        // Read before `startedAt` is discarded: this is the only place both
        // how long the speaker held the key and how much audio actually
        // arrived are known at once, and their difference is the one number
        // that separates "the recording ended where I stopped talking" from
        // "capture died early and the transcript lost the rest".
        let heldFor = elapsed
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        processor?.finish()
        processor = nil
        isRecording = false
        startedAtUptime = nil

        let samples = sink.drain()
        sink.reset()
        let shortfall = Self.captureShortfall(heldFor: heldFor, capturedSamples: samples.count)

        // Peak amplitude is the one number that separates "the model heard
        // nothing" from "the microphone captured nothing". Without it, an empty
        // transcript is unattributable.
        let peak = Self.peakAmplitude(samples[...])
        Log.audio.info("""
            captured \(samples.count, privacy: .public) samples \
            (\(Double(samples.count) / whisperSampleRate, format: .fixed(precision: 2), privacy: .public)s), \
            held=\(heldFor, format: .fixed(precision: 2), privacy: .public)s, \
            shortfall=\(shortfall, format: .fixed(precision: 2), privacy: .public)s, \
            peak=\(peak, format: .fixed(precision: 4), privacy: .public), \
            device=\(self.currentInputDeviceName, privacy: .public)
            """)
        if heldFor >= 0.5, samples.isEmpty || peak == 0 {
            Log.audio.error("microphone captured zero-signal audio after \(heldFor, format: .fixed(precision: 2), privacy: .public)s — scheduling audio engine rebuild for next recording")
            needsEngineRebuild = true
        }
        if captureWasInterrupted {
            Log.audio.error("""
                recording ended by an audio configuration change, not by the speaker — \
                \(shortfall, format: .fixed(precision: 2), privacy: .public)s of speech was never captured
                """)
        } else if shortfall > Self.captureShortfallTolerance {
            // A transcript that stops mid-sentence is otherwise unattributable:
            // the recognizer and the editing pass both look innocent because
            // the audio they were handed really did end there.
            Log.audio.error("""
                capture fell \(shortfall, format: .fixed(precision: 2), privacy: .public)s short of the \
                \(heldFor, format: .fixed(precision: 2), privacy: .public)s held — \
                speech from the end of this recording is missing
                """)
        }

        return samples
    }

    /// Audio the speaker produced that never reached the sink.
    ///
    /// Capture always ends on a tap-buffer boundary, so a small shortfall is
    /// normal and expected — one 4096-frame buffer is ~85ms. Anything beyond
    /// the tolerance means samples stopped arriving before the speaker
    /// stopped speaking, which is the difference between a transcript that
    /// merely clips a syllable and one that loses a clause.
    nonisolated static func captureShortfall(heldFor: TimeInterval, capturedSamples: Int) -> TimeInterval {
        max(0, heldFor - Double(capturedSamples) / whisperSampleRate)
    }

    /// One tap buffer at 48kHz plus room for the hardware's own input
    /// latency. Below this, the loss is a fraction of a word and inherent to
    /// stopping on a buffer boundary.
    nonisolated static let captureShortfallTolerance: TimeInterval = 0.5

    /// How much audio at the end is inspected for "still talking".
    nonisolated static let tailWindow: TimeInterval = 0.35

    public var isEndingMidSpeech: Bool {
        // Keep one extra sample: endedMidSpeech deliberately returns false
        // for recordings no longer than the window (including exact equality).
        Self.endedMidSpeech(sink.drain(last: Int(Self.tailWindow * whisperSampleRate) + 1))
    }

    /// Whether the recording stops while speech is still going.
    ///
    /// A dictation that ends mid-sentence has two very different causes that
    /// look identical afterwards: the speaker let go early, or the hotkey
    /// released on its own. Both leave a recording whose final moments are
    /// loud, whereas someone who finished their sentence leaves a tail of near
    /// silence — the pause before letting go.
    ///
    /// This does not decide which cause it was. It turns "it cut off again"
    /// into something with a measurement attached, which is the part that was
    /// missing.
    nonisolated static func endedMidSpeech(
        _ samples: [Float], threshold: Float = 0.02
    ) -> Bool {
        let window = Int(tailWindow * whisperSampleRate)
        guard window > 0, samples.count > window else { return false }
        let peak = peakAmplitude(samples.suffix(window))
        return peak > threshold
    }

    private nonisolated static func peakAmplitude(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        #if canImport(Accelerate)
        var peak: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress, !buffer.isEmpty else { return }
            vDSP_maxmgv(baseAddress, 1, &peak, vDSP_Length(buffer.count))
        }
        return peak
        #else
        var peak: Float = 0
        for sample in samples where abs(sample) > peak { peak = abs(sample) }
        return peak
        #endif
    }

    /// Name of the current default input, for the log line above.
    private var currentInputDeviceName: String {
        AVCaptureDevice.default(for: .audio)?.localizedName ?? "unknown"
    }

    private static func systemDefaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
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

    /// Stops and discards — used when a dictation is cancelled.
    public func cancel() {
        if isRecording {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            processor = nil
            isRecording = false
            startedAtUptime = nil
        }
        captureWasInterrupted = false
        sink.reset()
    }

    /// `AudioSampleSink.drain()` only copies what's written; it never resets
    /// the write cursor, so calling it mid-recording is exactly a peek.
    public func peek() -> [Float] {
        sink.drain()
    }
}
