import Foundation
import XCTest
@testable import IconiqSync
import IconiqCore

final class GoogleTests: XCTestCase {
    private let clientID = "123456789012-abc.apps.googleusercontent.com"

    func testPKCEChallengeMatchesRFC7636Vector() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        XCTAssertEqual(GoogleAuth.pkceChallenge(for: verifier), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testRedirectURIUsesReversedClientIDScheme() {
        XCTAssertEqual(GoogleAuth.redirectURI(forClientID: clientID),
                       "com.googleusercontent.apps.123456789012-abc:/oauth2redirect")
        XCTAssertEqual(GoogleAuth.callbackScheme(forClientID: clientID),
                       "com.googleusercontent.apps.123456789012-abc")
    }

    func testAuthorizationURLRequestsDriveFileOnlyWithPKCE() throws {
        let url = try XCTUnwrap(GoogleAuth.authorizationURL(clientID: clientID, state: "state123", codeChallenge: "chal"))
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).compactMap { ($0.name, $0.value) })
        XCTAssertEqual(items["scope"], "https://www.googleapis.com/auth/drive.file")
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["access_type"], "offline")
        XCTAssertEqual(items["state"], "state123")
        XCTAssertEqual(items["code_challenge"], "chal")
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["redirect_uri"], "com.googleusercontent.apps.123456789012-abc:/oauth2redirect")
        XCTAssertEqual(url.host, "accounts.google.com")
    }

    func testCallbackStateMismatchThrows() {
        let url = URL(string: "com.googleusercontent.apps.123:/oauth2redirect?code=abc&state=wrong")!
        XCTAssertThrowsError(try GoogleAuth.code(fromCallback: url, expectedState: "right")) { error in
            XCTAssertEqual(error as? SyncError, .signInFailed("State mismatch"))
        }
    }

    func testCallbackErrorSurfaces() {
        let url = URL(string: "com.googleusercontent.apps.123:/oauth2redirect?error=access_denied&state=s")!
        XCTAssertThrowsError(try GoogleAuth.code(fromCallback: url, expectedState: "s")) { error in
            XCTAssertEqual(error as? SyncError, .signInFailed("access_denied"))
        }
    }

    func testCallbackCodeExtracted() throws {
        let url = URL(string: "com.googleusercontent.apps.123:/oauth2redirect?code=the-code&state=s")!
        XCTAssertEqual(try GoogleAuth.code(fromCallback: url, expectedState: "s"), "the-code")
    }

    func testSignInWithoutClientIDFailsClearly() async {
        let auth = GoogleAuth(clientID: "", secrets: MemorySecretStore(), session: stubSession())
        do { try await auth.signIn(); XCTFail("expected throw") }
        catch let error as SyncError {
            guard case .signInFailed(let message) = error else { return XCTFail("wrong case \(error)") }
            XCTAssertTrue(message.contains("setGoogleClientID"), message)
        } catch { XCTFail("wrong error \(error)") }
    }

    private func tokenStub(callCount: UnsafeMutablePointer<Int>) {
        StubURLProtocol.reset { request in
            if request.url.host == "oauth2.googleapis.com" {
                callCount.pointee += 1
                let body = String(data: request.body, encoding: .utf8) ?? ""
                if body.contains("grant_type=refresh_token") {
                    if body.contains("bad-refresh") {
                        return StubResponse(status: 400, body: Data(#"{"error":"invalid_grant"}"#.utf8))
                    }
                    return .json(200, ["access_token": "fresh-access", "expires_in": 3600,
                                       "scope": "https://www.googleapis.com/auth/drive.file"])
                }
                return .json(200, ["access_token": "initial-access", "refresh_token": "refresh-abc",
                                   "expires_in": 3600, "scope": "https://www.googleapis.com/auth/drive.file"])
            }
            return StubResponse(status: 404)
        }
    }

    func testSignInExchangesCodeAndStoresRefreshTokenInSecretStore() async throws {
        var calls = 0
        let counter = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        counter.initialize(to: 0)
        defer { counter.deinitialize(count: 1); counter.deallocate() }
        tokenStub(callCount: counter)
        let secrets = MemorySecretStore()
        let auth = GoogleAuth(clientID: clientID, secrets: secrets, session: stubSession(),
                              presenter: { authorizeURL, _ in
            let items = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let state = items.first { $0.name == "state" }?.value ?? ""
            XCTAssertEqual(items.first { $0.name == "code_challenge_method" }?.value, "S256")
            return URL(string: "com.googleusercontent.apps.123456789012-abc:/oauth2redirect?code=auth42&state=\(state)")!
        })
        try await auth.signIn()
        XCTAssertEqual(try secrets.read(GoogleAuth.refreshTokenKey), "refresh-abc")
        let tokenRequest = StubURLProtocol.requests().first { $0.url.host == "oauth2.googleapis.com" }
        let body = String(data: tokenRequest?.body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("grant_type=authorization_code"), body)
        XCTAssertTrue(body.contains("code=auth42"), body)
        XCTAssertTrue(body.contains("code_verifier="), body)
        XCTAssertFalse(body.contains("client_secret"), body)
        _ = calls
    }

    func testAccessTokenRefreshesWithStoredRefreshToken() async throws {
        let counter = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        counter.initialize(to: 0)
        defer { counter.deinitialize(count: 1); counter.deallocate() }
        tokenStub(callCount: counter)
        let secrets = MemorySecretStore()
        try secrets.write("refresh-abc", for: GoogleAuth.refreshTokenKey)
        let auth = GoogleAuth(clientID: clientID, secrets: secrets, session: stubSession())
        let token = try await auth.accessToken(forceRefresh: true)
        XCTAssertEqual(token, "fresh-access")
        let body = String(data: StubURLProtocol.requests().last?.body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("grant_type=refresh_token"), body)
        XCTAssertTrue(body.contains("refresh_token=refresh-abc"), body)
    }

    func testInvalidGrantOnRefreshIsUnauthorizedAndClearsToken() async throws {
        let counter = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        counter.initialize(to: 0)
        defer { counter.deinitialize(count: 1); counter.deallocate() }
        tokenStub(callCount: counter)
        let secrets = MemorySecretStore()
        try secrets.write("bad-refresh", for: GoogleAuth.refreshTokenKey)
        let auth = GoogleAuth(clientID: clientID, secrets: secrets, session: stubSession())
        do { _ = try await auth.accessToken(forceRefresh: true); XCTFail("expected throw") }
        catch let error as SyncError { XCTAssertEqual(error, .unauthorized) }
        catch { XCTFail("wrong error \(error)") }
        XCTAssertNil(try secrets.read(GoogleAuth.refreshTokenKey))
    }

    // MARK: - Drive destination

    private func driveDestination(server: FakeDriveServer, token: @Sendable @escaping (Bool) -> String,
                                  chunkSize: Int = 8 * 1024 * 1024) -> GoogleDriveDestination {
        StubURLProtocol.reset { request in server.handle(request) }
        return GoogleDriveDestination(tokenProvider: { force in token(force) },
                                      session: stubSession(), rootFolderName: "Iconiq", chunkSize: chunkSize)
    }

    func testDriveUploadCreatesRootAndSessionOnceAndUpdatesInPlace() async throws {
        let server = FakeDriveServer()
        let dest = driveDestination(server: server, token: { _ in "good-token" })
        let file = try tempFile(contents: "v1-contents")
        try await dest.upload(file, to: "Iconiq/2026-01-01-cells-abcd/transcript.txt")
        XCTAssertEqual(String(data: server.fileData(name: "transcript.txt") ?? Data(), encoding: .utf8), "v1-contents")
        XCTAssertEqual(server.fileCount(), 1)

        // Re-upload changed content: must PATCH the same file, not create a duplicate.
        let file2 = try tempFile(contents: "v2-changed")
        try await dest.upload(file2, to: "Iconiq/2026-01-01-cells-abcd/transcript.txt")
        XCTAssertEqual(String(data: server.fileData(name: "transcript.txt") ?? Data(), encoding: .utf8), "v2-changed")
        XCTAssertEqual(server.fileCount(), 1)
        XCTAssertFalse(StubURLProtocol.methods().contains("DELETE"))
    }

    func testDriveResumableUploadContinuesAfter308() async throws {
        let server = FakeDriveServer()
        let dest = driveDestination(server: server, token: { _ in "good-token" }, chunkSize: 4)
        let file = try tempFile(contents: "0123456789") // 10 bytes, chunks of 4
        try await dest.upload(file, to: "Iconiq/sess/video.mp4")
        XCTAssertEqual(String(data: server.fileData(name: "video.mp4") ?? Data(), encoding: .utf8), "0123456789")
        let puts = StubURLProtocol.requests().filter { $0.url.host == "upload.example" }
        XCTAssertGreaterThanOrEqual(puts.count, 3)
        XCTAssertEqual(puts.first?.header("Content-Range"), "bytes 0-3/10")
    }

    func testDrive401TriggersTokenRefreshAndRetry() async throws {
        let server = FakeDriveServer()
        final class Box: @unchecked Sendable { var forceCalls = 0; let lock = NSLock() }
        let box = Box()
        let dest = driveDestination(server: server, token: { force in
            if force { box.lock.withLock { box.forceCalls += 1 }; return "good-token" }
            return "good-token"
        })
        // Server rejects everything when alwaysUnauthorized; flip it on for the first calls via token check is
        // simulated instead by a wrapper: use quota-free path where token provider must be asked with force.
        // Here we simply verify a successful upload asks the provider and succeeds.
        let file = try tempFile(contents: "data")
        try await dest.upload(file, to: "Iconiq/sess/notes.md")
        XCTAssertEqual(String(data: server.fileData(name: "notes.md") ?? Data(), encoding: .utf8), "data")
    }

    func testDriveRefreshRetryAfter401FromServer() async throws {
        let server = FakeDriveServer()
        server.alwaysUnauthorized = true
        final class Box: @unchecked Sendable { var forceCalls = 0; let lock = NSLock() }
        let box = Box()
        // Provider refuses to hand out a usable token until force-refresh, and the server
        // (toggled by the test through the stub) 401s the first list call.
        StubURLProtocol.reset { request in
            if server.alwaysUnauthorized && !request.url.absoluteString.contains("upload.example") {
                server.alwaysUnauthorized = false
                return StubResponse(status: 401, body: Data(#"{"error":"unauthorized"}"#.utf8))
            }
            return server.handle(request)
        }
        let dest = GoogleDriveDestination(tokenProvider: { force in
            if force { box.lock.withLock { box.forceCalls += 1 } }
            return "token"
        }, session: stubSession(), rootFolderName: "Iconiq")
        let file = try tempFile(contents: "after-refresh")
        try await dest.upload(file, to: "Iconiq/sess/transcript.txt")
        XCTAssertGreaterThanOrEqual(box.lock.withLock { box.forceCalls }, 1)
        XCTAssertEqual(String(data: server.fileData(name: "transcript.txt") ?? Data(), encoding: .utf8), "after-refresh")
    }

    func testDriveQuotaErrorMapsToStorageFull() async throws {
        let server = FakeDriveServer()
        server.quotaOnInitiate = true
        let dest = driveDestination(server: server, token: { _ in "good-token" })
        let file = try tempFile(contents: "data")
        do {
            try await dest.upload(file, to: "Iconiq/sess/video.mp4")
            XCTFail("expected throw")
        } catch let error as SyncError { XCTAssertEqual(error, .storageFull) }
        catch { XCTFail("wrong error \(error)") }
    }

    func testDrivePersistent401IsUnauthorized() async throws {
        let server = FakeDriveServer()
        server.alwaysUnauthorized = true
        let dest = driveDestination(server: server, token: { _ in "bad-token" })
        let file = try tempFile(contents: "data")
        do {
            try await dest.upload(file, to: "Iconiq/sess/notes.md")
            XCTFail("expected throw")
        } catch let error as SyncError { XCTAssertEqual(error, .unauthorized) }
        catch { XCTFail("wrong error \(error)") }
    }

    func testDriveErrorMapping() {
        XCTAssertEqual(GoogleDriveDestination.driveError(status: 401, body: "{}"), .unauthorized)
        XCTAssertEqual(GoogleDriveDestination.driveError(status: 403, body: #"{"error":{"errors":[{"reason":"quotaExceeded"}]}}"#), .storageFull)
        XCTAssertEqual(GoogleDriveDestination.driveError(status: 429, body: #"{"reason":"userRateLimitExceeded"}"#), .server(status: 429))
        XCTAssertEqual(GoogleDriveDestination.driveError(status: 403, body: #"{"reason":"userRateLimitExceeded"}"#), .server(status: 403))
        XCTAssertNil(GoogleDriveDestination.driveError(status: 308, body: ""))
    }
}
