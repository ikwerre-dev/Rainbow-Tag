import SwiftUI

/// Onboarding: create or join → (share the code) → nickname → avatar → home.
struct RootView: View {
    @EnvironmentObject var engine: MeshEngine

    enum Step: Hashable { case join, share, avatar }
    @State private var path: [Step] = []
    @State private var nickname = ""
    @State private var pendingJoin: URL?

    var body: some View {
        Group {
            if engine.isReady {
                HomeView()
            } else if engine.group == nil {
                NavigationStack(path: $path) {
                    WelcomeView(
                        onCreate: {
                            engine.createGroup()
                            path = [.share]
                        },
                        onJoin: { path = [.join] }
                    )
                    .navigationDestination(for: Step.self) { step in
                        switch step {
                        case .join: JoinView(onJoined: { path = [] })
                        case .share, .avatar: EmptyView()
                        }
                    }
                }
            } else {
                NavigationStack(path: $path) {
                    profileStart
                        .navigationDestination(for: Step.self) { step in
                            switch step {
                            case .share: ShareGroupView(onContinue: { path = [] }) // back to nickname
                            case .avatar:
                                AvatarPickerView(name: nickname) { avatar in
                                    engine.setProfile(name: nickname, avatar: avatar)
                                }
                            case .join: EmptyView()
                            }
                        }
                }
            }
        }
        .onOpenURL { url in
            if let hex = FinderLink.memberHex(from: url) {
                if let id = Data(hex: hex), engine.peer(id) != nil { engine.finderRequest = id }
                return
            }
            if engine.group == nil {
                engine.join(url: url)
                path = []
            } else if TagGroup(joinURL: url)?.id != engine.group?.id {
                pendingJoin = url
            }
        }
        .alert("Switch group?", isPresented: Binding(get: { pendingJoin != nil }, set: { if !$0 { pendingJoin = nil } })) {
            Button("Switch") {
                if let url = pendingJoin { engine.join(url: url) }
                pendingJoin = nil
            }
            Button("Stay", role: .cancel) { pendingJoin = nil }
        } message: {
            Text("You'll leave your current group and join the new one.")
        }
    }

    /// The nickname step. A group creator sees the code first.
    @ViewBuilder
    private var profileStart: some View {
        NicknameView(name: $nickname) { path.append(.avatar) }
            .onAppear {
                if nickname.isEmpty { nickname = engine.profile?.name ?? "" }
            }
    }
}
