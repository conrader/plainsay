import Foundation

/// User-supplied vocabulary: names, jargon, and product names that speech
/// models mangle phonetically. Engines with prompt support use it to bias ASR;
/// every engine can use it to repair spellings during cleanup.
public struct TermDictionary: Codable, Sendable, Equatable {
    public var terms: [String]

    public init(terms: [String] = []) {
        self.terms = terms
    }

    public var isEmpty: Bool { normalizedTerms.isEmpty }

    /// Trimmed, de-duplicated, order-preserving.
    public var normalizedTerms: [String] {
        var seen = Set<String>()
        return terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { seen.insert($0.lowercased()).inserted }
    }

    /// Prompt text conditioning Whisper's decoder toward these spellings.
    ///
    /// Phrased as a full sentence a real transcript could plausibly contain,
    /// not a "Label: term, term" list. Whisper's prompt is prior *transcript*
    /// text the decoder continues from, and "Label:" is exactly the shape of
    /// a speaker-label line in the subtitle/interview data it trained on —
    /// observed in the wild turning into a hallucinated name or fragment of
    /// the word "Glossary" pasted onto the front of real dictation (e.g. a
    /// transcript starting "Grzegorz:" or "Glosary C:" with no such word ever
    /// spoken). A natural sentence with no label-like colon at its start
    /// doesn't invite that continuation.
    public func asrPrompt(maxCharacters: Int = 800) -> String? {
        let terms = normalizedTerms
        guard !terms.isEmpty else { return nil }

        var included: [String] = []
        var length = 0
        for term in terms {
            let cost = term.count + 2
            if length + cost > maxCharacters { break }
            included.append(term)
            length += cost
        }
        guard !included.isEmpty else { return nil }
        return "This recording may mention \(Self.naturalList(included))."
    }

    /// "a", "a and b", or "a, b, and c" — deterministic regardless of the
    /// user's system locale, unlike `ListFormatter`, so the prompt this feeds
    /// to the decoder doesn't silently change shape across machines.
    private static func naturalList(_ items: [String]) -> String {
        switch items.count {
        case 1: items[0]
        case 2: "\(items[0]) and \(items[1])"
        default: items.dropLast().joined(separator: ", ") + ", and " + items[items.count - 1]
        }
    }

    /// Term list injected into the cleanup prompt so the LLM can fix spellings
    /// the decoder got wrong.
    public func cleanupHint() -> String? {
        let terms = normalizedTerms
        guard !terms.isEmpty else { return nil }
        return terms.joined(separator: ", ")
    }

    /// Fixes ASR mishearings of vocabulary terms directly in the transcript,
    /// entirely locally and independent of the editing pass.
    ///
    /// Parakeet has no decoder-prompt path at all, so without this, a term
    /// only ever had a chance to be corrected when editing was enabled — with
    /// it off, the vocabulary silently did nothing. This runs unconditionally
    /// right after transcription, before editing, so a corrected spelling
    /// benefits both the raw transcript and whatever editing does with it.
    ///
    /// Purely local string matching, no network or model call: folds away
    /// case, diacritics, and spacing, then looks for a close match at each
    /// word position (and a one-word-wider or narrower window, since the
    /// model may have merged or split a term into a different number of
    /// words than it was typed). The allowed edit distance scales with term
    /// length, so short terms only ever match exactly — a two- or
    /// three-letter term fuzzy-matching half the words in a sentence would
    /// make this worse than doing nothing.
    public func applyCorrections(to text: String) -> String {
        let terms = normalizedTerms
        guard !terms.isEmpty, !text.isEmpty else { return text }

        let candidates = terms
            .compactMap { term -> Candidate? in
                let key = Self.foldedKey(term)
                guard !key.isEmpty else { return nil }
                let keyLength = key.count
                let wordCount = max(1, Self.tokenize(term).filter { !$0.word.isEmpty }.count)
                return Candidate(
                    term: term,
                    key: key,
                    keyLength: keyLength,
                    maxAllowedDistance: Self.maxAllowedDistance(forKeyLength: keyLength),
                    sizes: max(1, wordCount - 1)...(wordCount + 1)
                )
            }
            .sorted { $0.keyLength > $1.keyLength }
        guard !candidates.isEmpty else { return text }

        let tokens = Self.tokenize(text)
        guard !tokens.isEmpty else { return text }

        let maxWindowSize = candidates.reduce(0) { max($0, $1.sizes.upperBound) }
        var windowCache = [WindowKey?](repeating: nil, count: maxWindowSize + 1)
        var result = ""
        var index = 0

        while index < tokens.count {
            // Leading punctuation or whitespace produces an empty-word token.
            // Never start a candidate window on it — otherwise a 2-token window
            // spanning ("", "\"") + ("Plainsay", "\"") matches "Plainsay" and
            // silently drops the opening quote or parenthesis.
            guard !tokens[index].word.isEmpty else {
                result += tokens[index].trailing
                index += 1
                continue
            }

            // A multi-word window may only bridge horizontal whitespace or a
            // word-internal joiner (hyphen, dot, slash, apostrophe with no
            // surrounding space). Never merge words across sentence or clause
            // punctuation (". ", ", ", "\n", " (", etc.).
            let upperLimit = min(maxWindowSize, tokens.count - index)
            var maxSizeAtIndex = 1
            while maxSizeAtIndex < upperLimit,
                  Self.isBridgeableSeparator(tokens[index + maxSizeAtIndex - 1].trailing),
                  !tokens[index + maxSizeAtIndex].word.isEmpty {
                maxSizeAtIndex += 1
            }

            for size in 1...maxSizeAtIndex {
                windowCache[size] = nil
            }

            // Every candidate and window width is scored, then the best one
            // wins. Taking the first acceptable match instead — which is what
            // this did — meant the longest term that merely cleared the
            // threshold beat a shorter one that matched exactly, so an exact
            // spelling in the transcript could be rewritten into a different
            // term the speaker never said.
            var best: Match?

            for candidate in candidates {
                for size in candidate.sizes {
                    guard size <= maxSizeAtIndex else { break }

                    let window: WindowKey
                    if let cached = windowCache[size] {
                        window = cached
                    } else {
                        let key = Self.foldedKey(
                            tokens[index..<(index + size)].map(\.word).joined(separator: " ")
                        )
                        let computed = WindowKey(key: key, length: key.count)
                        windowCache[size] = computed
                        window = computed
                    }
                    guard !window.key.isEmpty else { continue }

                    let allowableDistance = candidate.maxAllowedDistance
                    guard abs(window.length - candidate.keyLength) <= allowableDistance else { continue }

                    let distance: Int
                    if window.key == candidate.key {
                        distance = 0
                    } else if allowableDistance == 0 {
                        continue
                    } else {
                        distance = Self.levenshteinDistance(window.key, candidate.key)
                    }
                    guard distance <= allowableDistance else { continue }

                    let match = Match(term: candidate.term, size: size, distance: distance, keyLength: candidate.keyLength)
                    if best.map({ match.beats($0) }) ?? true { best = match }
                }
            }

            let matchedTerm = best?.term
            let matchedSize = best?.size ?? 1

            if let matchedTerm {
                result += matchedTerm
                result += tokens[index + matchedSize - 1].trailing
                index += matchedSize
            } else {
                result += tokens[index].word
                result += tokens[index].trailing
                index += 1
            }
        }

        return result
    }

    /// A term matched against one window of the transcript.
    private struct Match {
        let term: String
        let size: Int
        let distance: Int
        let keyLength: Int

        /// Fewer edits always wins. Between equally close matches the longer
        /// term is the more specific one — "Plainsay Cloud" over "Plainsay"
        /// when the speaker said both words.
        func beats(_ other: Match) -> Bool {
            if distance != other.distance { return distance < other.distance }
            return keyLength > other.keyLength
        }
    }

    private struct Candidate {
        let term: String
        let key: String
        let keyLength: Int
        let maxAllowedDistance: Int
        let sizes: ClosedRange<Int>
    }

    private struct WindowKey {
        let key: String
        let length: Int
    }

    private struct Token {
        var word: String
        var trailing: String
    }

    /// Splits text into words paired with whatever non-word text follows
    /// them (spaces, punctuation), so the original text can be reassembled
    /// exactly when nothing in a span gets replaced.
    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var word = ""
        var trailing = ""
        var inWord = false

        for character in text {
            if character.isLetter || character.isNumber {
                if !inWord, !word.isEmpty || !trailing.isEmpty {
                    tokens.append(Token(word: word, trailing: trailing))
                    word = ""
                    trailing = ""
                }
                word.append(character)
                inWord = true
            } else {
                trailing.append(character)
                inWord = false
            }
        }
        if !word.isEmpty || !trailing.isEmpty {
            tokens.append(Token(word: word, trailing: trailing))
        }
        return tokens
    }

    /// Whether the punctuation/whitespace between two adjacent words may be
    /// bridged by a multi-word vocabulary match.
    ///
    /// Horizontal whitespace (`" "`, `"\t"`) bridges split words (`"plain say"`
    /// → `"Plainsay"`). Word-internal joiners (`"-"`, `"."`, `"/"`, `"'"`, `"’"`)
    /// with no whitespace bridge compound spellings (`"plain-say"`, `"node.js"`,
    /// `"o'brien"`). Sentence/clause punctuation (`". "`, `", "`, `"; "`, `" ("`,
    /// `"\""`) and line breaks (`"\n"`, `"\r"`) never bridge.
    private static func isBridgeableSeparator(_ separator: String) -> Bool {
        guard !separator.isEmpty else { return false }
        if separator.unicodeScalars.allSatisfy({ CharacterSet.whitespaces.contains($0) }) {
            return true
        }
        return separator.count == 1 && wordInternalJoiners.contains(separator)
    }

    private static let wordInternalJoiners: Set<String> = ["-", "–", ".", "/", "'", "’"]

    /// Lowercased, diacritic-folded, punctuation-stripped — so "Plainsay",
    /// "plain say", and "PlainSay" all fold to the same comparison key.
    /// Also folds Latin stroke/slash letters that do not decompose under
    /// Foundation's `.diacriticInsensitive` (most notably Polish `ł`/`Ł`).
    static func foldedKey(_ text: String) -> String {
        let alphanumerics = CharacterSet.alphanumerics
        return String(
            text
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                .unicodeScalars
                .filter { alphanumerics.contains($0) }
                .map { scalar -> Character in
                    switch scalar.value {
                    case 0x0142: "l" // ł (Polish)
                    case 0x00F8: "o" // ø (Nordic)
                    case 0x0111: "d" // đ (Croatian/Vietnamese)
                    case 0x0131: "i" // ı (Turkish dotless i)
                    default: Character(scalar)
                    }
                }
        )
    }

    /// Roughly one edit per six characters, so the budget stays a small
    /// fraction of the term however long it is.
    ///
    /// This used to allow two edits from four characters up, which is half of
    /// a four-letter word and a third of a six-letter one — wide enough that
    /// ordinary vocabulary fell inside it. A five-letter term like "Vised"
    /// sits exactly two edits from both "revised" and "advised", so adding it
    /// silently rewrote those real words every time they were spoken, and the
    /// speaker had no way to tell the dictionary had done it.
    ///
    /// Repairing a badly-misheard short term is not this function's job.
    /// `asrPrompt` biases the decoder toward the spelling before the mistake
    /// happens, and `cleanupHint` gives the editing model the term with
    /// enough surrounding context to judge whether it was meant — both of
    /// which can tell "advised" from a mangled product name. Blind string
    /// distance cannot, so here it stays conservative.
    private static func maxAllowedDistance(forKeyLength length: Int) -> Int {
        switch length {
        case 0...5: 0
        case 6...11: 1
        case 12...17: 2
        default: 3
        }
    }

    private static func levenshteinDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }

        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)

        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(
                    previous[j] + 1,
                    current[j - 1] + 1,
                    previous[j - 1] + cost
                )
            }
            // Reuse both row buffers. Assignment would share their storage
            // and force a copy when current[0] is written on the next row.
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
