import Foundation

/// Cleanup via Anthropic's Messages API.
///
/// A separate implementation because Anthropic's API is not the OpenAI chat-
/// completions dialect `OpenAICompatibleCleanupService` speaks — different
/// auth header, a required version header, and system prompt as a top-level
/// field rather than a message.
public struct AnthropicCleanupService: TextCleaning, TextEditing {
    public static let defaultModel = "claude-haiku-4-5"
    /// Safe upper bound accepted across Claude model families so very long
    /// transcripts cannot exceed a model's output-token limit and trigger HTTP 400.
    static let maxOutputTokensCeiling = 8_192

    private let apiKey: String
    private let model: String
    private let timeout: TimeInterval
    private let session: URLSession

    public init(
        apiKey: String,
        model: String = AnthropicCleanupService.defaultModel,
        timeout: TimeInterval = 8.0,
        session: URLSession = .shared
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmedModel.isEmpty ? Self.defaultModel : trimmedModel
        self.timeout = timeout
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
        guard HTTPTransport.hasValidHeaderToken(apiKey) else { throw CleanupError.missingAPIKey }

        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let body: [String: Any] = [
            "model": model,
            "max_tokens": min(Self.maxOutputTokensCeiling, max(1024, outputCharacterCount / 2)),
            "temperature": 0,
            "system": system,
            "messages": [
                ["role": "user", "content": user]
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let statusCode: Int
        let data: Data
        do {
            (statusCode, data) = try await HTTPTransport.send(request, via: session)
        } catch HTTPTransport.TransportError.cancelled {
            throw CancellationError()
        } catch HTTPTransport.TransportError.timedOut {
            throw CleanupError.timedOut
        } catch HTTPTransport.TransportError.nonHTTPResponse, HTTPTransport.TransportError.responseTooLarge {
            throw CleanupError.emptyResponse
        } catch HTTPTransport.TransportError.network(let error) {
            throw error
        }

        guard (200..<300).contains(statusCode) else {
            throw CleanupError.http(status: statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }

        if Self.wasTruncated(data) { throw CleanupError.truncated }

        guard let text = Self.extractText(from: data) else { throw CleanupError.emptyResponse }
        return text
    }

    /// True when the model stopped at `max_tokens` rather than finishing. The
    /// response is a 200 carrying a fragment, so nothing else distinguishes it.
    static func wasTruncated(_ data: Data) -> Bool {
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let reason = root["stop_reason"] as? String
        else { return false }
        return reason == "max_tokens"
    }

    /// Pulls the concatenated text blocks out of a Messages API response.
    static func extractText(from data: Data) -> String? {
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let blocks = root["content"] as? [[String: Any]]
        else { return nil }

        let text = blocks
            .compactMap { block -> String? in
                guard (block["type"] as? String ?? "text") == "text" else { return nil }
                return block["text"] as? String
            }
            .joined()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
