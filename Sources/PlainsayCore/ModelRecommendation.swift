import FluidAudio
import Foundation

extension OnDeviceModel {
    // The Ultra model card lists 25 languages. FluidAudio's script filter
    // also recognizes Belarusian, Bosnian, and Serbian letter inventories.
    static let parakeetLanguageCodes: Set<String> = [
        "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it",
        "lt", "lv", "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk",
    ]

    public static let cohereLanguageCodes = Set(CohereAsrConfig.Language.allCases.map(\.rawValue))

    /// Returns uncovered primary language codes in the order they were selected.
    public func unsupportedSpokenLanguages(in spokenLanguages: [String]) -> [String] {
        let supportedCodes: Set<String>
        switch self {
        case .baseEN, .smallEN:
            supportedCodes = ["en"]
        case .parakeetUltra, .parakeetTDT06BV3:
            supportedCodes = Self.parakeetLanguageCodes
        case .cohereTranscribe2Nano, .cohereTranscribe2:
            supportedCodes = Self.cohereLanguageCodes
        case .distilLargeV3Turbo, .largeV3Turbo:
            return []
        }

        var seen = Set<String>()
        return spokenLanguages.compactMap { language in
            let code = SupportedLanguage.primaryCode(language.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !code.isEmpty, !supportedCodes.contains(code), seen.insert(code).inserted else { return nil }
            return code
        }
    }

    /// Recommends Ultra for automatic detection or when all selected languages
    /// are covered by Parakeet. Whisper covers a broader set of languages and Intel Macs.
    public static func recommended(for spokenLanguages: [String]) -> OnDeviceModel {
        guard parakeetUltra.isSupportedOnCurrentHardware else { return largeV3Turbo }
        return parakeetUltra.unsupportedSpokenLanguages(in: spokenLanguages).isEmpty ? parakeetUltra : largeV3Turbo
    }
}
