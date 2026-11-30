import SwiftUI

enum AppTab: Hashable { case friends, chat, discover, you }

/// The app once you're in a group: a Liquid Glass tab bar with the live
/// session riding above it.
struct MainTabs: View {
    @EnvironmentObject var engine: MeshEngine
    @EnvironmentObject var publicMode: PublicMode
    @State private var tab: AppTab = .friends

    var body: some View {
        TabView(selection: $tab) {
            Tab("Friends", systemImage: "map", value: .friends) {
                HomeView()
            }
            Tab("Chat", systemImage: "bubble", value: .chat) {
                ChatTab()
            }
            .badge(engine.totalUnread)
            Tab("Discover", systemImage: "sparkles", value: .discover) {
                DiscoverView()
            }
            .badge(publicMode.totalUnread)
            Tab("You", systemImage: "person", value: .you) {
                YouView()
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .onChange(of: engine.finderRequest) { _, id in
            if id != nil { tab = .friends }
        }
    }
}

/// The Chat tab: group chat and direct messages.
struct ChatTab: View {
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            ChatListView()
                .navigationDestination(for: Route.self) { route in
                    switch route {
                    case .finder(let id): FinderView(memberID: id)
                    case .chats: ChatListView()
                    case .chat(let id): ConversationView(conversation: id)
                    }
                }
        }
    }
}

/// Your profile, the group, and settings.
struct YouView: View {
    @EnvironmentObject var engine: MeshEngine
    @EnvironmentObject var publicMode: PublicMode
    @EnvironmentObject var liveActivity: LiveActivityController
    @State private var editingProfile = false
    @State private var sharing = false
    @State private var confirmLeave = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 16) {
                        AvatarBubble(avatar: engine.profile?.avatar ?? 0, size: 72)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(engine.profile?.name ?? "").font(.title2.bold())
                            Button("Edit profile") { editingProfile = true }
                                .font(.subheadline)
                        }
                    }
                    .padding(.vertical, 8)
                }

                Section("Group") {
                    Button { sharing = true } label: {
                        HStack {
                            Label("Invite friends", systemImage: "qrcode")
                            Spacer()
                            Text(engine.group?.code ?? "")
                                .font(.body.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: Binding(get: { liveActivity.enabled }, set: { liveActivity.setEnabled($0) })) {
                        Label("Live session", systemImage: "dot.radiowaves.left.and.right")
                    }
                }

                Section {
                    NavigationLink {
                        DiscoverView(embedded: true)
                    } label: {
                        HStack {
                            Label("Public mode", systemImage: "sparkles")
                            Spacer()
                            Text(publicMode.on ? "On" : "Off").foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("Lets Rainbow Tag users outside your group see you nearby and message you. Off unless you turn it on.")
                }

                Section("Status") {
                    LabeledContent("Bluetooth", value: engine.bluetoothOn ? "On" : "Off")
                    LabeledContent("Internet", value: engine.internetOn ? "Connected" : "Offline")
                    LabeledContent("GPS", value: engine.myLocation != nil ? "Fixed" : "Searching")
                    if let alt = engine.myAltitude {
                        LabeledContent("Height", value: "\(Int(alt.meters.rounded())) m ±\(Int(alt.accuracy.rounded()))")
                    }
                }

                Section {
                    Button("Leave group", role: .destructive) { confirmLeave = true }
                }
            }
            .navigationTitle("You")
            .sheet(isPresented: $editingProfile) { EditProfileView() }
            .sheet(isPresented: $sharing) {
                NavigationStack {
                    ShareGroupView().toolbar { Button("Done") { sharing = false } }
                }
            }
            .confirmationDialog("Leave this group?", isPresented: $confirmLeave, titleVisibility: .visible) {
                Button("Leave group", role: .destructive) { engine.leaveGroup() }
            } message: {
                Text("You'll stop sharing your location with this group.")
            }
        }
    }
}
