import Foundation
import CryptoKit
import AppKit

/// Token response from `POST https://api.x.com/2/oauth2/token`. X rotates the
/// refresh token on every refresh, so access + refresh must be persisted
/// together (see `XConnectionManager.persist`).
struct XOAuthToken: Decodable, Sendable, Equatable {
    let accessToken: String
    let expiresIn: Int
    let refreshToken: String?
    let scope: String?
    let tokenType: String

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case scope
        case tokenType = "token_type"
    }
}

private struct XOAuthErrorResponse: Decodable {
    let error: String
    let errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case error
        case errorDescription = "error_description"
    }
}

/// OAuth 2.0 Authorization Code + PKCE (S256) for X, as a public client with
/// a fixed loopback redirect (X requires exact registered callback URLs).
enum XOAuth {
    static let callbackPort: UInt16 = 53683
    static let redirectURI = "http://127.0.0.1:53683/x/callback"
    static let authorizeURL = "https://x.com/i/oauth2/authorize"
    static let tokenURL = "https://api.x.com/2/oauth2/token"
    static let scopes = ["dm.read", "tweet.read", "users.read", "offline.access"]

    enum OAuthError: LocalizedError, Equatable {
        case invalidAuthorizationURL
        case stateMismatch
        case denied(String)
        case noCode
        case tokenRequestFailed(String)
        case invalidTokenResponse

        var errorDescription: String? {
            switch self {
            case .invalidAuthorizationURL: return "Couldn't build the X authorization URL."
            case .stateMismatch: return "X sign-in failed a security check."
            case .denied(let reason): return "X sign-in was cancelled or denied (\(reason))."
            case .noCode: return "X didn't return an authorization code."
            case .tokenRequestFailed(let reason): return "X couldn't complete sign-in: \(reason)"
            case .invalidTokenResponse: return "X returned a token response Pidgy couldn't read."
            }
        }
    }

    // MARK: - Interactive connect

    @MainActor
    static func connect(clientId: String, session: URLSession = .shared) async throws -> XOAuthToken {
        let verifier = randomURLSafeString(byteCount: 32)
        let state = randomURLSafeString(byteCount: 16)
        guard let url = authorizationURL(
            clientId: clientId,
            state: state,
            codeChallenge: codeChallenge(for: verifier)
        ) else { throw OAuthError.invalidAuthorizationURL }

        let server = LocalCallbackServer(port: callbackPort, serviceName: "X")
        async let callback = server.waitForCallback(timeout: 300)
        NSWorkspace.shared.open(url)
        let params = try await callback
        if let error = params["error"] { throw OAuthError.denied(error) }
        guard params["state"] == state else { throw OAuthError.stateMismatch }
        guard let code = params["code"] else { throw OAuthError.noCode }
        return try await tokenRequest(
            exchangeFields(clientId: clientId, code: code, verifier: verifier),
            session: session
        )
    }

    static func refresh(
        clientId: String,
        refreshToken: String,
        session: URLSession = .shared
    ) async throws -> XOAuthToken {
        try await tokenRequest(refreshFields(clientId: clientId, refreshToken: refreshToken), session: session)
    }

    // MARK: - Pure builders (unit-tested)

    static func authorizationURL(clientId: String, state: String, codeChallenge: String) -> URL? {
        var components = URLComponents(string: authorizeURL)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        return components.url
    }

    static func exchangeFields(clientId: String, code: String, verifier: String) -> [String: String] {
        [
            "grant_type": "authorization_code",
            "client_id": clientId,
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": redirectURI
        ]
    }

    static func refreshFields(clientId: String, refreshToken: String) -> [String: String] {
        [
            "grant_type": "refresh_token",
            "client_id": clientId,
            "refresh_token": refreshToken
        ]
    }

    static func formBody(_ fields: [String: String]) -> Data? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return fields
            .map { key, value in
                "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
            }
            .sorted()
            .joined(separator: "&")
            .data(using: .utf8)
    }

    static func tokenResponse(from data: Data, statusCode: Int) throws -> XOAuthToken {
        guard (200..<300).contains(statusCode) else {
            if let response = try? JSONDecoder().decode(XOAuthErrorResponse.self, from: data) {
                throw OAuthError.tokenRequestFailed(response.errorDescription ?? response.error)
            }
            throw OAuthError.invalidTokenResponse
        }
        guard let token = try? JSONDecoder().decode(XOAuthToken.self, from: data) else {
            throw OAuthError.invalidTokenResponse
        }
        return token
    }

    static func randomURLSafeString(byteCount: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        let data = Data((0..<byteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        return base64URL(data)
    }

    static func codeChallenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Network

    private static func tokenRequest(_ fields: [String: String], session: URLSession) async throws -> XOAuthToken {
        var request = URLRequest(url: URL(string: tokenURL)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formBody(fields)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw OAuthError.invalidTokenResponse }
        return try tokenResponse(from: data, statusCode: http.statusCode)
    }
}
