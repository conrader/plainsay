import Foundation
import Testing
import PlainsayCore
@testable import PlainsayApp

@Suite("Menu speech model presentation")
struct MenuSpeechModelPresentationTests {
    @Test("Menu title formats every OnDeviceModel case concisely")
    func menuTitleFormattingForAllModels() {
        for model in OnDeviceModel.allCases {
            let shortLabel = MenuSpeechModelPresentation.shortLabel(for: model)
            let title = MenuSpeechModelPresentation.menuTitle(for: model)
            #expect(!shortLabel.isEmpty)
            #expect(!shortLabel.contains(" — "))
            #expect(title.contains(shortLabel))
        }

        #expect(MenuSpeechModelPresentation.shortLabel(for: .parakeetUltra) == "Parakeet Ultra")
        #expect(MenuSpeechModelPresentation.shortLabel(for: .cohereTranscribe2Nano) == "Cohere Transcribe 2.0 Nano")
        #expect(MenuSpeechModelPresentation.shortLabel(for: .cohereTranscribe2) == "Cohere Transcribe 2.0 Full")
        #expect(MenuSpeechModelPresentation.shortLabel(for: .parakeetTDT06BV3) == "NVIDIA Parakeet TDT 0.6B v3")
        #expect(MenuSpeechModelPresentation.shortLabel(for: .largeV3Turbo) == "Whisper Large v3 Turbo")
        #expect(MenuSpeechModelPresentation.shortLabel(for: .distilLargeV3Turbo) == "Whisper Distil Large v3 Turbo")
        #expect(MenuSpeechModelPresentation.shortLabel(for: .smallEN) == "Small (English)")
        #expect(MenuSpeechModelPresentation.shortLabel(for: .baseEN) == "Base (English)")
    }

    @Test("Menu flags uncovered languages and clears the hint when coverage changes")
    func languageHint() {
        for model in [OnDeviceModel.cohereTranscribe2Nano, .cohereTranscribe2] {
            #expect(MenuSpeechModelPresentation.menuTitle(for: model, spokenLanguages: ["en", "uk"]).contains("⚠︎"))
            #expect(!MenuSpeechModelPresentation.menuTitle(for: model, spokenLanguages: ["en"]).contains("⚠︎"))
        }
        #expect(!MenuSpeechModelPresentation.menuTitle(for: .largeV3Turbo, spokenLanguages: ["uk"]).contains("⚠︎"))
    }

    @Test("Switching is disabled while busy or when model is unsupported on hardware")
    func optionDisabledState() {
        for model in OnDeviceModel.allCases {
            #expect(
                MenuSpeechModelPresentation.isOptionDisabled(model, isBusy: false, isSupportedOnHardware: true) == false
            )
            #expect(
                MenuSpeechModelPresentation.isOptionDisabled(model, isBusy: true, isSupportedOnHardware: true) == true
            )
            #expect(
                MenuSpeechModelPresentation.isOptionDisabled(model, isBusy: false, isSupportedOnHardware: false) == true
            )
            #expect(
                MenuSpeechModelPresentation.isOptionDisabled(model, isBusy: true, isSupportedOnHardware: false) == true
            )
            #expect(
                MenuSpeechModelPresentation.isOptionDisabled(model, isBusy: false) == !model.isSupportedOnCurrentHardware
            )
        }
    }

    @Test("Speech model menu is only visible for on-device transcription")
    func visibilityMatchesOnDeviceSource() {
        #expect(MenuSpeechModelPresentation.isVisible(transcriptionSource: .onDevice) == true)
        #expect(MenuSpeechModelPresentation.isVisible(transcriptionSource: .remote) == false)
    }

    @Test("Options list matches OnDeviceModel.allCases order")
    func optionsMatchAllCases() {
        #expect(MenuSpeechModelPresentation.options == OnDeviceModel.allCases)
    }
}
