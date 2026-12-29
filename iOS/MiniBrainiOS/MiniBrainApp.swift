import MiniBrainCore
import SwiftUI

@main
struct MiniBrainApp: App {
    @State private var model: AppModel?
    @State private var startupError: String?
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if let model {
                    RootView(model: model)
                } else if let startupError {
                    ContentUnavailableView("Library couldn't open", systemImage: "exclamationmark.triangle", description: Text(startupError))
                } else {
                    ProgressView()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active: model?.importShared(); model?.connect()
                case .background: model?.disconnect()
                default: break
                }
            }
            .task {
                guard model == nil, startupError == nil else { return }
                do { model = try AppModel() } catch { startupError = String(describing: error) }
            }
        }
    }
}

struct RootView: View {
    let model: AppModel

    var body: some View {
        TabView {
            Tab("Library", systemImage: "square.grid.2x2") { LibraryScreen(model: model) }
            Tab("Settings", systemImage: "gearshape") { SettingsScreen(model: model) }
        }
    }
}
