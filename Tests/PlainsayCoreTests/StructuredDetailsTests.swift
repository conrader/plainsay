import Foundation
import Testing
@testable import PlainsayCore

@Suite("Structured details extraction")
struct StructuredDetailsTests {
    @Test("Extracts HTTP and HTTPS URLs and trims trailing sentence punctuation")
    func extractsURLs() {
        let text = "Visit https://plainsay.app/docs, or http://example.com/path?a=1."
        let spans = StructuredDetails.spans(in: text)

        #expect(spans.map(\.kind) == [.url, .url])
        #expect(spans.map(\.value) == [
            "https://plainsay.app/docs",
            "http://example.com/path?a=1",
        ])
    }

    @Test("Extracts email addresses including plus tags and subdomains")
    func extractsEmails() {
        let text = "Email support+billing@plainsay.app or jane.doe@sub.example.org!"
        let spans = StructuredDetails.spans(in: text)

        #expect(spans.map(\.kind) == [.email, .email])
        #expect(spans.map(\.value) == [
            "support+billing@plainsay.app",
            "jane.doe@sub.example.org",
        ])
    }

    @Test("Extracts currency, percentages, versions, dates, and times as numbers")
    func extractsNumbers() {
        let text = "Total $42.50, discount 15%, version 2.1.0 on 2026-04-01 at 14:30 and 100€."
        let spans = StructuredDetails.spans(in: text)

        #expect(spans.map(\.kind) == Array(repeating: .number, count: 6))
        #expect(spans.map(\.value) == [
            "$42.50",
            "15%",
            "2.1.0",
            "2026-04-01",
            "14:30",
            "100€",
        ])
    }

    @Test("Extracts mixed URL, email, and number spans with accurate UTF-16 ranges and values")
    func extractsMixedDetailsAndRanges() {
        let text = "Ping team@plainsay.app about https://plainsay.app for 3 items."
        let ns = text as NSString
        let spans = StructuredDetails.spans(in: text)

        #expect(spans.count == 3)
        #expect(spans.map(\.kind) == [.email, .url, .number])
        #expect(spans.map(\.value) == ["team@plainsay.app", "https://plainsay.app", "3"])
        #expect(spans.map { ns.substring(with: $0.range) } == ["team@plainsay.app", "https://plainsay.app", "3"])
        #expect(
            StructuredDetails.values(in: text) == [
                "team@plainsay.app",
                "https://plainsay.app",
                "3",
            ]
        )
    }

    @Test("Returns empty results when no structured details are present")
    func plainTextProducesNoSpans() {
        let text = "No structured details here at all."
        #expect(StructuredDetails.spans(in: text).isEmpty)
        #expect(StructuredDetails.values(in: text).isEmpty)
    }

    @Test("Shared compiled regex is safe under concurrent invocations")
    func concurrentInvocationsAreConsistent() {
        let text = "Contact dev@plainsay.app at https://plainsay.app for $19.99 (20% off)."
        let expected = StructuredDetails.spans(in: text)

        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            #expect(StructuredDetails.spans(in: text) == expected)
        }
    }
}
