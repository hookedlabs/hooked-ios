import SwiftUI

@main
struct HookedApp: App {
    @State private var app = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .onOpenURL { app.handle(url: $0) }
        }
        .backgroundTask(.appRefresh(Notifier.refreshTask)) { await app.backgroundRefresh() }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(Theme.schemeKey) private var scheme = "default"
    @AppStorage(Theme.appearanceKey) private var appearance = Appearance.system.rawValue

    var body: some View {
        @Bindable var app = app
        // Theme colours are read at render time: a new scheme rebuilds the whole tree (the path survives).
        let _ = (Theme.palette = Palette.named(scheme))
        Group {
            if let sessions = app.sessions {
                NavigationStack(path: $app.path) {
                    SessionsListView(store: sessions)
                        .navigationDestination(for: String.self) { id in
                            switch id {
                            case ScheduledView.route: ScheduledView(store: sessions)
                            case SettingsView.route: SettingsView()
                            case SkillsView.route: SkillsView()
                            case _ where id.hasPrefix(SkillDetailView.prefix): SkillDetailView(id: String(id.dropFirst(SkillDetailView.prefix.count)))
                            default: SessionView(id: id, sessions: sessions)
                            }
                        }
                }
            } else {
                ConnectView()
            }
        }
        .id(scheme)
        .tint(Theme.accent)
        .preferredColorScheme(Appearance(rawValue: appearance)?.scheme)
        .alert("hooked", isPresented: Binding(get: { app.notice != nil }, set: { if !$0 { app.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(app.notice ?? "")
        }
        .onChange(of: scenePhase) { _, phase in
            // The stream lives on briefly in the background for notifications; reopen and refetch on return.
            if phase == .background { app.enterBackground() } else if phase == .active { app.enterForeground() }
        }
    }
}
