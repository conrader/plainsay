import Foundation

extension DictationCoordinator {
    func stageRecoveryAudio(_ samples: [Float]) -> URL? {
        // A retry must never purge a newly staged recording.
        guard sessionPolicy.stagesRecoveryAudio, settings.historyEnabled,
              !history.audioPurgeOutstanding else { return nil }
        return pendingAudio.save(samples, policy: .init(
            source: preparedSource == settings.transcriptionSource ? settings.transcriptionSource : .onDevice,
            requiresVoiceFilter: sessionPolicy.requiresVoiceFilter || settings.voiceFilterEnabled,
            allowsCleanup: sessionPolicy.allowsCleanup && settings.cleanupEnabled
        ))
    }

    // Unlike interactive dictation, unattended recovery must defer when a
    // required filter cannot run. Never fall back to the original samples.
    private func filterRecoveryAudio(_ samples: [Float]) async throws -> VoiceFilterOutcome {
        if let recoveryFilterOverride { return try await recoveryFilterOverride(samples) }
        guard let embedding = settings.voiceEmbedding, VoiceFilterEngine.hasPositiveEnergy(embedding),
              let voiceFilter, await voiceFilter.isReady else { throw VoiceFilterError.notReady }
        return try await voiceFilter.filter(samples: samples, matching: embedding)
    }

    /// Transcribes audio that a previous run captured but never processed.
    ///
    /// Deliberately does not paste: by now the focus is somewhere else entirely,
    /// and a surprise paste minutes later is worse than none. The text lands in
    /// history, where it can be copied.
    func recoverInterruptedAudio() async {
        guard settings.historyEnabled else {
            _ = history.purgeAudio(pendingAudio)
            return
        }
        guard !history.audioPurgeOutstanding else { return }
        let pending = pendingAudio.recoverable()
        guard !pending.isEmpty,
              case .ready = modelState,
              let preparedSource, let engine
        else { return }
        beginEngineWork()
        defer { finishEngineWork() }
        Log.pipeline.info("recovering \(pending.count, privacy: .public) interrupted recording(s)")

        for url in pending {
            if Task.isCancelled || !settings.historyEnabled || history.audioPurgeOutstanding { break }
            let policy = PendingAudioStore.RecoveryPolicy.read(from: url)
            guard preparedSource == .onDevice || (preparedSource == policy.source &&
                preparedSource == settings.transcriptionSource) else { continue }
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
                var filtered = samples
                if policy.requiresVoiceFilter || settings.voiceFilterEnabled {
                    let outcome = try await filterRecoveryAudio(samples)
                    // Like an unavailable model, an inconclusive match leaves
                    // the file staged for a later retry within normal retention.
                    guard outcome.matchedEnrolledSpeaker else { continue }
                    filtered = outcome.samples
                }
                guard !Task.isCancelled, settings.historyEnabled, !history.audioPurgeOutstanding, !filtered.isEmpty,
                      preparedSource == .onDevice || preparedSource == settings.transcriptionSource,
                      FileManager.default.fileExists(atPath: url.path) else { continue }
                raw = try await engine.transcribe(
                    samples: filtered,
                    prompt: settings.dictionary.asrPrompt()
                )
            } catch is CancellationError {
                break
            } catch {
                if Task.isCancelled || !settings.historyEnabled || history.audioPurgeOutstanding { break }
                // Keep recoverable audio on disk if the model is unavailable or
                // transiently fails. Deleting it here would turn a load race
                // into permanent dictation loss.
                Log.pipeline.error("recovery transcription failed; keeping audio: \(error.localizedDescription, privacy: .public)")
                continue
            }
            if Task.isCancelled || !settings.historyEnabled || history.audioPurgeOutstanding { break }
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
            var polished = corrected
            if policy.allowsCleanup && settings.cleanupEnabled {
                polished = (try? await makeCleaner(settings)
                    .clean(corrected, dictionary: settings.dictionary, style: .plain)) ?? corrected
            }
            if Task.isCancelled || !settings.historyEnabled || history.audioPurgeOutstanding { break }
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
