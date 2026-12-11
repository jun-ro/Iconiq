import SwiftUI
import IconiqCore
import IconiqUI

/// Launch arguments the app understands. `--demo <name>` picks a demo screen for screenshots.
/// `--media-check` makes a test video instead of opening the app; it works in the simulator only.
struct LaunchOptions: Sendable {
    var demo: DemoScreen?
    var mediaCheck = false

    static func parse(arguments: [String]) -> LaunchOptions {
        var options = LaunchOptions()
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            if argument == "--demo", let name = iterator.next() {
                options.demo = DemoScreen(rawValue: name)
            } else if argument == "--media-check" {
                options.mediaCheck = true
            }
        }
        return options
    }
}

@main
struct IconiqApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var demo: DemoApp?
    @State private var controller: AppController?
    private let backgroundTime = BackgroundTime()
    private let mediaCheck: Bool

    init() {
        let options = LaunchOptions.parse(arguments: ProcessInfo.processInfo.arguments)
        #if targetEnvironment(simulator)
        mediaCheck = options.mediaCheck
        #else
        mediaCheck = false
        #endif
        if mediaCheck {
            _demo = State(initialValue: nil)
            _controller = State(initialValue: nil)
        } else if let screen = options.demo {
            _demo = State(initialValue: DemoApp(screen: screen))
            _controller = State(initialValue: nil)
        } else {
            _demo = State(initialValue: nil)
            _controller = State(initialValue: AppModel.makeController())
        }
    }

    var body: some Scene {
        WindowGroup {
            if let demo {
                IconiqRootView(app: demo)
            } else if let controller {
                IconiqRootView(app: controller)
            } else {
                #if targetEnvironment(simulator)
                MediaCheckView()
                #endif
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard let controller else { return }
            switch phase {
            case .active:
                backgroundTime.end()
                // Continues sessions that still need text, notes, a video or sync.
                Task { await controller.refresh() }
            case .background:
                // A live recording keeps the app running by itself.
                if controller.live == nil || controller.live?.status == .finishing { backgroundTime.begin() }
            default:
                break
            }
        }
    }
}
