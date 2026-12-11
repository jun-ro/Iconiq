import CoreGraphics
import CryptoKit
import Foundation
import UIKit
import WebKit

public enum EquationRendererError: Error, Equatable, Sendable {
    case bundleMissing
    case timedOut
    case kaTeX(String)
    case snapshotFailed(String)
    case loadFailed(String)
}

/// Renders one LaTeX string to a transparent `CGImage` tile, cached on disk by content hash.
public protocol EquationRendering: Sendable {
    func render(latex: String) async throws -> CGImage
}

/// KaTeX in a fixed, offline `WKWebView`: non-persistent store, bundled files only, all other
/// navigation cancelled, `trust` off, `throwOnError` on, and a hard deadline on every stage
/// (a hung web process abandons the stage instead of hanging the caller). The LaTeX reaches
/// JavaScript as a JSON string value, never by interpolation into HTML or script source.
public final class KaTeXEquationRenderer: EquationRendering, @unchecked Sendable {
    private let cacheDirectory: URL?
    private let timeout: TimeInterval

    public init(cacheDirectory: URL? = nil, timeout: TimeInterval = 10) {
        self.cacheDirectory = cacheDirectory
        self.timeout = timeout
    }

    static func bundleDirectory() -> URL? {
        Bundle.module.url(forResource: "KaTeX", withExtension: nil)
    }

    static func cacheKey(for latex: String) -> String {
        SHA256.hash(data: Data(latex.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func render(latex: String) async throws -> CGImage {
        if let cacheDirectory {
            let file = cacheDirectory.appendingPathComponent(Self.cacheKey(for: latex) + ".png")
            if let data = try? Data(contentsOf: file), let image = UIImage(data: data), let cg = image.cgImage {
                return cg
            }
        }
        guard let bundle = Self.bundleDirectory(),
              FileManager.default.fileExists(atPath: bundle.appendingPathComponent("katex.min.js").path) else {
            throw EquationRendererError.bundleMissing
        }
        let host = await MainActor.run { EquationWebViewHost(bundleDirectory: bundle, timeout: timeout) }
        let image = try await host.render(latex: latex)
        if let cacheDirectory {
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let file = cacheDirectory.appendingPathComponent(Self.cacheKey(for: latex) + ".png")
            if let data = UIImage(cgImage: image).pngData() {
                try? data.write(to: file, options: .atomic)
            }
        }
        return image
    }
}

/// One-shot resume box: the first caller to claim it wins, later resumes are dropped.
private final class StageBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var claimed = false

    func set(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock(); defer { lock.unlock() }
        self.continuation = continuation
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        if claimed {
            lock.unlock()
            return
        }
        claimed = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

@MainActor
private final class EquationWebViewHost: NSObject, WKNavigationDelegate {
    private let bundleDirectory: URL
    private let timeout: TimeInterval
    private var loadCompletion: (@Sendable (Result<Void, Error>) -> Void)?

    init(bundleDirectory: URL, timeout: TimeInterval) {
        self.bundleDirectory = bundleDirectory
        self.timeout = timeout
    }

    private static let template = """
    <!doctype html><html><head><meta charset="utf-8">
    <link rel="stylesheet" href="katex.min.css">
    <style>
      html,body{margin:0;padding:0;background:transparent;}
      body{font-size:46px;color:#FFF3E0;text-align:center;padding:18px 24px;}
      #m{display:inline-block;}
      .katex{color:#FFF3E0;}
    </style>
    <script src="katex.min.js"></script>
    </head><body><span id="m"></span></body></html>
    """

    /// Runs one WebKit stage with a deadline. If the stage never calls back (hung web process,
    /// no window server in a logic-test host), the deadline resumes the stage as timed out and
    /// the caller moves on; late callbacks are dropped by the box.
    private func stage<T>(_ start: @escaping @Sendable (@escaping @Sendable (Result<T, Error>) -> Void) -> Void) async throws -> T {
        let box = StageBox<T>()
        let limit = timeout
        let deadline = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, limit) * 1_000_000_000))
            box.resume(with: .failure(EquationRendererError.timedOut))
        }
        defer { deadline.cancel() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            box.set(continuation)
            start { result in
                box.resume(with: result)
            }
        }
    }

    private func evaluate(_ view: WKWebView, script: String) async throws -> Any? {
        try await stage { resume in
            view.evaluateJavaScript(script) { value, error in
                if let error {
                    resume(.failure(error))
                } else {
                    resume(.success(value))
                }
            }
        }
    }

    func render(latex: String) async throws -> CGImage {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1400, height: 520), configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.navigationDelegate = self

        try await load(into: view)

        let json = (try? JSONSerialization.data(withJSONObject: [latex])) ?? Data("[]".utf8)
        let texJSON = String(data: json, encoding: .utf8) ?? "\"\""
        // texJSON is `["..."]`; the script needs just the quoted string as a JS value.
        let texLiteral = String(texJSON.dropFirst().dropLast())
        let script = """
        window.__error = null;
        try {
          katex.render(\(texLiteral), document.getElementById('m'),
            {throwOnError: true, trust: false, strict: 'error'});
        } catch (e) { window.__error = String((e && e.message) || e); }
        'rendered';
        """
        _ = try await evaluate(view, script: script)
        let errorValue = try await evaluate(view, script: "window.__error")
        if let message = errorValue as? String, !message.isEmpty {
            throw EquationRendererError.kaTeX(message)
        }

        // Measure the typeset result, then snapshot only that box.
        let rectValue = try await evaluate(view, script:
            "JSON.stringify((function(){var r=document.getElementById('m').getBoundingClientRect();" +
            "return {x:r.x,y:r.y,width:r.width,height:r.height};})())")
        var crop = CGRect(x: 0, y: 0, width: 1400, height: 520)
        if let string = rectValue as? String, let data = string.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let w = obj["width"] as? NSNumber, let h = obj["height"] as? NSNumber,
           let x = obj["x"] as? NSNumber, let y = obj["y"] as? NSNumber, w.doubleValue > 4, h.doubleValue > 4 {
            crop = CGRect(x: CGFloat(x.doubleValue), y: CGFloat(y.doubleValue),
                          width: min(1400, CGFloat(w.doubleValue) + 8), height: min(520, CGFloat(h.doubleValue) + 8))
        }

        let uiImage: UIImage = try await stage { resume in
            view.takeSnapshot(with: nil) { image, error in
                if let error {
                    resume(.failure(EquationRendererError.snapshotFailed(error.localizedDescription)))
                } else if let image {
                    resume(.success(image))
                } else {
                    resume(.failure(EquationRendererError.snapshotFailed("no image")))
                }
            }
        }

        let trimmedFormat = UIGraphicsImageRendererFormat()
        trimmedFormat.scale = 1
        trimmedFormat.opaque = false
        let renderer = UIGraphicsImageRenderer(size: crop.size, format: trimmedFormat)
        let trimmed = renderer.image { _ in
            uiImage.draw(at: CGPoint(x: -crop.minX, y: -crop.minY))
        }
        guard let cg = trimmed.cgImage else {
            throw EquationRendererError.snapshotFailed("trimmed image has no CGImage")
        }
        return cg
    }

    private func load(into view: WKWebView) async throws {
        // Like `stage`, but the delegate callback lives on the main actor, so the completion
        // is installed here rather than inside the sendable start closure.
        let box = StageBox<Void>()
        let limit = timeout
        let deadline = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, limit) * 1_000_000_000))
            box.resume(with: .failure(EquationRendererError.timedOut))
        }
        defer { deadline.cancel() }
        loadCompletion = { result in box.resume(with: result) }
        defer { loadCompletion = nil }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            box.set(continuation)
            view.loadHTMLString(Self.template, baseURL: bundleDirectory)
        }
    }

    // MARK: WKNavigationDelegate — only the bundled KaTeX files may load; everything else is denied.

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadCompletion?(.success(()))
        loadCompletion = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadCompletion?(.failure(EquationRendererError.loadFailed(error.localizedDescription)))
        loadCompletion = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadCompletion?(.failure(EquationRendererError.loadFailed(error.localizedDescription)))
        loadCompletion = nil
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        if url.absoluteString.hasPrefix("about:") {
            decisionHandler(.allow)
            return
        }
        let bundlePath = bundleDirectory.standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        if url.isFileURL && (targetPath == bundlePath || targetPath.hasPrefix(bundlePath + "/")) {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }
}
