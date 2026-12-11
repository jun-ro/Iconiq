import Foundation
import XCTest
@testable import IconiqSync
import IconiqCore

final class WebDAVDestinationTests: XCTestCase {
    private func destination(statusForPut: Int = 201, putError: Error? = nil,
                             base: String = "https://pc.tailnet.ts.net") -> WebDAVDestination {
        StubURLProtocol.reset { request in
            switch request.method {
            case "PROPFIND": return StubResponse(status: 207, body: Data())
            case "MKCOL": return StubResponse(status: 201, body: Data())
            case "PUT":
                if let putError { return StubResponse(status: 500, error: putError) }
                return StubResponse(status: statusForPut, body: Data())
            case "MOVE": return StubResponse(status: 201, body: Data())
            default: return StubResponse(status: 405, body: Data())
            }
        }
        let session = stubSession(delegate: WebDAVRedirectDelegate())
        guard let url = URL(string: base) else { fatalError("bad url") }
        return WebDAVDestination(baseURL: url, username: "iconiq", password: "secret", session: session)
    }

    func testCheckSucceedsWithBasicAuth() async throws {
        let dest = destination()
        try await dest.check()
        let requests = StubURLProtocol.requests()
        XCTAssertEqual(requests.map(\.method), ["PROPFIND"])
        let expected = "Basic " + Data("iconiq:secret".utf8).base64EncodedString()
        XCTAssertEqual(requests.first?.header("Authorization"), expected)
    }

    func testCheck401IsUnauthorized() async {
        StubURLProtocol.reset { _ in StubResponse(status: 401, body: Data()) }
        let session = stubSession(delegate: WebDAVRedirectDelegate())
        let dest = WebDAVDestination(baseURL: URL(string: "https://pc.tailnet.ts.net")!, username: "u", password: "bad", session: session)
        do { try await dest.check(); XCTFail("expected throw") }
        catch let error as SyncError { XCTAssertEqual(error, .unauthorized) }
        catch { XCTFail("wrong error \(error)") }
    }

    func testCheck507IsStorageFull() async {
        StubURLProtocol.reset { _ in StubResponse(status: 507, body: Data()) }
        let session = stubSession(delegate: WebDAVRedirectDelegate())
        let dest = WebDAVDestination(baseURL: URL(string: "https://pc.tailnet.ts.net")!, username: "u", password: "p", session: session)
        do { try await dest.check(); XCTFail("expected throw") }
        catch let error as SyncError { XCTAssertEqual(error, .storageFull) }
        catch { XCTFail("wrong error \(error)") }
    }

    func testHTTPBaseIsRefusedWithoutAnyRequest() async {
        let dest = destination(base: "http://pc.tailnet.ts.net")
        StubURLProtocol.reset { _ in StubResponse(status: 207) }
        do { try await dest.check(); XCTFail("expected throw") }
        catch let error as SyncError { XCTAssertEqual(error, .insecureAddress) }
        catch { XCTFail("wrong error \(error)") }
        XCTAssertTrue(StubURLProtocol.requests().isEmpty)
    }

    func testOfflineIsUnreachable() async throws {
        let dest = destination(putError: URLError(.notConnectedToInternet))
        let file = try tempFile(contents: "hello")
        do { try await dest.upload(file, to: "Iconiq/session/transcript.txt"); XCTFail("expected throw") }
        catch let error as SyncError { XCTAssertEqual(error, .unreachable) }
        catch { XCTFail("wrong error \(error)") }
        XCTAssertFalse(StubURLProtocol.methods().contains("MOVE"))
    }

    func testUploadCreatesCollectionsStreamsToTempThenMoves() async throws {
        let dest = destination()
        let file = try tempFile(contents: "lecture words")
        try await dest.upload(file, to: "Iconiq/2026-01-01-cells-abcd1234/transcript.txt")
        let requests = StubURLProtocol.requests()
        XCTAssertEqual(requests.map(\.method), ["MKCOL", "MKCOL", "PUT", "MOVE"])
        XCTAssertEqual(requests[0].url.path, "/Iconiq")
        XCTAssertEqual(requests[1].url.path, "/Iconiq/2026-01-01-cells-abcd1234")
        let putURL = requests[2].url.absoluteString
        XCTAssertTrue(putURL.contains(".part-"), putURL)
        XCTAssertEqual(String(data: requests[2].body, encoding: .utf8), "lecture words")
        let move = requests[3]
        XCTAssertEqual(move.url.absoluteString, putURL)
        XCTAssertEqual(move.header("Destination"), "https://pc.tailnet.ts.net/Iconiq/2026-01-01-cells-abcd1234/transcript.txt")
        XCTAssertEqual(move.header("Overwrite"), "T")
        XCTAssertFalse(requests.map(\.method).contains("DELETE"))
    }

    func testInterruptedPutNeverMovesOverOldCopy() async throws {
        let dest = destination(statusForPut: 500)
        do {
            let file = try tempFile(contents: "partial")
            try await dest.upload(file, to: "Iconiq/s/notes.md")
            XCTFail("expected throw")
        } catch let error as SyncError { XCTAssertEqual(error, .server(status: 500)) }
        catch { XCTFail("wrong error \(error)") }
        XCTAssertFalse(StubURLProtocol.methods().contains("MOVE"))
        XCTAssertFalse(StubURLProtocol.methods().contains("DELETE"))
    }

    func testPut401DoesNotMoveAndIsUnauthorized() async throws {
        let dest = destination(statusForPut: 401)
        do {
            let file = try tempFile(contents: "x")
            try await dest.upload(file, to: "notes.md")
            XCTFail("expected throw")
        } catch let error as SyncError { XCTAssertEqual(error, .unauthorized) }
        catch { XCTFail("wrong error \(error)") }
        XCTAssertFalse(StubURLProtocol.methods().contains("MOVE"))
    }

    func testPut507IsStorageFull() async throws {
        let dest = destination(statusForPut: 507)
        do {
            let file = try tempFile(contents: "x")
            try await dest.upload(file, to: "notes.md")
            XCTFail("expected throw")
        } catch let error as SyncError { XCTAssertEqual(error, .storageFull) }
        catch { XCTFail("wrong error \(error)") }
    }

    func testPathEncodingEscapesUnsafeCharacters() async throws {
        let dest = destination()
        let file = try tempFile(contents: "x")
        try await dest.upload(file, to: "My Folder/a #b?.txt")
        let put = StubURLProtocol.requests().first { $0.method == "PUT" }
        let urlString = put?.url.absoluteString ?? ""
        XCTAssertTrue(urlString.contains("%20script") || urlString.contains("My%20Folder"), urlString)
        XCTAssertFalse(urlString.contains(" "), urlString)
        XCTAssertFalse(urlString.contains("#b"))
        XCTAssertTrue(urlString.contains("%23"), urlString)
        XCTAssertTrue(urlString.contains("%3F"), urlString)
    }

    func testURLSessionCanCallTheRedirectGuard() {
        // The guard only runs if the session sees it as a task delegate.
        XCTAssertTrue((WebDAVRedirectDelegate() as Any) is URLSessionTaskDelegate)
    }

    func testRedirectToAnotherHostIsRefused() {
        let delegate = WebDAVRedirectDelegate()
        let session = stubSession(delegate: delegate)
        let task = session.dataTask(with: URL(string: "https://pc.tailnet.ts.net/Iconiq")!)
        let response = HTTPURLResponse(url: URL(string: "https://pc.tailnet.ts.net/Iconiq")!,
                                       statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://evil.example/steal"])!
        var followed: URLRequest??
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                            newRequest: URLRequest(url: URL(string: "https://evil.example/steal")!)) { followed = $0 }
        XCTAssertNil(followed ?? nil, "cross-host redirect must be refused (nil request)")
        task.cancel()
    }

    func testRedirectWithinSameHostIsFollowed() {
        let delegate = WebDAVRedirectDelegate()
        let session = stubSession(delegate: delegate)
        let task = session.dataTask(with: URL(string: "https://pc.tailnet.ts.net/Iconiq")!)
        let response = HTTPURLResponse(url: URL(string: "https://pc.tailnet.ts.net/Iconiq")!,
                                       statusCode: 301, httpVersion: "HTTP/1.1", headerFields: [:])!
        let newRequest = URLRequest(url: URL(string: "https://pc.tailnet.ts.net/Iconiq/")!)
        var followed: URLRequest?
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: newRequest) { followed = $0 }
        XCTAssertEqual(followed?.url?.absoluteString, "https://pc.tailnet.ts.net/Iconiq/")
        task.cancel()
    }

    func testNoDeleteIsEverSent() async throws {
        let dest = destination()
        let file = try tempFile(contents: "data")
        try await dest.upload(file, to: "Iconiq/s/video.mp4")
        try await dest.check()
        XCTAssertFalse(StubURLProtocol.methods().contains("DELETE"))
    }
}
