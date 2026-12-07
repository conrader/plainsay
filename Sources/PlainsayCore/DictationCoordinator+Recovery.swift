import Foundation

extension DictationCoordinator {
    /// Transcribes audio that a previous run captured but never processed.
    ///
    /// Deliberately does not paste: by now the focus is somewhere else entirely,
    /// and a surprise paste minutes later is worse than none. The text lands in
    /// history, where it can be copied.
    func recoverInterruptedAudio() async {
        let pending = pendingAudio.recoverable()
        guard !pending.isEmpty,
              case .ready = modelState,
              let engine
        else { return }
        beginEngineWork()
        defer { finishEngineWork() }
        Log.pipeline.info("recovering \(pending.count, privacy: .public) interrupted recording(s)")

        for url in pending {
            if Task.isCancelled { break }
            guard let samples = pendingAudio.load(url), !samples.isEmpty else {
                pendingAudio.discard(url)
                continue
            }
            let duration = Double(samples.count) / whisperSampleRate
            guard duration >= Self.minimumDuration else {
                pendingAudio.discard(url)
                continue
            }

            let raw: String
            do {
                raw = try await engine.transcribe(
                    samples: samples,
                    prompt: settings.dictionary.asrPrompt()
                )
            } catch is CancellationError {
                break
            } catch {
                if Task.isCancelled { break }
                // Keep recoverable audio on disk if the model is unavailable or
                // transiently fails. Deleting it here would turn a load race
                // into permanent dictation loss.
                Log.pipeline.error("recovery transcription failed; keeping audio: \(error.localizedDescription, privacy: .public)")
                continue
            }
            if Task.isCancelled { break }
            // If the user cleared stored dictations while transcription was in
            // flight, the staged file is gone — do not re-add it to history.
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            guard !raw.isEmpty else {
                pendingAudio.discard(url)
                continue
            }

            // Recovered audio has no target app — the window it was aimed at is
            // long gone — so there is nothing to detect email shape from.
            let corrected = settings.dictionary.applyCorrections(to: raw)
            let polished = (try? await makeCleaner(settings)
                .clean(corrected, dictionary: settings.dictionary, style: .plain)) ?? corrected
            if Task.isCancelled { break }
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let cleaned = finalizeDictationText(polished, rules: settings.replacementRules)
            history.add(TranscriptRecord(
                text: cleaned, rawText: corrected, outcome: .recovered,
                durationSeconds: duration, targetApp: nil
            ))
            pendingAudio.discard(url)
            Log.pipeline.info("recovered \(cleaned.count, privacy: .public) chars from an interrupted recording")
        }
    }
}
