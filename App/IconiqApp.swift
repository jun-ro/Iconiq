import SwiftUI

/// Screens the app will grow into. Named by the `--demo` launch argument for screenshots.
enum DemoScreen: String, Sendable {
    case home
    case empty
    case live
    case speakers
    case notes
    case media
    case settings
}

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
            RootView(demo: launchOptions.demo)
        }
    }
}

private struct RootView: View {
    var demo: DemoScreen?

    var body: some View {
        ZStack {
            Color(red: 0.024, green: 0.024, blue: 0.027)
                .ignoresSafeArea()
            Text("Iconiq")
                .font(.system(size: 56, weight: .heavy))
                .foregroundStyle(Color(red: 1.0, green: 0.965, blue: 0.918))
        }
    }
}
