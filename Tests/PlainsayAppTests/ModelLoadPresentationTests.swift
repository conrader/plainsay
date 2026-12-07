import Foundation
import Testing
import PlainsayCore
@testable import PlainsayApp

@Suite("Model load presentation")
struct ModelLoadPresentationTests {
    @Test("Shows preparation estimate while loading a timed model before watchdog escalates")
    func preparationExpectationVisibility() {
        let start = Date(timeIntervalSince1970: 1_000)
        let timing = SpeechModelLoadTiming(phase: .preparing, startedAt: start, lastDownloadProgressAt: nil)

        let early = ModelLoadPresentation(
            state: .loading(progress: nil),
            timing: timing,
            now: start.addingTimeInterval(20),
            preparationTime: "under a minute on Apple Silicon"
        )
        #expect(early.attention == nil)
        #expect(early.preparationExpectation?.contains("under a minute on Apple Silicon") == true)

        // Once the watchdog escalates, attentionMessage takes over.
        let escalated = ModelLoadPresentation(
            state: .loading(progress: nil),
            timing: timing,
            now: start.addingTimeInterval(SpeechModelLoadWatchdog.firstPreparationMessageAfter),
            preparationTime: "under a minute on Apple Silicon"
        )
        #expect(escalated.attention == .firstPreparation)
        #expect(escalated.preparationExpectation == nil)

        // Downloading and ready states do not show the preparation estimate.
        let downloading = ModelLoadPresentation(
            state: .downloading(progress: 0.5),
            timing: SpeechModelLoadTiming(phase: .downloading, startedAt: start, lastDownloadProgressAt: start),
            now: start.addingTimeInterval(10),
            totalSize: "~475 MB",
            preparationTime: "under a minute on Apple Silicon"
        )
        #expect(downloading.preparationExpectation == nil)

        let withoutPreparationEstimate = ModelLoadPresentation(
            state: .loading(progress: nil),
            timing: timing,
            now: start.addingTimeInterval(20),
            preparationTime: nil
        )
        #expect(withoutPreparationEstimate.preparationExpectation == nil)
    }

    @Test("PlainsaySettings.speechConfirmedOnboardingStep matches the step immediately after Configure")
    @MainActor
    func speechConfirmedStepMatchesWizardOrder() {
        let confirmedStep = PlainsaySettings.speechConfirmedOnboardingStep
        #expect(SetupAssistantView.Step.configure.rawValue + 1 == SetupAssistantView.Step.voice.rawValue)
        #expect(SetupAssistantView.Step.voice.rawValue == confirmedStep)
    }
}
