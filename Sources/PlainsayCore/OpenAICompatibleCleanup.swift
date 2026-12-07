import Foundation

/// Cleanup via any `/v1/chat/completions` endpoint.
///
/// One client for OpenRouter, OpenAI, Groq, Together, a local Ollama, or
/// anything else speaking the same dialect — the differences between them are
/// a base URL, a key, and a model name.
public struct OpenAICompatibleCleanupService: TextCleaning, TextEditing {
    private let baseURL: String
    private let apiKey: String
    private let model: String
    private let session: URLSession
    private let timeout: TimeInterval
    /// OpenRouter asks for these so usage shows up attributed rather than
    /// anonymous. Harmless everywhere else.
    private let refererHeader: String?
    private let titleHeader: String?

    public init(
        baseURL: String,
        apiKey: String,
        model: String,
        timeout: TimeInterval = 8.0,
        refererHeader: String? = "https://plainsay.app",
        titleHeader: String? = "Plainsay",
        session: URLSession = .shared
    ) {
        var trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmedBase.hasSuffix("/") { trimmedBase.removeLast() }
        self.baseURL = trimmedBase
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.timeout = timeout
        self.refererHeader = refererHeader
        self.titleHeader = titleHeader
        self.session = session
    }

    public func clean(_ transcript: String, dictionary: TermDictionary, style: CleanupStyle) async throws -> String {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        return try await generate(
            system: CleanupPrompt.systemInstruction(dictionaryHint: dictionary.cleanupHint(), style: style),
            user: CleanupPrompt.userMessage(trimmed), outputCharacterCount: trimmed.count
        )
    }

    public func edit(_ request: VoiceEditRequest) async throws -> String {
        try request.validate()
        return try await generate(system: VoiceEditRequest.systemInstruction,
            user: request.userMessage, outputCharacterCount: request.original.count)
    }

    private func generate(system: String, user: String, outputCharacterCount: Int) async throws -> String {
        guard !apiKey.isEmpty else { throw CleanupError.missingAPIKey }
        guard !model.isEmpty else { throw CleanupError.missingModel }
        guard let url = URL(string: "\(baseURL)/chat/completions"),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw CleanupError.invalidEndpoint(baseURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let refererHeader { request.setValue(refererHeader, forHTTPHeaderField: "HTTP-Referer") }
        if let titleHeader { request.setValue(titleHeader, forHTTPHeaderField: "X-Title") }

        let body: [String: Any] = [
            "model": model,
            "temperature": 0,
            // Without this, OpenRouter defaults to the model's full context
            // (tens of thousands of tokens) and its preflight affordability
            // check rejects that against a capped key, even though the actual
            // output is a small fraction of it.
            "max_tokens": max(1024, outputCharacterCount),
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        try Task.checkCancellation()

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error where error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw CleanupError.timedOut
        }

        guard let http = response as? HTTPURLResponse else { throw CleanupError.emptyResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw CleanupError.http(
                status: http.statusCode,
                body: String(data: data, encoding: .utf8) ?? ""
            )
        }

        if Self.wasTruncated(data) { throw CleanupError.truncated }

        guard let text = Self.extractText(from: data) else { throw CleanupError.emptyResponse }
        return text
    }

    /// True when the choice ended because it ran out of budget. Every endpoint
    /// in this dialect reports that as `finish_reason: "length"`, and every one
    /// of them still answers 200 with the partial text.
    static func wasTruncated(_ data: Data) -> Bool {
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choices = root["choices"] as? [[String: Any]],
            let reason = choices.first?["finish_reason"] as? String
        else { return false }
        return reason == "length"
    }

    static func extractText(from data: Data) -> String? {
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choices = root["choices"] as? [[String: Any]],
            let message = choices.first?["message"] as? [String: Any]
        else { return nil }

        // Reasoning models may return content as an array of parts rather than
        // a bare string.
        let text: String
        if let string = message["content"] as? String {
            text = string
        } else if let parts = message["content"] as? [[String: Any]] {
            text = parts.compactMap { $0["text"] as? String }.joined()
        } else {
            return nil
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
