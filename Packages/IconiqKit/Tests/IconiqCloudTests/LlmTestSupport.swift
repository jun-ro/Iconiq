import Foundation
@testable import IconiqCloud
import IconiqCore

/// URLProtocol stub: no real network in CI. The handler is set per test.
final class StubURLProtocol: URLProtocol {
    enum Mode {
        case respond(@Sendable (URLRequest) -> (status: Int, body: Data, headers: [String: String]))
        case fail(@Sendable () -> URLError)
    }

    private static let lock = NSLock()
    private static var _mode: Mode?
    private static var _requests: [URLRequest] = []

    static func install(_ mode: Mode) {
        lock.withLock {
            _mode = mode
            _requests = []
        }
    }

    static var requests: [URLRequest] {
        lock.withLock { _requests }
    }

    static var requestCount: Int { requests.count }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // URLSession hands protocols the body as a stream; read it back so
        // tests can assert on the JSON that was sent.
        var recorded = request
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count > 0 { data.append(buffer, count: count) } else { break }
            }
            if !data.isEmpty { recorded.httpBody = data }
        }
        let mode = Self.lock.withLock { () -> Mode? in
            Self._requests.append(recorded)
            return Self._mode
        }
        guard let mode else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch mode {
        case .fail(let makeError):
            client?.urlProtocol(self, didFailWithError: makeError())
        case .respond(let handler):
            let (status, body, headers) = handler(request)
            let url = request.url ?? URL(string: "https://example.invalid/") ?? URL(fileURLWithPath: "/")
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

func stubSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    configuration.httpCookieStorage = nil
    return URLSession(configuration: configuration)
}

func makeSuite() -> UserDefaults {
    let suiteName = "iconiq-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName) ?? .standard
    defaults.removePersistentDomain(forName: suiteName)
    return defaults
}

func makeProviderStore(
    suite: UserDefaults,
    settings: ProviderSettings,
    key: String = "test-key-value"
) throws -> (store: ProviderStore, secrets: MemorySecretStore) {
    let secrets = MemorySecretStore()
    let store = ProviderStore(defaults: suite, secrets: secrets)
    try store.save(settings, key: key).get()
    return (store, secrets)
}

// `save` is async; this tiny bridge is only for synchronous test setup.
extension ProviderStore {
    func save(_ settings: ProviderSettings, key: String?) -> Result<Void, Error> {
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<Void, Error>!
        Task {
            do {
                try await save(settings, key: key)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            semaphore.signal()
        }
        semaphore.wait()
        return outcome
    }
}
