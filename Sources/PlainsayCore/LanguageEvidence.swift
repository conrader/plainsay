import Foundation

/// Detects a transcript that came out in a language the speaker does not speak.
///
/// Motivated by a real report: "unieważnij", said in Polish by someone whose
/// languages are English and Polish, came back as Czech.
///
/// The language *hint* does not prevent this. FluidAudio's filter partitions
/// decoder tokens by Unicode script only — its own comment says "a per-language
/// token allowlist (Polish vs Czech etc.) could plug in here later" — and
/// Polish and Czech are both Latin, so the hint rules out Cyrillic and nothing
/// else. Parakeet also reports no detected language, so the engine cannot be
/// asked what it thought it heard.
///
/// What it *can* be asked is what it wrote. Several Latin-script languages use
/// letters no other language in the set uses, and those letters are decisive:
/// a "ř" is Czech, never Polish, no matter which language the model believed it
/// was decoding.
public enum LanguageEvidence {
    /// Letters mapped to the set of Latin-script languages that use them,
    /// lowercased.
    ///
    /// A letter is evidence of a wrong language only when *none* of the
    /// languages that use it appear in the speaker's allowed list. Letters
    /// mapped to a single language are exclusive evidence of that language.
    static let letterLanguages: [Character: Set<String>] = [
        // Polish exclusive: crossed l and acute/dot consonants.
        "ł": ["pl"], "ń": ["pl"], "ś": ["pl"], "ź": ["pl"], "ż": ["pl"],
        // Nasal vowels shared by Polish and Lithuanian.
        "ą": ["pl", "lt"], "ę": ["pl", "lt"],
        // Czech exclusive: ř is Czech alone; ě and ů are Czech alone in this set.
        "ř": ["cs"], "ě": ["cs"], "ů": ["cs"],
        // Hungarian exclusive: the double acute vowels.
        "ő": ["hu"], "ű": ["hu"],
        // Romanian exclusive: comma-below letters (distinct from Turkish cedilla).
        "ș": ["ro"], "ț": ["ro"],
        // Dotless i: Turkish and Azerbaijani.
        "ı": ["tr", "az"],
        // Nordic letters: shared across Scandinavian languages, never exclusive to Danish.
        "ø": ["da", "no", "nn", "nb", "fo"],
        "å": ["da", "no", "nn", "nb", "sv", "fo", "fi"],
        // German/Swedish/Finnish share ä and ö, so neither appears here.
        "ß": ["de"],
    ]

    /// Languages `text` shows exclusive evidence of, as primary codes.
    public static func languages(in text: String) -> Set<String> {
        var found: Set<String> = []
        for character in text.lowercased() {
            if let codes = letterLanguages[character], codes.count == 1, let code = codes.first {
                found.insert(code)
            }
        }
        return found
    }

    /// Whether `text` is evidently in a language the speaker did not list.
    ///
    /// False whenever there is any doubt: an empty language list means full
    /// auto-detect and nothing is out of bounds, and text carrying no exclusive
    /// letters is not evidence of anything. The cost of a false positive —
    /// discarding or re-running a transcript that was fine — is paid by the
    /// speaker, so this only fires on a letter that cannot be explained.
    public static func isOutsideSpokenLanguages(_ text: String, spokenLanguages: [String]) -> Bool {
        let allowed = Set(
            spokenLanguages
                .map { SupportedLanguage.primaryCode($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .filter { !$0.isEmpty }
        )
        guard !allowed.isEmpty else { return false }
        for character in text.lowercased() {
            if let candidates = letterLanguages[character], candidates.isDisjoint(with: allowed) {
                return true
            }
        }
        return false
    }
}
