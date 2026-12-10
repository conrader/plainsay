import Foundation
import Testing
@testable import PlainsayCore

private func rules(_ pairs: [(String, String)]) -> ReplacementRuleSet {
    ReplacementRuleSet(rules: pairs.map { ReplacementRule(from: $0.0, to: $0.1) })
}

private func scalars(_ s: String) -> [Unicode.Scalar] { Array(s.unicodeScalars) }

@Suite("Replacement rules: one-pass exact-phrase matcher")
struct ReplacementRuleMatcherTests {
    @Test("Whole words only; URLs, e-mail, handles, domains and file names stay")
    func boundaries() {
        let set = rules([("jason", "JSON")])
        #expect(set.apply(to: "Send the jason file.").text == "Send the JSON file.")
        #expect(set.apply(to: "Send the jason.").text == "Send the JSON.")
        #expect(set.apply(to: "jason, then jason").count == 2)
        for untouched in ["jasonette", "my_jason", "jason@example.com", "https://jason.dev",
                          "https://example.com/jason/x", "see jason.dev today", "open jason.txt",
                          "ping @jason", "v2.jason"] {
            let result = set.apply(to: untouched)
            #expect(result.text == untouched, "\(untouched)")
            #expect(result.count == 0, "\(untouched)")
        }
    }

    @Test("A phrase matches across spaces and tabs but never across a line break")
    func whitespace() {
        let set = rules([("plain say", "Plainsay")])
        #expect(set.apply(to: "I use plain  say daily").text == "I use Plainsay daily")
        #expect(set.apply(to: "I use plain\tsay daily").text == "I use Plainsay daily")
        #expect(set.apply(to: "I use plain\u{00A0}say daily").text == "I use Plainsay daily")
        for untouched in ["plain\nsay", "plain\r\nsay", "plain\n\nsay", "plain\u{2028}say"] {
            #expect(set.apply(to: untouched).count == 0, "\(untouched.debugDescription)")
        }
    }

    @Test("E-mail layout and translated output: line breaks around a match survive")
    func layout() {
        let set = rules([("jason", "JSON")])
        let mail = "Hi Anna,\n\nThe jason export is ready.\n\nBest,\nKonrad"
        #expect(set.apply(to: mail).text == "Hi Anna,\n\nThe JSON export is ready.\n\nBest,\nKonrad")
        let polish = "Cześć,\n\nplik jason jest gotowy."
        #expect(set.apply(to: polish).text == "Cześć,\n\nplik JSON jest gotowy.")
    }

    @Test("One pass: output is never rescanned")
    func onePass() {
        let set = rules([("alpha", "beta"), ("beta", "gamma")])
        let result = set.apply(to: "alpha beta")
        #expect(result.text == "beta gamma")
        #expect(result.count == 2)
    }

    @Test("Longest phrase wins at the same position")
    func longestFirst() {
        let set = rules([("claude", "Claude"), ("claude code", "Claude Code")])
        #expect(set.apply(to: "claude code and claude").text == "Claude Code and Claude")
        #expect(set.apply(to: "claude coder").text == "Claude coder")
    }

    @Test("Case: target verbatim, sentence-start capital kept, idempotent")
    func casing() {
        #expect(rules([("pyton", "python")]).apply(to: "Pyton is fun").text == "Python is fun")
        #expect(rules([("pyton", "python")]).apply(to: "I like pyton").text == "I like python")
        let iphone = rules([("iphone", "iPhone")])
        let once = iphone.apply(to: "IPHONE")
        #expect(once.text == "iPhone")
        let twice = iphone.apply(to: once.text)
        #expect(twice.text == "iPhone")
        #expect(twice.count == 0)
        #expect(rules([("jira", "Jira")]).apply(to: "Jira is open").count == 0)
    }

    @Test("Diacritic-sensitive: laska never touches łaska")
    func diacritics() {
        let set = rules([("laska", "Laska")])
        #expect(set.apply(to: "o łaskę i łaska").count == 0)
        #expect(set.apply(to: "laska").text == "Laska")
        #expect(rules([("Łukasz", "Łucjan")]).apply(to: "ŁUKASZ i łukasz").count == 2)
    }

    @Test("Whole-word boundaries include combining marks that survive NFC")
    func combiningMarkBoundaries() {
        let set = rules([("daq", "data")])
        let result = set.apply(to: "daq\u{0308} q\u{0308}daq q\u{0308}.daq daq")
        #expect(result.text == "daq\u{0308} q\u{0308}daq q\u{0308}.daq data")
        #expect(result.count == 1)
    }

    @Test("Polish inflection: only the exact form is replaced")
    func inflection() {
        let set = rules([("Kowalsky", "Kowalski")])
        #expect(set.apply(to: "Pan Kowalsky dzwonił.").text == "Pan Kowalski dzwonił.")
        #expect(set.apply(to: "Rozmawiałem z Kowalskyego.").count == 0)
        #expect(rules([("jason", "JSON")]).apply(to: "Rozmawiałem z Jasonem.").count == 0)
    }

    @Test("NFD text and NFD rules still match; untouched text keeps its bytes")
    func normalization() {
        let nfdText = "plik dz\u{0307}ejson jest gotowy"        // ż decomposed
        #expect(rules([("dżejson", "JSON")]).apply(to: nfdText).text == "plik JSON jest gotowy")
        #expect(rules([("dz\u{0307}ejson", "JSON")]).apply(to: "plik dżejson").text == "plik JSON")
        let unrelated = "zaz\u{0307}o\u{0301}łć gęślą jaźń"
        let result = rules([("jason", "JSON")]).apply(to: unrelated)
        #expect(result.count == 0)
        #expect(scalars(result.text) == scalars(unrelated))
    }

    @Test("Numbers inside times, decimals and versions are not split")
    func numericGuard() {
        let set = rules([("10", "ten")])
        #expect(set.apply(to: "Meet at 10:30, version 1.10, 10,5%").count == 0)
        #expect(set.apply(to: "I have 10 apples").text == "I have ten apples")
    }

    @Test("Disabled rules and the master switch change nothing")
    func disabled() {
        var set = rules([("jason", "JSON")])
        set.setEnabled(false, id: set.rules[0].id)
        #expect(set.apply(to: "the jason file").count == 0)
        var off = rules([("jason", "JSON")])
        off.isEnabled = false
        let result = off.apply(to: "the jason file")
        #expect(result.text == "the jason file")
        #expect(result.count == 0)
        #expect(ReplacementRuleSet().apply(to: "the jason file").count == 0)
    }

    @Test("Editing: upsert by phrase key, limit, inverse lookup, remove")
    func editing() {
        var set = rules([("jason", "JSON")])
        let replaced = set.upsert(ReplacementRule(from: "  JASON ", to: "Json"))
        #expect(replaced)
        #expect(set.rules.count == 1)
        #expect(set.rule(forFrom: "jason")?.to == "Json")
        set.rules[0].to = "JSON"
        #expect(set.inverse(of: "JSON", "jason")?.id == set.rules[0].id)
        #expect(set.inverse(of: "json", "Jason") != nil)
        #expect(set.inverse(of: "jason", "JSON") == nil)
        var full = ReplacementRuleSet(rules: (0..<ReplacementRuleSet.limit).map {
            ReplacementRule(from: "term\($0)x", to: "Term\($0)X")
        })
        let appendedPastLimit = full.upsert(ReplacementRule(from: "another", to: "Another"))
        #expect(!appendedPastLimit)
        #expect(full.rules.count == ReplacementRuleSet.limit)
        let replacedAtLimit = full.upsert(ReplacementRule(from: "term0x", to: "TERM0X"))
        #expect(replacedAtLimit)
        set.remove(id: set.rules[0].id)
        #expect(set.rules.isEmpty)
    }
}

@Suite("Replacement rules: compiled matcher cache")
struct ReplacementRuleMatcherCacheTests {
    private func uniqueSet(_ suffix: String, to target: String = "Target") -> ReplacementRuleSet {
        ReplacementRuleSet(rules: [
            ReplacementRule(from: "cacheprobe_\(suffix)", to: target)
        ])
    }

    @Test("Repeated apply calls with unchanged rules hit the cache")
    func repeatedApplyHitsCache() {
        let cache = ReplacementRuleSet.CompiledMatcherCache()
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var set = uniqueSet(token, to: "MappedValue")
        let input = "Check cacheprobe_\(token) now."

        #expect(!cache.contains(rules: set.rules))
        let first = set.apply(to: input, using: cache)
        #expect(first.text == "Check MappedValue now.")
        #expect(first.count == 1)
        #expect(cache.stats() == .init(entries: 1, hits: 0, misses: 1))
        #expect(cache.contains(rules: set.rules))

        let second = set.apply(to: input, using: cache)
        #expect(second.text == first.text)
        #expect(second.count == first.count)
        #expect(cache.stats() == .init(entries: 1, hits: 1, misses: 1))

        // Retired targets are never part of the cache key.
        set.retiredTargets = [RetiredRuleTarget(to: "OldSecret", retiredAt: Date())]
        let third = set.apply(to: input, using: cache)
        #expect(third.text == first.text)
        #expect(cache.stats() == .init(entries: 1, hits: 2, misses: 1))
    }

    @Test("Updating, disabling, or clearing rules invalidates the cached key")
    func updatingOrClearingInvalidates() {
        let cache = ReplacementRuleSet.CompiledMatcherCache()
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var set = uniqueSet(token, to: "FirstTarget")
        let input = "Value cacheprobe_\(token) here."

        #expect(set.apply(to: input, using: cache).text == "Value FirstTarget here.")
        #expect(cache.contains(rules: set.rules))

        // Retargeting produces a new key and updated replacement.
        set.upsert(ReplacementRule(from: "cacheprobe_\(token)", to: "SecondTarget"))
        #expect(!cache.contains(rules: set.rules))
        #expect(set.apply(to: input, using: cache).text == "Value SecondTarget here.")
        #expect(cache.contains(rules: set.rules))

        // Disabling the only rule does not use or insert a cached matcher.
        set.setEnabled(false, id: set.rules[0].id)
        #expect(!cache.contains(rules: set.rules))
        let disabledResult = set.apply(to: input, using: cache)
        #expect(disabledResult.text == input)
        #expect(disabledResult.count == 0)
        #expect(!cache.contains(rules: set.rules))

        // Clearing all rules leaves nothing cached for the empty set.
        set.remove(id: set.rules[0].id)
        let clearedResult = set.apply(to: input, using: cache)
        #expect(clearedResult.text == input)
        #expect(clearedResult.count == 0)
        #expect(!cache.contains(rules: set.rules))
    }

    @Test("Cache is bounded to 4 entries and evicts the least recently used entry")
    func boundedLRUEviction() {
        let cache = ReplacementRuleSet.CompiledMatcherCache()
        let prefix = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let sets = (0..<5).map { uniqueSet("\(prefix)_\($0)", to: "Out\($0)") }

        for (index, set) in sets.prefix(4).enumerated() {
            #expect(set.apply(to: "cacheprobe_\(prefix)_\(index)", using: cache).text == "Out\(index)")
        }
        #expect(cache.stats() == .init(entries: 4, hits: 0, misses: 4))

        // Touch sets[0] so sets[1] becomes the least recently used entry.
        _ = sets[0].apply(to: "cacheprobe_\(prefix)_0", using: cache)
        #expect(cache.stats() == .init(entries: 4, hits: 1, misses: 4))

        // Inserting sets[4] must keep cache size == 4 and evict sets[1].
        #expect(sets[4].apply(to: "cacheprobe_\(prefix)_4", using: cache).text == "Out4")
        #expect(cache.stats() == .init(entries: 4, hits: 1, misses: 5))
        #expect(!cache.contains(rules: sets[1].rules))
        #expect(cache.contains(rules: sets[0].rules))
        #expect(cache.contains(rules: sets[4].rules))
    }

    @Test("Cached matcher is safe to reuse concurrently across tasks")
    func concurrentApplyIsThreadSafe() async {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let set = ReplacementRuleSet(rules: [
            ReplacementRule(from: "cacheprobe_\(token)", to: "Mapped"),
            ReplacementRule(from: "dżejson_\(token)", to: "JSON"),
        ])
        let input = "Send cacheprobe_\(token) and dżejson_\(token) now."
        let expected = "Send Mapped and JSON now."

        await withTaskGroup(of: (String, Int).self) { group in
            for _ in 0..<16 {
                group.addTask {
                    set.apply(to: input)
                }
            }
            for await result in group {
                #expect(result.0 == expected)
                #expect(result.1 == 2)
            }
        }
    }
}
