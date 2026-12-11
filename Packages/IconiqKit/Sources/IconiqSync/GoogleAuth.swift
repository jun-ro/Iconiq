import AuthenticationServices
import CryptoKit
import Foundation
import IconiqCore
#if canImport(UIKit)
import UIKit
#endif

/// Google OAuth with PKCE in `ASWebAuthenticationSession`, `drive.file` scope only.
///
/// The user supplies their own iOS OAuth client ID (a public client; PKCE replaces the secret).
/// `SyncSettings` has no field for it, so it is set through `SyncManager.setGoogleClientID(_:)` —
/// see `GoogleAuth.setClientID(_:)`. Only the refresh token is a secret, stored via `SecretStoring`.
public final class GoogleAuth: @unchecked Sendable {
    public typealias Presenter = @Sendable (_ authorizeURL: URL, _ callbackScheme: String) async throws -> URL

    public static let scope = "https://www.googleapis.com/auth/drive.file"
    public static let refreshTokenKey = SyncSupport.googleRefreshTokenKey

    private let secrets: any SecretStoring
    private let session: URLSession
    private let now: @Sendable () -> Date
    private let presenter: Presenter
    private let lock = NSLock()
    private var clientIDStorage: String
    private var cachedAccessToken: String?
    private var cachedExpiry: Date?

    public init(clientID: String = "", secrets: any SecretStoring,
                session: URLSession = .shared,
                now: @escaping @Sendable () -> Date = { Date.now },
                presenter: Presenter? = nil) {
        self.clientIDStorage = clientID
        self.secrets = secrets
        self.session = session
        self.now = now
        self.presenter = presenter ?? GoogleAuth.systemPresenter
    }

    public var clientID: String { lock.withLock { clientIDStorage } }
    public func setClientID(_ value: String) {
        lock.withLock { clientIDStorage = value.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    // MARK: - PKCE helpers (pure, testable)

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func pkceChallenge(for verifier: String) -> String {
        base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let result = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        precondition(result == errSecSuccess, "SecRandomCopyBytes failed")
        return base64URLEncode(Data(bytes))
    }

    /// Reversed-client-ID redirect: `com.googleusercontent.apps.<id-part>:/oauth2redirect`.
    public static func redirectURI(forClientID clientID: String) -> String {
        let suffix = ".apps.googleusercontent.com"
        let head = clientID.hasSuffix(suffix) ? String(clientID.dropLast(suffix.count)) : clientID
        return "com.googleusercontent.apps.\(head):/oauth2redirect"
    }

    public static func callbackScheme(forClientID clientID: String) -> String {
        let uri = redirectURI(forClientID: clientID)
        return uri.split(separator: ":").first.map(String.init) ?? uri
    }

    public static func authorizationURL(clientID: String, state: String, codeChallenge: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "accounts.google.com"
        components.path = "/o/oauth2/v2/auth"
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI(forClientID: clientID)),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        return components.url
    }

    /// Extracts the authorization code, verifying `state` and surfacing provider errors.
    public static func code(fromCallback url: URL, expectedState: String) throws -> String {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") {
            throw SyncError.signInFailed(error)
        }
        guard let state = value("state"), state == expectedState else {
            throw SyncError.signInFailed("State mismatch")
        }
        guard let code = value("code"), !code.isEmpty else {
            throw SyncError.signInFailed("Missing authorization code")
        }
        return code
    }

    // MARK: - Flow

    /// Signs in. Throws `SyncError.signInFailed` when no client ID is configured or consent fails.
    public func signIn() async throws {
        let id = clientID
        guard !id.isEmpty else {
            throw SyncError.signInFailed("No Google client ID. Set your own with SyncManager.setGoogleClientID first.")
        }
        let verifier = Self.randomBase64URL(byteCount: 32)
        let challenge = Self.pkceChallenge(for: verifier)
        let state = Self.randomBase64URL(byteCount: 18)
        guard let authURL = Self.authorizationURL(clientID: id, state: state, codeChallenge: challenge) else {
            throw SyncError.signInFailed("Could not build Google sign-in URL")
        }
        let callback = try await presenter(authURL, Self.callbackScheme(forClientID: id))
        let code = try Self.code(fromCallback: callback, expectedState: state)
        let tokens = try await tokenRequest(form: [
            "grant_type": "authorization_code",
            "code": code,
            "code_verifier": verifier,
            "client_id": id,
            "redirect_uri": Self.redirectURI(forClientID: id),
        ])
        try store(tokens)
    }

    /// A valid access token, refreshing when expired (or when `forceRefresh` follows a 401).
    public func accessToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh {
            let cached = lock.withLock { () -> (String, Date?)? in
                guard let token = cachedAccessToken else { return nil }
                return (token, cachedExpiry)
            }
            if let (token, expiryOptional) = cached, let expiry = expiryOptional, expiry > now() {
                return token
            }
        }
        let id = clientID
        guard !id.isEmpty else {
            throw SyncError.signInFailed("No Google client ID. Set your own with SyncManager.setGoogleClientID first.")
        }
        guard let refresh = try secrets.read(Self.refreshTokenKey), !refresh.isEmpty else {
            throw SyncError.unauthorized
        }
        let tokens: GoogleTokens
        do {
            tokens = try await tokenRequest(form: [
                "grant_type": "refresh_token",
                "refresh_token": refresh,
                "client_id": id,
            ])
        } catch SyncError.unauthorized {
            try? secrets.write(nil, for: Self.refreshTokenKey)
            lock.withLock { cachedAccessToken = nil; cachedExpiry = nil }
            throw SyncError.unauthorized
        }
        try store(tokens, keepRefreshIfAbsent: refresh)
        return tokens.accessToken
    }

    public func signOut() throws {
        try secrets.write(nil, for: Self.refreshTokenKey)
        lock.withLock { cachedAccessToken = nil; cachedExpiry = nil }
    }

    private func store(_ tokens: GoogleTokens, keepRefreshIfAbsent: String? = nil) throws {
        if let refresh = tokens.refreshToken, !refresh.isEmpty {
            try secrets.write(refresh, for: Self.refreshTokenKey)
        } else if let keepRefreshIfAbsent {
            try secrets.write(keepRefreshIfAbsent, for: Self.refreshTokenKey)
        }
        let expiry = now().addingTimeInterval(TimeInterval(tokens.expiresIn) - 60)
        lock.withLock {
            cachedAccessToken = tokens.accessToken
            cachedExpiry = expiry
        }
    }

    private func tokenRequest(form: [String: String]) async throws -> GoogleTokens {
        guard let url = URL(string: "https://oauth2.googleapis.com/token") else {
            throw SyncError.signInFailed("Bad token URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = form
            .sorted { $0.key < $1.key }
            .map { "\(Self.formEncode($0.key))=\(Self.formEncode($0.value))" }
            .joined(separator: "&")
        request.httpBody = Data(body.utf8)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw SyncError.signInFailed("Token request failed: \(SyncSupport.mapError(error))")
        }
        guard let http = response as? HTTPURLResponse else { throw SyncError.signInFailed("Bad token response") }
        let decoded = try? JSONDecoder().decode(GoogleTokens.self, from: data)
        if http.statusCode == 400 || http.statusCode == 401 {
            // invalid_grant (expired/revoked refresh token, Testing-mode 7-day expiry) lands here.
            throw SyncError.unauthorized
        }
        guard (200...299).contains(http.statusCode), let decoded, !decoded.accessToken.isEmpty else {
            throw SyncError.signInFailed("Token request failed (\(http.statusCode))")
        }
        if let granted = decoded.scope, !granted.isEmpty, !granted.contains(Self.scope) {
            throw SyncError.signInFailed("Google did not grant the drive.file scope")
        }
        return decoded
    }

    static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Default presenter: a real `ASWebAuthenticationSession`.
    static let systemPresenter: Presenter = { authorizeURL, scheme in
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            Task { @MainActor in
                let session = ASWebAuthenticationSession(url: authorizeURL, callbackURLScheme: scheme) { callbackURL, error in
                    if let callbackURL {
                        continuation.resume(returning: callbackURL)
                    } else if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(throwing: SyncError.signInFailed("Sign-in cancelled"))
                    }
                }
                session.presentationContextProvider = GoogleAuthPresentationProvider.shared
                session.prefersEphemeralWebBrowserSession = false
                if !session.start() {
                    continuation.resume(throwing: SyncError.signInFailed("Could not start sign-in"))
                }
            }
        }
    }
}

struct GoogleTokens: Decodable {
    var accessToken: String
    var refreshToken: String?
    var expiresIn: Int
    var scope: String?
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case scope
    }
}

#if canImport(UIKit)
final class GoogleAuthPresentationProvider: NSObject, ASWebAuthenticationPresentationContextProviding, @unchecked Sendable {
    static let shared = GoogleAuthPresentationProvider()
    @MainActor func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.windows.first { $0.isKeyWindow } ?? ASPresentationAnchor()
    }
}
#endif
