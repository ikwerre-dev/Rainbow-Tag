import SwiftUI

@main
struct FlockApp: App {
    @StateObject private var engine = MeshEngine()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(engine)
        }
    }
}
