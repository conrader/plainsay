import Foundation

/// Shared URL validation, header hygiene, and size-bounded HTTP transport for
/// Plainsay's cloud and BYOK network clients.
enum HTTPTransport {
    static let defaultMaxResponseBytes = 2_097_152
    static let maxErrorResponseBytes = 65_536

    enum EndpointSecurity {
        case httpsOnly
        case httpsOrLoopback
        case httpOrHTTPS
    }

    enum TransportError: Error {
        case cancelled
        case timedOut
        case nonHTTPResponse
        case responseTooLarge
        case network(any Error)
    }

    static func hasValidHeaderToken(_ value: String) -> Bool {
        !value.isEmpty && !value.unicodeScalars.contains {
            $0.properties.generalCategory == .control || CharacterSet.controlCharacters.contains($0)
        }
    }

    static func sanitizedHeaderValue(_ value: String) -> String {
        String(value.unicodeScalars.filter {
            $0.properties.generalCategory != .control && !CharacterSet.controlCharacters.contains($0)
        })
    }

    static func validatedURL(_ string: String, security: EndpointSecurity) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              hasAllowedSchemeAndHost(url, security: security),
              url.user == nil,
              url.password == nil
        else { return nil }
        return url
    }

    static func validatedBaseURL(
        _ baseURL: String,
        appending path: String,
        security: EndpointSecurity
    ) -> URL? {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty,
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              let base = URL(string: trimmed),
              hasAllowedSchemeAndHost(base, security: security),
              base.user == nil,
              base.password == nil,
              base.query == nil,
              base.fragment == nil,
              let full = URL(string: "\(trimmed)\(path)"),
              hasAllowedSchemeAndHost(full, security: security),
              full.user == nil,
              full.password == nil
        else { return nil }
        return full
    }

    private static func hasAllowedSchemeAndHost(_ url: URL, security: EndpointSecurity) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty
        else { return false }

        switch security {
        case .httpsOnly:
            return scheme == "https"
        case .httpsOrLoopback:
            return scheme == "https" || (scheme == "http" && isLoopbackHost(host))
        case .httpOrHTTPS:
            return scheme == "https" || scheme == "http"
        }
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = (host.hasPrefix("[") && host.hasSuffix("]"))
            ? String(host.dropFirst().dropLast())
            : host
        return normalized == "localhost" || normalized == "127.0.0.1" || normalized == "::1"
    }

    static func send(
        _ request: URLRequest,
        via session: URLSession,
        maxResponseBytes: Int = defaultMaxResponseBytes
    ) async throws(TransportError) -> (statusCode: Int, data: Data) {
        if Task.isCancelled {
            throw TransportError.cancelled
        }

        var uncachedRequest = request
        uncachedRequest.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (bytes, response) = try await session.bytes(for: uncachedRequest)
            var completedStream = false
            defer {
                if !completedStream {
                    bytes.task.cancel()
                }
            }
            guard let http = response as? HTTPURLResponse else {
                throw TransportError.nonHTTPResponse
            }

            let isSuccess = (200..<300).contains(http.statusCode)
            let limit = isSuccess ? maxResponseBytes : min(maxResponseBytes, maxErrorResponseBytes)
            if isSuccess, http.expectedContentLength > Int64(limit) {
                throw TransportError.responseTooLarge
            }

            var data = Data()
            if http.expectedContentLength > 0 {
                data.reserveCapacity(min(Int(http.expectedContentLength), limit))
            }

            var truncatedError = false
            for try await byte in bytes {
                if data.count >= limit {
                    if isSuccess {
                        throw TransportError.responseTooLarge
                    } else {
                        truncatedError = true
                        break
                    }
                }
                data.append(byte)
            }
            if !truncatedError {
                completedStream = true
            }

            if Task.isCancelled {
                throw TransportError.cancelled
            }
            return (http.statusCode, data)
        } catch let error as TransportError {
            throw error
        } catch let error where error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
            throw TransportError.cancelled
        } catch let error as URLError where error.code == .timedOut {
            throw TransportError.timedOut
        } catch {
            throw TransportError.network(error)
        }
    }
}
