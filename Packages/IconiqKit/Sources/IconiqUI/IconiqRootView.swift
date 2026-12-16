import SwiftUI
import IconiqCore

enum RootRoute: Equatable {
    case recording
    case sessions
    case settings
    case finished(UUID)
}

/// The only public entry point handed a real (or demo) `AppControlling`.
public struct IconiqRootView: View {
    public var app: any AppControlling

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lessonActivity: LessonActivity?
    @State private var route: RootRoute
    @State private var initialSheet: SheetKind = .none

    public init(app: any AppControlling) {
        self.app = app
        let screen = (app as? DemoApp)?.screen
        var initial: RootRoute = .recording
        var sheet: SheetKind = .none
        switch screen {
        case .empty: initial = .sessions
        case .settings: initial = .settings
        case .media:
            if let id = app.sessions.first(where: { $0.phase == .ready })?.id ?? app.sessions.first?.id {
                initial = .finished(id)
            }
        case .speakers: sheet = .voice
        case .notes: sheet = .notes
        default: break
        }
        _route = State(initialValue: initial)
        _initialSheet = State(initialValue: sheet)
    }

    public var body: some View {
        let stable = (app as? DemoApp) != nil
        let largeText = (app as? DemoApp)?.screen == .largetext
        ZStack {
            switch route {
            case .recording:
                RecordingView(app: app, stable: stable, initialSheet: initialSheet,
                              onOpenSessions: { route = .sessions },
                              onOpenSettings: { route = .settings },
                              onFinished: { id in route = .finished(id) })
            case .sessions:
                SessionsView(app: app, onClose: { route = .recording }, onOpen: { id in
                    route = app.live?.meta.id == id ? .recording : .finished(id)
                })
                .transition(reduceMotion ? .opacity : .move(edge: .leading))
                .zIndex(1)
            case .settings:
                SettingsView(app: app, onClose: { route = .recording })
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    .zIndex(1)
            case .finished(let id):
                FinishedView(app: app, detail: app.detail(for: id), stable: stable,
                             initialTab: .notes,
                             onBack: { route = .sessions },
                             onRecorder: { route = .recording },
                             onOpenSettings: { route = .settings })
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: route)
        .transformEnvironment(\.dynamicTypeSize) { if largeText { $0 = .accessibility2 } }
        .environment(\.lessonActivity, app.live?.notesStatus == .updating ? .notes : lessonActivity)
        .task {
            guard let controller = app as? AppController else { return }
            for await activity in await controller.lessonActivities() {
                lessonActivity = activity
            }
        }
        .preferredColorScheme(.dark)
    }
}
