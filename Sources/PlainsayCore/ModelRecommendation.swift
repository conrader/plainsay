import Foundation

extension OnDeviceModel {
    // The Ultra model card lists 25 languages. FluidAudio's script filter
    // also recognizes Belarusian, Bosnian, and Serbian letter inventories.
    static let parakeetLanguageCodes: Set<String> = [
        "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it",
        "lt", "lv", "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk",
    ]

    /// Which on-device model actually fits what someone speaks.
    ///
    /// Recommends Ultra for automatic detection or when all selected languages
    /// are covered by Parakeet. Whisper covers a broader set of languages and Intel Macs.
    public static func recommended(for spokenLanguages: [String]) -> OnDeviceModel {
        guard parakeetUltra.isSupportedOnCurrentHardware else {
            // Apple silicon only; Intel Macs never see Parakeet as an option.
            return largeV3Turbo
        }
        let normalizedLanguages = spokenLanguages
            .map { SupportedLanguage.primaryCode($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.isEmpty }
        guard !normalizedLanguages.isEmpty else {
            return parakeetUltra
        }

        let coveredByParakeet = normalizedLanguages.allSatisfy { parakeetLanguageCodes.contains($0) }
        return coveredByParakeet ? parakeetUltra : largeV3Turbo
    }
}
