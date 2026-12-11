import SwiftUI
import IconiqCore
import IconiqUI

/// Launch arguments the app understands. `--demo <name>` picks a demo screen for screenshots.
struct LaunchOptions: Sendable {
    var demo: DemoScreen?

    static func parse(arguments: [String]) -> LaunchOptions {
        var options = LaunchOptions()
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            if argument == "--demo", let name = iterator.next() {
                options.demo = DemoScreen(rawValue: name)
            }
        }
        return options
    }
}

@main
struct IconiqApp: App {
    @State private var launchOptions = LaunchOptions.parse(arguments: ProcessInfo.processInfo.arguments)

    var body: some Scene {
        WindowGroup {
            if let demo = launchOptions.demo {
                // Demo wiring only: in-memory content for screenshots/previews. The real
                // composition root replaces this when the app modules are connected.
                IconiqRootView(app: DemoApp(screen: demo))
            } else {
                NotConnectedView()
            }
        }
    }
}

/// Shown until the composition task connects the real modules.
private struct NotConnectedView: View {
    var body: some View {
        ZStack {
            Color(red: 0.024, green: 0.024, blue: 0.027).ignoresSafeArea()
            VStack(spacing: 10) {
                Text("Iconiq")
                    .font(.system(size: 34, weight: .heavy, design: .rounded))
                    .foregroundStyle(Color(red: 1.0, green: 0.965, blue: 0.918))
                Text("Not connected yet.")
                    .font(.system(.body, design: .rounded, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .preferredColorScheme(.dark)
    }
}
