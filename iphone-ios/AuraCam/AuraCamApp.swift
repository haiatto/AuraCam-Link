import SwiftUI

@main
struct AuraCamApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.connection)
                .environmentObject(model.camera)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: model.onBecameActive()
            case .background: model.onBackground()
            default: break
            }
        }
    }
}
