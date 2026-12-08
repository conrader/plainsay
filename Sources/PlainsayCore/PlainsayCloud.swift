import Foundation
import Observation

public enum CloudError: LocalizedError, Equatable {
    case notSignedIn
    case noSubscription(status: String)
    case http(status: Int, message: String)
    case malformedResponse
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .notSignedIn:
            Localization.coreString(
                "cloud.signInRequired", fallback: "Sign in to Plainsay Cloud in Settings › Speech."
            )
        case .noSubscription(let status):
            status == "none"
                ? Localization.coreString(
                    "cloud.noSubscription", fallback: "Plainsay Cloud needs an active subscription."
                )
                : Localization.coreFormat(
                    "cloud.subscriptionStatus", fallback: "Your Plainsay Cloud subscription is %@.", status
                )
        case .http(let status, let message):
            message.isEmpty
                ? Localization.coreFormat(
                    "cloud.httpError", fallback: "Plainsay Cloud returned HTTP %d.", status
                )
                : message
        case .malformedResponse:
            Localization.coreString(
                "cloud.malformedResponse", fallback: "Plainsay Cloud sent something unexpected."
            )
        case .network(let message):
            Localization.coreFormat("cloud.networkError", fallback: "Could not reach Plainsay Cloud: %@", message)
        }
    }
}

/// Talks to the Plainsay subscription service.
///
/// The session token is the only thing that persists; everything spendable is
/// fetched fresh and kept in memory.
@MainActor
@Observable
public final class PlainsayCloudClient {
    public private(set) var account: Account?
    /// Bumped whenever the stored session token changes so `@Observable` views
    /// reading `isSignedIn` or `sessionToken` re-evaluate even when `account`
    /// stays `nil`.
    private var authStateVersion: Int = 0

    public struct Account: Sendable, Equatable {
        public let email: String?
        public let status: String
        public let usedSeconds: Int
        public let limitSeconds: Int

        public var isActive: Bool {
            status == "active" || status == "trialing" || status == "past_due"
        }
    }

    /// Single source of truth for the service host, so `ProviderFactory`
    /// doesn't carry a second hardcoded copy that could drift from this one.
    public nonisolated static let defaultBaseURL = "https://api.plainsay.app"

    /// Exposed so `CloudTranscriptionEngine` talks to the same host this
    /// client was configured for, rather than a second hardcoded copy of it.
    public let baseURL: String
    private let session: URLSession
    private let tokenStore: CloudTokenStoring

    public init(
        baseURL: String = PlainsayCloudClient.defaultBaseURL,
        tokenStore: CloudTokenStoring = KeychainCloudTokenStore(),
        session: URLSession = .shared
    ) {
        var trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmedBase.hasSuffix("/") { trimmedBase.removeLast() }
        self.baseURL = trimmedBase
        self.tokenStore = tokenStore
        self.session = session
    }

    private var currentToken: String? {
        guard let raw = tokenStore.token?.trimmingCharacters(in: .whitespacesAndNewlines),
              HTTPTransport.hasValidHeaderToken(raw)
        else {
            return nil
        }
        return raw
    }

    public var isSignedIn: Bool {
        _ = authStateVersion
        return currentToken != nil
    }

    /// The bearer token `CloudTranscriptionEngine` authenticates with. Only
    /// identifies the account and is revocable server-side — unlike a
    /// provider key, it cannot itself be spent against anyone else's bill.
    public var sessionToken: String? {
        _ = authStateVersion
        return currentToken
    }

    private func setStoredToken(_ token: String?) {
        tokenStore.token = token
        authStateVersion &+= 1
    }

    /// Revokes the current server-side session before removing its local
    /// Keychain token. A network failure deliberately leaves the account
    /// signed in so the user can retry instead of creating an orphaned token
    /// that remains usable until its idle expiry.
    public func signOut() async throws {
        guard let tokenToRevoke = currentToken else {
            account = nil
            return
        }

        do {
            _ = try await post("/v1/auth/signout", body: [:], authorized: true)
        } catch CloudError.http(let status, _) where status == 401 {
            // An expired or already-revoked token has the same desired final
            // state: no live server session and no local credential.
        }

        if currentToken == tokenToRevoke {
            setStoredToken(nil)
            account = nil
        }
    }

    // MARK: - Sign in

    public func requestEmailCode(_ email: String) async throws {
        _ = try await post("/v1/auth/email", body: ["email": email], authorized: false)
    }

    public func verifyEmailCode(_ email: String, code: String) async throws {
        let json = try await post("/v1/auth/email/verify", body: ["email": email, "code": code], authorized: false)
        try storeToken(from: json)
    }

    public func signInWithApple(identityToken: String) async throws {
        let json = try await post("/v1/auth/apple", body: ["identityToken": identityToken], authorized: false)
        try storeToken(from: json)
    }

    private func storeToken(from json: [String: Any]) throws {
        guard let rawToken = json["token"] as? String else { throw CloudError.malformedResponse }
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HTTPTransport.hasValidHeaderToken(token) else { throw CloudError.malformedResponse }
        if currentToken != token {
            account = nil
        }
        setStoredToken(token)
    }

    // MARK: - Account and credentials

    @discardableResult
    public func refreshAccount() async throws -> Account {
        guard let requestToken = currentToken else { throw CloudError.notSignedIn }
        let json: [String: Any]
        do {
            json = try await get("/v1/me")
        } catch CloudError.noSubscription(let status) {
            // Do not leave a previously active account cached once the server
            // reports that the subscription is no longer active — unless the
            // session changed while this request was in flight.
            if currentToken == requestToken {
                self.account = Account(
                    email: self.account?.email,
                    status: status,
                    usedSeconds: 0,
                    limitSeconds: 0
                )
            }
            throw CloudError.noSubscription(status: status)
        }
        let usage = json["usage"] as? [String: Any]
        let account = Account(
            email: json["email"] as? String,
            status: json["status"] as? String ?? "none",
            usedSeconds: max(0, usage?["usedSeconds"] as? Int ?? 0),
            limitSeconds: max(0, usage?["limitSeconds"] as? Int ?? 0)
        )
        if currentToken == requestToken {
            self.account = account
        }
        return account
    }

    public func checkoutURL(annual: Bool) async throws -> URL {
        let json = try await post("/v1/billing/checkout", body: ["interval": annual ? "annual" : "monthly"], authorized: true)
        guard let string = json["url"] as? String,
              let url = HTTPTransport.validatedURL(string, security: .httpsOnly)
        else {
            throw CloudError.malformedResponse
        }
        return url
    }

    public func portalURL() async throws -> URL {
        let json = try await post("/v1/billing/portal", body: [:], authorized: true)
        guard let string = json["url"] as? String,
              let url = HTTPTransport.validatedURL(string, security: .httpsOnly)
        else {
            throw CloudError.malformedResponse
        }
        return url
    }

    // MARK: - Transport

    private func get(_ path: String) async throws -> [String: Any] {
        guard let token = currentToken else { throw CloudError.notSignedIn }
        guard let url = HTTPTransport.validatedBaseURL(baseURL, appending: path, security: .httpsOrLoopback) else {
            throw CloudError.malformedResponse
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20
        return try await send(request, sentToken: token)
    }

    private func post(_ path: String, body: [String: Any], authorized: Bool) async throws -> [String: Any] {
        guard let url = HTTPTransport.validatedBaseURL(baseURL, appending: path, security: .httpsOrLoopback) else {
            throw CloudError.malformedResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        var sentToken: String?
        if authorized {
            guard let token = currentToken else { throw CloudError.notSignedIn }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            sentToken = token
        }
        return try await send(request, sentToken: sentToken)
    }

    private func send(_ request: URLRequest, sentToken: String?) async throws -> [String: Any] {
        let statusCode: Int
        let data: Data
        do {
            (statusCode, data) = try await HTTPTransport.send(request, via: session)
        } catch HTTPTransport.TransportError.cancelled {
            throw CancellationError()
        } catch HTTPTransport.TransportError.nonHTTPResponse, HTTPTransport.TransportError.responseTooLarge {
            throw CloudError.malformedResponse
        } catch HTTPTransport.TransportError.timedOut {
            throw CloudError.network(URLError(.timedOut).localizedDescription)
        } catch HTTPTransport.TransportError.network(let error) {
            throw CloudError.network(error.localizedDescription)
        }

        let parsedJSON = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        guard (200..<300).contains(statusCode) else {
            let json = parsedJSON ?? [:]
            // An authorized 401 means the server rejected our bearer token
            // (revoked or expired). Drop the dead local credential and stale
            // account — only if the stored token is still the one rejected, so
            // an in-flight 401 from an old session cannot wipe a newer sign-in.
            if let sentToken, statusCode == 401, currentToken == sentToken {
                setStoredToken(nil)
                account = nil
            }
            // 402 is the one the UI acts on: it means "signed in, not paying".
            if statusCode == 402 {
                throw CloudError.noSubscription(status: json["status"] as? String ?? "none")
            }
            throw CloudError.http(status: statusCode, message: json["error"] as? String ?? "")
        }
        if data.isEmpty { return [:] }
        guard let json = parsedJSON else { throw CloudError.malformedResponse }
        return json
    }
}

// MARK: - Token storage

public protocol CloudTokenStoring: Sendable {
    var token: String? { get nonmutating set }
}

/// The session token lives in the Keychain; the provider keys never do.
///
/// The distinction is deliberate. This token only identifies the account and
/// can be revoked server-side, so persisting it is what stops the app asking
/// you to sign in every launch. The provider keys can spend money, so they get
/// no such convenience.
public struct KeychainCloudTokenStore: CloudTokenStoring {
    private static let account = "cloud-session-token"

    public init() {}

    public var token: String? {
        get { Keychain.get(account: Self.account) }
        nonmutating set { Keychain.set(newValue ?? "", account: Self.account) }
    }
}
