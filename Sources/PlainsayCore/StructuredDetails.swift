import Foundation

/// URLs, e-mail addresses and numbers (money, times, dates, versions,
/// percentages) found by one regular expression, with their ranges.
///
/// This is the regex half of `VoiceEditReview.details`, split out so callers
/// can (a) know *where* a detail sits, not only that it exists, and (b) use it
/// without the NLTagger name half. Replacement rules need both: they skip
/// matches inside a URL or e-mail span, and their factual guard must not treat
/// person, organization or place names as facts. That would suppress the
/// spelling fixes the feature exists for, such as `jason→JSON` or
/// `Kowalsky→Kowalski`.
public enum StructuredDetails {
    public enum Kind: Sendable, Equatable { case url, email, number }

    public struct Span: Sendable, Equatable {
        public let kind: Kind
        /// UTF-16 range in the string that was scanned.
        public let range: NSRange
        /// The matched text with trailing sentence punctuation trimmed, as
        /// `VoiceEditReview.details` reports it.
        public let value: String
    }

    // Same alternatives as the original single pattern in VoiceEdit.swift;
    // the capture groups only label which alternative matched.
    // Compiled once: Foundation documents NSRegularExpression as immutable,
    // Sendable, and thread-safe for concurrent matching on macOS 14+ / Swift 6.
    private static let pattern =
        #"(https?://[^\s<>]+)|([\w.+-]+@[\w.-]+\.[\p{L}]{2,})|([\p{Sc}]?\d+(?:[.,:/-]\d+)*(?:\s?%|[\p{Sc}])?)"#

    private static let regex: NSRegularExpression = try! NSRegularExpression(pattern: pattern)

    public static func spans(in text: String) -> [Span] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            let kind: Kind = match.range(at: 1).location != NSNotFound ? .url
                : match.range(at: 2).location != NSNotFound ? .email : .number
            let raw = ns.substring(with: match.range)
            if kind == .url {
                let value = trimURLTrailingPunctuation(raw)
                let range = NSRange(location: match.range.location, length: (value as NSString).length)
                return Span(kind: kind, range: range, value: value)
            }
            let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;!?"))
            return Span(kind: kind, range: match.range, value: value)
        }
    }

    /// Strips trailing sentence punctuation, quotes, and unmatched closing
    /// delimiters from a URL match while preserving balanced parentheses or
    /// brackets that belong to the URL itself (e.g. Wikipedia paths).
    private static func trimURLTrailingPunctuation(_ raw: String) -> String {
        var trimmed = raw
        while let last = trimmed.last {
            if ".,;!?:".contains(last) || last == "\"" || last == "'" {
                trimmed.removeLast()
            } else if last == ")", count(of: ")", in: trimmed) > count(of: "(", in: trimmed) {
                trimmed.removeLast()
            } else if last == "]", count(of: "]", in: trimmed) > count(of: "[", in: trimmed) {
                trimmed.removeLast()
            } else if last == "}", count(of: "}", in: trimmed) > count(of: "{", in: trimmed) {
                trimmed.removeLast()
            } else {
                break
            }
        }
        return trimmed
    }

    private static func count(of character: Character, in string: String) -> Int {
        string.reduce(into: 0) { count, c in
            if c == character { count += 1 }
        }
    }

    /// The set of detail values, exactly what the regex part of
    /// `VoiceEditReview.details` produced before this helper existed.
    public static func values(in text: String) -> Set<String> {
        Set(spans(in: text).map(\.value))
    }
}
