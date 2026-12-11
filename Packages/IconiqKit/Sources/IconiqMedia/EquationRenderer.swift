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

enum EquationTile {
    /// Pixels per point in a tile. Higher than the video needs, so type stays sharp.
    static let scale: CGFloat = 3
    static let fontSize: CGFloat = 46
    /// Scale that gives equations about 64-point type in the 1080p frame.
    static let displayScale: CGFloat = 64 / fontSize
}

/// KaTeX in a fixed, offline `WKWebView`. The script, styles and fonts are placed inside the page
/// itself, so the page has no reason to load anything, and every later navigation is refused.
/// The LaTeX reaches JavaScript as a function argument, never as script or HTML text. Every stage
/// has a deadline, so a hung web process cannot hang the caller.
public final class KaTeXEquationRenderer: EquationRendering, @unchecked Sendable {
    private let cacheDirectory: URL?
    private let timeout: TimeInterval

    public init(cacheDirectory: URL? = nil, timeout: TimeInterval = 15) {
        self.cacheDirectory = cacheDirectory
        self.timeout = timeout
    }

    static func cacheKey(for latex: String) -> String {
        SHA256.hash(data: Data(latex.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func render(latex: String) async throws -> CGImage {
        let cacheFile = cacheDirectory?.appendingPathComponent(Self.cacheKey(for: latex) + ".png")
        if let cacheFile, let data = try? Data(contentsOf: cacheFile), let cached = UIImage(data: data)?.cgImage {
            return cached
        }
        guard let page = Self.page else { throw EquationRendererError.bundleMissing }
        let host = await EquationWebViewHost(timeout: timeout)
        let image = try await host.render(latex: latex, page: page)
        if let cacheFile, let cacheDirectory, let data = UIImage(cgImage: image).pngData() {
            // The cache only saves time. Without it the equation is typeset again.
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try? data.write(to: cacheFile, options: .atomic)
        }
        return image
    }

    /// The whole page in one string. Built once; nil when the bundled files are missing.
    static let page: String? = {
        guard let folder = Bundle.module.url(forResource: "KaTeX", withExtension: nil),
              let script = try? String(contentsOf: folder.appendingPathComponent("katex.min.js"), encoding: .utf8),
              let rawStyles = try? String(contentsOf: folder.appendingPathComponent("katex.min.css"), encoding: .utf8),
              let fonts = try? FileManager.default.contentsOfDirectory(
                  at: folder.appendingPathComponent("fonts"), includingPropertiesForKeys: nil) else { return nil }
        var styles = rawStyles
        for font in fonts where font.pathExtension == "woff2" {
            guard let data = try? Data(contentsOf: font) else { return nil }
            styles = styles.replacingOccurrences(
                of: "url(fonts/\(font.lastPathComponent))",
                with: "url(data:font/woff2;base64,\(data.base64EncodedString()))")
        }
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; font-src data:">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>\(styles)</style>
        <style>
          html,body{margin:0;padding:0;background:transparent;}
          body{font-size:\(Int(EquationTile.fontSize))px;color:#FFF3E0;padding:24px;white-space:nowrap;}
          #m{display:inline-block;padding:6px 8px;}
          .katex{font-size:1em;color:#FFF3E0;}
        </style>
        <script>\(script)</script>
        </head><body><span id="m"></span></body></html>
        """
    }()
}

/// One-shot resume box: the first result wins, later ones are dropped.
private final class StageBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<T, Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<T, Error>? in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
    }
}

/// Values handed back from WebKit callbacks, which all arrive on the main thread.
private struct Handoff<Value>: @unchecked Sendable {
    let value: Value
}

@MainActor
private final class EquationWebViewHost: NSObject, WKNavigationDelegate {
    private static let canvas = CGSize(width: 2600, height: 700)
    private let timeout: TimeInterval
    private var loadBox: StageBox<Void>?
    private var didLoad = false

    init(timeout: TimeInterval) {
        self.timeout = timeout
    }

    /// Runs one WebKit stage with a deadline.
    private func stage<T>(_ start: (StageBox<T>) -> Void) async throws -> T {
        let limit = max(0.1, timeout)
        var deadline: Task<Void, Never>?
        defer { deadline?.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            let box = StageBox<T>(continuation)
            deadline = Task {
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                if !Task.isCancelled { box.resume(with: .failure(EquationRendererError.timedOut)) }
            }
            start(box)
        }
    }

    func render(latex: String, page: String) async throws -> CGImage {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: CGRect(origin: .zero, size: Self.canvas), configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.navigationDelegate = self
        // WebKit may stop drawing a page that is in no window, so it sits behind the app's own views.
        Self.window?.insertSubview(view, at: 0)
        defer {
            view.navigationDelegate = nil
            view.removeFromSuperview()
        }

        try await stage { (box: StageBox<Void>) in
            loadBox = box
            view.loadHTMLString(page, baseURL: nil)
        }

        // Every font is built into the page. Ask for each one directly: `document.fonts.ready` waits
        // for the page to be drawn, which may never happen while it is off screen.
        let script = """
        const target = document.getElementById('m');
        try {
          katex.render(latex, target, {throwOnError: true, trust: false, strict: 'ignore', displayMode: false, maxSize: 20});
        } catch (error) { return {error: String((error && error.message) || error)}; }
        await Promise.all(Array.from(document.fonts).map(font => font.load().catch(() => null)));
        const box = target.getBoundingClientRect();
        return {x: box.x, y: box.y, width: box.width, height: box.height};
        """
        let reply: Handoff<[String: Any]> = try await stage { box in
            view.callAsyncJavaScript(script, arguments: ["latex": latex], in: nil, in: .page) { result in
                switch result {
                case .success(let value):
                    box.resume(with: .success(Handoff(value: value as? [String: Any] ?? [:])))
                case .failure(let error):
                    box.resume(with: .failure(EquationRendererError.kaTeX(error.localizedDescription)))
                }
            }
        }
        if let message = reply.value["error"] as? String { throw EquationRendererError.kaTeX(message) }
        func number(_ key: String) -> CGFloat { CGFloat((reply.value[key] as? NSNumber)?.doubleValue ?? 0) }
        let crop = CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height")).integral
        guard crop.width > 4, crop.height > 4 else { throw EquationRendererError.kaTeX("the equation is empty") }
        guard CGRect(origin: .zero, size: Self.canvas).contains(crop) else {
            throw EquationRendererError.kaTeX("the equation is too large")
        }

        let snapshot = WKSnapshotConfiguration()
        snapshot.rect = crop
        snapshot.afterScreenUpdates = true
        let picture: Handoff<UIImage> = try await stage { box in
            view.takeSnapshot(with: snapshot) { image, error in
                if let image {
                    box.resume(with: .success(Handoff(value: image)))
                } else {
                    box.resume(with: .failure(EquationRendererError.snapshotFailed(error?.localizedDescription ?? "no image")))
                }
            }
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = EquationTile.scale
        format.opaque = false
        format.preferredRange = .standard
        let tile = UIGraphicsImageRenderer(size: crop.size, format: format).image { _ in
            picture.value.draw(in: CGRect(origin: .zero, size: crop.size))
        }
        guard let image = tile.cgImage else { throw EquationRendererError.snapshotFailed("the tile has no image") }
        return image
    }

    /// `UIApplication.shared` does not exist in a test process without an app, so it is looked up safely.
    private static var window: UIWindow? {
        let selector = NSSelectorFromString("sharedApplication")
        guard UIApplication.responds(to: selector),
              let application = UIApplication.perform(selector)?.takeUnretainedValue() as? UIApplication else { return nil }
        let windows = application.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }

    // MARK: WKNavigationDelegate

    private func finishLoading(_ result: Result<Void, Error>) {
        didLoad = true
        loadBox?.resume(with: result)
        loadBox = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoading(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoading(.failure(EquationRendererError.loadFailed(error.localizedDescription)))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading(.failure(EquationRendererError.loadFailed(error.localizedDescription)))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoading(.failure(EquationRendererError.loadFailed("the web process ended")))
    }

    /// Only the first load of the built-in page is allowed.
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let isBuiltIn = navigationAction.request.url?.scheme == "about"
        decisionHandler(isBuiltIn && !didLoad ? .allow : .cancel)
    }
}
