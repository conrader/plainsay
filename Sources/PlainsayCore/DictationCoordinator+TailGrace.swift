import Foundation

extension DictationCoordinator {
    /// Longest we keep listening past the key, and how often we look.
    ///
    /// Speech is released before the key more often than after it: you let go
    /// as you finish the last word, and the final syllable lands after the
    /// key is already up. Half a second is enough for a clipped word without
    /// being long enough to record the next thing you say to someone else.
    static let maximumTailGrace: Duration = .milliseconds(600)
    static let tailPollInterval: Duration = .milliseconds(50)

    /// Stops recording, but keeps listening while a word is still being said.
    ///
    /// Only when it has to. Waiting a fixed grace period on every dictation
    /// would charge everybody half a second of latency, every time, to fix
    /// something that happens occasionally — and latency between letting go
    /// and seeing text is the thing this app is judged on. So the tail is
    /// entered only when the audio is *still loud* at the moment the key comes
    /// up, and it ends as soon as the speaker stops. Finish your sentence
    /// before letting go, which is the normal case, and nothing changes.
    func endRecordingAfterTail() {
        guard phase == .recording, recorder.isRecording,
              recorder.isEndingMidSpeech
        else {
            endRecording()
            return
        }

        Log.pipeline.info("key released mid-word — listening for the rest")
        let grace = self.maximumTailGrace
        let pollInterval = self.tailPollInterval
        tailTask?.cancel()
        tailTask = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + grace
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: pollInterval)
                guard !Task.isCancelled, let self,
                      self.phase == .recording, self.recorder.isRecording
                else { return }
                // Stop the moment they stop, rather than serving out the whole
                // grace period and pasting the silence with it.
                if !self.recorder.isEndingMidSpeech { break }
            }
            guard !Task.isCancelled, let self, self.phase == .recording else { return }
            self.endRecording()
        }
    }
}
