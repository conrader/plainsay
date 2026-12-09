import Foundation
import Testing

// Static checks on the app catalog: keys the code looks up exist in every
// shipped locale, every form keeps the English placeholders, and Slavic
// plural entries carry all four integer categories.

@Suite("App string catalog")
struct LocalizationCatalogTests {
    private static let locales = ["de", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "ru", "uk", "zh-Hans"]

    private func strings() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/PlainsayApp/Resources/Localizable.xcstrings")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try #require(root["strings"] as? [String: Any])
    }

    /// Every value of `key` in `language`: one string unit, or one per plural form.
    private func forms(_ strings: [String: Any], _ key: String, _ language: String) -> [String: String] {
        let localization = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?[language] as? [String: Any]
        func value(_ any: Any?) -> String? { ((any as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String }
        if let single = value(localization) { return ["": single] }
        let plural = (localization?["variations"] as? [String: Any])?["plural"] as? [String: Any] ?? [:]
        return plural.compactMapValues(value)
    }

    private func placeholders(_ text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: "%(?:\\d+\\$)?[@dlfs]")
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .map { String(text[Range($0.range, in: text)!]) }
    }

    @Test("Formerly missing keys ship all 13 locales with English placeholders")
    func formerlyMissingKeys() throws {
        let strings = try strings()
        let keys = [
            "history.disabledDescription", "history.explainerOff", "history.explainerOn", "history.retention.days",
            "history.retention.year", "modelStatus.percentageOfSize", "modelStatus.preparationEstimate",
            "permission.action.grant", "permission.action.openSettings", "settings.about.copied",
            "settings.about.copy", "settings.about.version", "settings.emailMode.explanation",
            "settings.emailMode.needsSubscription", "settings.modelDownloadNoteWithPreparation",
            "spokenLanguages.makePrimary", "settings.vocabulary.dictationCount",
            "usageStatistics.detail", "usageStatistics.privacyLink", "usageStatistics.toggle",
            "wizard.ready.reviewPermissions", "wizard.ready.tryItPlaceholder", "wizard.ready.tryItWorked",
        ]
        for key in keys {
            let english = try #require(forms(strings, key, "en").values.first, "\(key) en")
            for language in Self.locales {
                let values = forms(strings, key, language)
                #expect(!values.isEmpty, "\(key) \(language)")
                for (form, value) in values {
                    #expect(!value.isEmpty, "\(key) \(language) \(form)")
                    #expect(placeholders(value) == placeholders(english), "\(key) \(language) \(form): \(value)")
                }
            }
        }
        #expect(strings["settings.vocabulary.oneDictation"] == nil, "replaced by the plural dictationCount")
        #expect(strings["settings.vocabulary.manyDictations"] == nil, "replaced by the plural dictationCount")
    }

    @Test("English values match the code's fallbacks")
    func englishMatchesFallbacks() throws {
        let strings = try strings()
        #expect(forms(strings, "settings.about.version", "en") == ["": "Version %@"])
        #expect(forms(strings, "modelStatus.percentageOfSize", "en") == ["": "%d%% of %@"])
        #expect(forms(strings, "modelStatus.preparationEstimate", "en") == ["": "One-time preparation — %@."])
        #expect(forms(strings, "permission.action.openSettings", "en") == ["": "Open Settings…"])
        #expect(forms(strings, "wizard.ready.reviewPermissions", "en") == ["": "Review Permissions"])
        #expect(forms(strings, "wizard.ready.tryItPlaceholder", "en") == ["": "Click here and try your shortcut…"])
        #expect(forms(strings, "wizard.ready.tryItWorked", "en") == ["": "It works"])
        #expect(forms(strings, "spokenLanguages.makePrimary", "en") == ["": "Make %@ the main language"])
        #expect(forms(strings, "history.retention.days", "en")["other"] == "%d days")
        #expect(forms(strings, "settings.vocabulary.dictationCount", "en") == ["one": "in %d dictation", "other": "in %d dictations"])
        #expect(forms(strings, "settings.emailMode.explanation", "en")[""]?.contains("  ") == false)
    }

    @Test("History deletion and save warnings ship English and Polish without fallback")
    func historyFailureKeys() throws {
        let strings = try strings()
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/PlainsayApp/HistoryView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let keys = [
            "history.deletionFailed", "history.disabledDescriptionNotDeleted", "history.retryDeletion",
            "history.saveFailed", "history.saveUnprotected",
        ]
        for key in keys {
            let english = try #require(forms(strings, key, "en")[""])
            let polish = try #require(forms(strings, key, "pl")[""])
            #expect(!english.isEmpty && !polish.isEmpty)
            #expect(polish != english, "\(key) must be translated")
            #expect(placeholders(polish) == placeholders(english), "\(key)")
            // Match each key to its actual fallback, including multiline calls.
            let pattern = NSRegularExpression.escapedPattern(for: "\"\(key)\",")
                + "\\s*fallback: " + NSRegularExpression.escapedPattern(for: "\"\(english)\"")
            #expect(source.range(of: pattern, options: .regularExpression) != nil, "\(key) fallback differs")
        }
        #expect(forms(strings, "history.saveFailed", "pl") != forms(strings, "history.saveUnprotected", "pl"))
    }

    @Test("pl/ru/uk plural entries carry one, few, many and other")
    func slavicPluralCoverage() throws {
        let strings = try strings()
        for key in strings.keys {
            for language in ["pl", "ru", "uk"] {
                let values = forms(strings, key, language)
                guard values[""] == nil, !values.isEmpty else { continue }
                #expect(Set(values.keys).isSuperset(of: ["one", "few", "many", "other"]), "\(key) \(language)")
            }
        }
    }

    private func coreStrings() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/PlainsayCore/Resources/CoreLocalizable.xcstrings")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try #require(root["strings"] as? [String: Any])
    }

    private func referencedKeys(in relativeDirectory: String, pattern: String) throws -> Set<String> {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(relativeDirectory)
        let regex = try NSRegularExpression(pattern: pattern)
        var keys = Set<String>()
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return keys
        }
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                if let range = Range(match.range(at: 1), in: source) {
                    keys.insert(String(source[range]))
                }
            }
        }
        return keys
    }

    @Test("Every App and Core catalog key ships all 13 locales with matching placeholders")
    func fullThirteenLocaleCoverage() throws {
        for (name, catalog) in [("App", try strings()), ("Core", try coreStrings())] {
            for key in catalog.keys.sorted() {
                let english = try #require(forms(catalog, key, "en").values.first, "\(name) \(key) en")
                let expectedPlaceholders = placeholders(english).sorted()
                for language in Self.locales {
                    let values = forms(catalog, key, language)
                    #expect(!values.isEmpty, "\(name) \(key) \(language)")
                    for (form, value) in values {
                        #expect(!value.isEmpty, "\(name) \(key) \(language) \(form)")
                        #expect(
                            placeholders(value).sorted() == expectedPlaceholders,
                            "\(name) \(key) \(language) \(form): \(value)"
                        )
                    }
                }
            }
        }
    }

    @Test("Every Localization.appString/appFormat and coreString/coreFormat key exists in its catalog")
    func referencedSourceKeysExistInCatalogs() throws {
        let appCatalog = try strings()
        let appReferenced = try referencedKeys(
            in: "Sources/PlainsayApp",
            pattern: #"Localization\.(?:appString|appFormat)\(\s*"([^"]+)""#
        )
        for key in appReferenced.sorted() {
            #expect(appCatalog[key] != nil, "Missing App catalog key: \(key)")
        }

        let coreCatalog = try coreStrings()
        let coreReferenced = try referencedKeys(
            in: "Sources/PlainsayCore",
            pattern: #"Localization\.(?:coreString|coreFormat)\(\s*"([^"]+)""#
        )
        for key in coreReferenced.sorted() {
            #expect(coreCatalog[key] != nil, "Missing Core catalog key: \(key)")
        }
    }
}
