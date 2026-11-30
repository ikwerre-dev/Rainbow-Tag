import SwiftUI

@main
struct RainbowTagApp: App {
    @StateObject private var engine = MeshEngine()
    @StateObject private var liveActivity = LiveActivityController()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(engine)
                .environmentObject(liveActivity)
                .environmentObject(engine.publicMode)
                .task { liveActivity.attach(engine) }
        }
    }
}
