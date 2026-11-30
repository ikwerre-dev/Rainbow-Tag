import SwiftUI

@main
struct RainbowTagApp: App {
    @StateObject private var engine = MeshEngine()
    @StateObject private var liveActivity = FinderActivityController()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(engine)
                .environmentObject(liveActivity)
                .task { liveActivity.attach(engine) }
        }
    }
}
