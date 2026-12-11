import Foundation

/// Reads and, for app-managed accounts only, rewrites a Codex `auth.json`.
///
/// The user's own `~/.codex/auth.json` is only ever read (`0003`). A managed account's file lives in a
/// `CODEX_HOME` only this app uses, so the app refreshes its tokens itself: nothing else would run `codex`
/// there to renew them, and no CLI shares that refresh token.
public enum CodexAuthFile {
    public static let fileName = "auth.json"

    public static func url(in codexHome: URL) -> URL {
        codexHome.appendingPathComponent(fileName)
    }

    public static func readCredentials(at url: URL) -> CodexQuotaProvider.Credentials? {
        guard let tokens = readTokens(at: url),
              let accessToken = (tokens["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !accessToken.isEmpty
        else {
            return nil
        }
        let refreshToken = (tokens["refresh_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let accountID = (tokens["account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CodexQuotaProvider.Credentials(accessToken: accessToken, refreshToken: refreshToken, accountID: accountID)
    }

    /// The signed-in email, from the `id_token` the CLI saved at login.
    public static func readEmail(at url: URL) -> String? {
        guard let idToken = readTokens(at: url)?["id_token"] as? String,
              let claims = DateParsing.jwtClaims(from: idToken)
        else {
            return nil
        }
        if let email = claims["email"] as? String, !email.isEmpty {
            return email
        }
        let profile = claims["https://api.openai.com/profile"] as? [String: Any]
        return (profile?["email"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Writes renewed tokens into the file, keeping every other field the CLI stored.
    static func writeRefreshedTokens(_ refreshed: CodexOAuthClient.RefreshedTokens, at url: URL, now: Date) throws {
        guard let data = try? Data(contentsOf: url),
              var json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw QuotaProviderError.loginRequired
        }
        var tokens = json["tokens"] as? [String: Any] ?? [:]
        tokens["access_token"] = refreshed.accessToken
        if let refreshToken = refreshed.refreshToken {
            tokens["refresh_token"] = refreshToken
        }
        if let idToken = refreshed.idToken {
            tokens["id_token"] = idToken
        }
        json["tokens"] = tokens
        json["last_refresh"] = ISO8601DateFormatter().string(from: now)

        let output = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        try output.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func readTokens(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return json["tokens"] as? [String: Any]
    }
}

/// Token refresh against OpenAI's auth server with the Codex CLI's public client ID, the same request the
/// CLI makes. Used only for app-managed Codex accounts.
public struct CodexOAuthClient: Sendable {
    public static let tokenURL = URL(string: "https://auth.openai.com/oauth/token")!
    public static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"

    public struct RefreshedTokens: Sendable, Equatable {
        public let accessToken: String
        public let refreshToken: String?
        public let idToken: String?
    }

    private let transport: HTTPTransport

    public init(transport: HTTPTransport = EphemeralHTTPTransport.shared) {
        self.transport = transport
    }

    /// Refresh tokens rotate: a used, expired, or revoked one fails for good with 400/401, which means the
    /// account must sign in again rather than retry.
    public func refresh(refreshToken: String) async throws -> RefreshedTokens {
        var request = URLRequest(url: Self.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_id": Self.clientID,
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "scope": "openid profile email",
        ])

        let response = try await transport.perform(request)
        switch response.statusCode {
        case 200:
            break
        case 400, 401:
            throw QuotaProviderError.loginRequired
        case 429:
            throw QuotaProviderError.rateLimited(retryAfter: response.retryAfterDate())
        default:
            throw QuotaProviderError.httpError(response.statusCode)
        }

        guard let json = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
              let accessToken = json["access_token"] as? String, !accessToken.isEmpty
        else {
            throw QuotaProviderError.invalidResponse(.invalidPayload(.codex))
        }
        return RefreshedTokens(
            accessToken: accessToken,
            refreshToken: (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            idToken: (json["id_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
    }
}
