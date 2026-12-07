import Observation
import SwiftUI
import PlainsayCore

/// Owns the per-view enrollment task lifecycle so closing the view or
/// restarting enrollment while model preparation is in flight cannot start the
/// microphone afterwards or let a superseded task cancel a newer run.
@MainActor
@Observable
final class VoiceEnrollmentSession {
    private(set) var secondsRemaining = 0
    private(set) var errorMessage: String?
    private(set) var recordTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    var isActive: Bool { recordTask != nil }

    func record(
        sampleSeconds: Int = 6,
        prepare: @escaping @MainActor () async throws -> Void,
        start: @escaping @MainActor () async throws -> Void,
        sleepOneSecond: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(1)) },
        stopAndExtract: @escaping @MainActor () async throws -> [Float]?,
        cancelEnrollment: @escaping @MainActor () -> Void,
        onEnrolled: @escaping @MainActor ([Float]) -> Void
    ) {
        errorMessage = nil
        generation &+= 1
        let run = generation
        recordTask?.cancel()
        recordTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.generation == run {
                    self.recordTask = nil
                }
            }
            do {
                try await prepare()
                try Task.checkCancellation()
                guard let self, self.generation == run else { return }

                try await start()
                if Task.isCancelled || self.generation != run {
                    // `start()` may have begun capturing while the view disappeared;
                    // stop the mic unless a newer enrollment run now owns it.
                    if !self.isActive {
                        cancelEnrollment()
                    }
                    return
                }

                self.secondsRemaining = sampleSeconds
                for _ in 0..<sampleSeconds {
                    try Task.checkCancellation()
                    try await sleepOneSecond()
                    guard self.generation == run else { return }
                    self.secondsRemaining -= 1
                }

                let embedding = try await stopAndExtract()
                try Task.checkCancellation()
                guard self.generation == run else { return }

                if let embedding {
                    onEnrolled(embedding)
                } else {
                    self.errorMessage = Localization.appString(
                        "voice.tooQuiet", fallback: "That was too quiet or too short — try again and speak clearly."
                    )
                }
            } catch is CancellationError {
                if let self, self.generation == run {
                    cancelEnrollment()
                }
            } catch {
                if let self, self.generation == run {
                    cancelEnrollment()
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func cancel(isRecording: Bool, cancelEnrollment: @MainActor () -> Void) {
        let hadActiveRun = recordTask != nil
        generation &+= 1
        recordTask?.cancel()
        recordTask = nil
        if hadActiveRun || isRecording {
            cancelEnrollment()
        }
    }
}

/// Lets someone teach Plainsay their own voice, then filter dictations down
/// to it. Shared between Settings and the Setup Assistant — both just need a
/// `PlainsaySettings` to write the enrolled embedding into.
///
/// The enrollment object is owned by `AppModel`, not by this view. A download
/// started here has to remain observable after the window that started it goes
/// away — including from the menu bar, which is where someone looks first when
/// they are wondering whether the app is doing anything at all.
struct VoiceEnrollmentView: View {
    @Bindable var settings: PlainsaySettings
    let enrollment: VoiceEnrollment
    @State private var session = VoiceEnrollmentSession()

    /// Long enough for a couple of natural sentences, short enough that
    /// nobody has to think about what to say.
    private static let sampleSeconds = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(
                Localization.appString(
                    "voice.filterToggle", fallback: "Try to focus on my voice (best effort)"
                ),
                isOn: $settings.voiceFilterEnabled
            )
                .disabled(settings.voiceEmbedding == nil)
                .font(.callout)

            if enrollment.isRecording {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .foregroundStyle(.red)
                        .symbolEffect(.pulse, options: .repeating)
                    Text(
                        Localization.appFormat(
                            "voice.recordingCountdown", fallback: "Recording — keep talking for %ds…",
                            session.secondsRemaining
                        )
                    )
                }
                .font(.callout)
            } else {
                HStack(spacing: 10) {
                    Button(
                        settings.voiceEmbedding == nil
                            ? Localization.appString("voice.recordButton", fallback: "Record my voice…")
                            : Localization.appString("voice.reRecordButton", fallback: "Re-record my voice…")
                    ) {
                        record()
                    }
                    .disabled(enrollment.isPreparingModel || session.isActive)
                    if settings.voiceEmbedding != nil {
                        Label("Voice sample saved", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }

            if enrollment.loadState != .idle, enrollment.loadState != .ready {
                ModelLoadStatusView(
                    state: enrollment.loadState,
                    timing: enrollment.loadTiming,
                    subject: .voice,
                    onRetry: { record() }
                )
            }

            if let errorMessage = session.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Text(
                Localization.appString(
                    "voice.filterDetail",
                    fallback: "Speak a sentence or two on your own so Plainsay can try to focus on your voice. The sample stays on this Mac. Enabling filtering downloads a separate local model. If filtering is unavailable or fails, dictation continues with unfiltered audio; Cloud or bring-your-own-provider modes may then send that audio to the selected service."
                )
            )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onDisappear {
            session.cancel(isRecording: enrollment.isRecording) {
                enrollment.cancel()
            }
        }
    }

    private func record() {
        session.record(
            sampleSeconds: Self.sampleSeconds,
            prepare: { try await enrollment.prepare() },
            start: { try await enrollment.start() },
            stopAndExtract: { try await enrollment.stopAndExtractEmbedding() },
            cancelEnrollment: { enrollment.cancel() },
            onEnrolled: { embedding in
                settings.voiceEmbedding = embedding
                settings.voiceFilterEnabled = true
            }
        )
    }
}
