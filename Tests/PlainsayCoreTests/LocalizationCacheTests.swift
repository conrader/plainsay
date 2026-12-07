import Foundation
import Testing
@testable import PlainsayCore

@Suite("Localization bundle cache")
struct LocalizationCacheTests {
    private func makeFixtureBundle(_ tables: [String: [String: String]]) throws -> (url: URL, bundle: Bundle) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsay-l10n-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (language, entries) in tables {
            let lproj = dir.appendingPathComponent("\(language).lproj")
            try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
            let body = entries
                .sorted { $0.key < $1.key }
                .map { "\"\($0.key)\" = \"\($0.value)\";" }
                .joined(separator: "\n") + "\n"
            try Data(body.utf8).write(to: lproj.appendingPathComponent("Localizable.strings"))
        }
        let bundle = try #require(Bundle(path: dir.path))
        return (dir, bundle)
    }

    @Test("English lookup deduplicates candidates instead of probing 'en' twice")
    func enCandidatesAreDeduplicated() {
        #expect(Localization.candidates(for: "en") == ["en"])
        #expect(Localization.candidates(for: "pl") == ["pl", "en"])
        #expect(Localization.candidates(for: "de") == ["de", "en"])
    }

    @Test("Resolved .lproj bundles are cached per root bundle and language")
    func lprojBundleCacheReusesResolvedBundle() throws {
        let (dir, bundle) = try makeFixtureBundle([
            "en": ["greeting": "Hello"],
            "pl": ["greeting": "Cześć"],
        ])
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(
            Localization.string("greeting", table: "Localizable", fallback: "FB", language: "pl", root: bundle)
                == "Cześć"
        )

        let first = try #require(Localization.lprojBundle(for: "pl", in: bundle))
        let second = try #require(Localization.lprojBundle(for: "pl", in: bundle))
        #expect(first === second)

        // Removing the .lproj directory on disk still returns the cached Bundle instance.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("pl.lproj"))
        let cachedAfterRemoval = try #require(Localization.lprojBundle(for: "pl", in: bundle))
        #expect(cachedAfterRemoval === first)

        // A missing language falls back to English and caches the nil miss cleanly.
        #expect(
            Localization.string("greeting", table: "Localizable", fallback: "FB", language: "ja", root: bundle)
                == "Hello"
        )
        #expect(Localization.lprojBundle(for: "ja", in: bundle) == nil)

        // Distinct fixture bundles never collide in the cache.
        let (otherDir, otherBundle) = try makeFixtureBundle([
            "pl": ["greeting": "Hej"],
        ])
        defer { try? FileManager.default.removeItem(at: otherDir) }
        #expect(
            Localization.string("greeting", table: "Localizable", fallback: "FB", language: "pl", root: otherBundle)
                == "Hej"
        )
    }

    @Test("Switching Localization.setOverride updates resolved language and lookups")
    @MainActor
    func overrideSwitchingChangesResolvedLanguageAndLookup() throws {
        let (dir, bundle) = try makeFixtureBundle([
            "en": ["greeting": "Hello"],
            "pl": ["greeting": "Cześć"],
            "de": ["greeting": "Hallo"],
        ])
        defer {
            Localization.setOverride(nil)
            try? FileManager.default.removeItem(at: dir)
        }

        Localization.setOverride("pl")
        #expect(Localization.resolvedCode == "pl")
        #expect(
            Localization.string(
                "greeting", table: "Localizable", fallback: "FB", language: Localization.resolvedCode, root: bundle
            ) == "Cześć"
        )

        Localization.setOverride("de")
        #expect(Localization.resolvedCode == "de")
        #expect(
            Localization.string(
                "greeting", table: "Localizable", fallback: "FB", language: Localization.resolvedCode, root: bundle
            ) == "Hallo"
        )

        Localization.setOverride("en")
        #expect(Localization.resolvedCode == "en")
        #expect(
            Localization.string(
                "greeting", table: "Localizable", fallback: "FB", language: Localization.resolvedCode, root: bundle
            ) == "Hello"
        )
    }
}
