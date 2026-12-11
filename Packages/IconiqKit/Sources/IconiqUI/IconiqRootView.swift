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

    @State private var route: RootRoute
    @State private var initialSheet: SheetKind = .none
    @State private var detailCache: [UUID: any SessionDetailControlling] = [:]

    public init(app: any AppControlling) {
        self.app = app
        let screen = (app as? DemoApp)?.screen
        var initial: RootRoute = .recording
        var sheet: SheetKind = .none
        switch screen {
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
        Group {
            switch route {
            case .recording:
                RecordingView(app: app, stable: stable, initialSheet: initialSheet,
                              onOpenSessions: { route = .sessions },
                              onOpenSettings: { route = .settings },
                              onFinished: { id in
                                  if let id { route = .finished(id) }
                                  else if let first = app.sessions.first { route = .finished(first.id) }
                              })
            case .sessions:
                SessionsView(app: app, onClose: { route = .recording }, onOpen: { id in
                    _ = detail(for: id)
                    route = .finished(id)
                })
            case .settings:
                SettingsView(app: app, onClose: { route = .recording })
            case .finished(let id):
                FinishedView(app: app, detail: detail(for: id), stable: stable,
                             initialTab: (app as? DemoApp)?.screen == .media ? .images : .notes,
                             onBack: { route = .sessions },
                             onOpenSettings: { route = .settings })
            }
        }
        .dynamicTypeSize(largeText ? .accessibility2 : .large)
        .preferredColorScheme(.dark)
    }

    private func detail(for id: UUID) -> any SessionDetailControlling {
        if let cached = detailCache[id] { return cached }
        let created = app.detail(for: id)
        // Cache on the next runloop tick via a detached assignment is not possible in a getter;
        // DemoApp already caches its own details, and generic coordinators may rebuild cheaply.
        return created
    }
}
