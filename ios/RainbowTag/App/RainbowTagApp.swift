import SwiftUI

@main
struct RainbowTagApp: App {
    @StateObject private var engine = MeshEngine()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(engine)
        }
    }
}
