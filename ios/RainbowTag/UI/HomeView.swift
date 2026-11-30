import MapKit
import SwiftUI

/// Where the home screen's navigation can go.
enum Route: Hashable {
    case finder(Data)
    case chats
    case chat(Data)
}

/// Everyone in the group, on a map and in a list.
struct HomeView: View {
    @EnvironmentObject var engine: MeshEngine
    @EnvironmentObject var liveActivity: LiveActivityController
    @State private var sharing = false
    @State private var editingProfile = false
    @State private var confirmLeave = false
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if engine.peers.isEmpty {
                    emptyState
                } else {
                    everyone
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { StatusDots() }
                ToolbarItem(placement: .principal) {
                    Button { sharing = true } label: {
                        HStack(spacing: 6) {
                            Circle().fill(Rainbow.angular).frame(width: 10, height: 10)
                            Text(engine.group?.code ?? "")
                                .font(.headline.monospacedDigit())
                                .tracking(2)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Group code \(engine.group?.code ?? ""). Invite friends")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    NavigationLink(value: Route.chats) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .overlay(alignment: .topTrailing) {
                                UnreadBadge(count: engine.totalUnread).offset(x: 10, y: -8)
                            }
                    }
                    .accessibilityLabel("Chat, \(engine.totalUnread) unread")
                    Menu {
                        Button { sharing = true } label: { Label("Invite friends", systemImage: "qrcode") }
                        Button { editingProfile = true } label: { Label("Edit profile", systemImage: "person.crop.circle") }
                        Button(role: .destructive) { confirmLeave = true } label: {
                            Label("Leave group", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .finder(let id): FinderView(memberID: id)
                case .chats: ChatListView()
                case .chat(let id): ConversationView(conversation: id)
                }
            }
            .sheet(isPresented: $sharing) {
                NavigationStack {
                    ShareGroupView()
                        .toolbar { Button("Done") { sharing = false } }
                }
                .presentationDetents([.large])
            }
            .sheet(isPresented: $editingProfile) {
                EditProfileView()
            }
            .onChange(of: engine.finderRequest, initial: true) { _, id in
                guard let id else { return }
                engine.finderRequest = nil
                sharing = false
                editingProfile = false
                path = NavigationPath([Route.finder(id)])
            }
            .confirmationDialog("Leave this group?", isPresented: $confirmLeave, titleVisibility: .visible) {
                Button("Leave group", role: .destructive) { engine.leaveGroup() }
            } message: {
                Text("You'll stop sharing your location with this group.")
            }
        }
    }

    private var emptyState: some View {
        ScrollView {
            VStack(spacing: 10) {
                RainbowRings()
                    .frame(width: 92, height: 92)
                    .padding(.top, 32)
                Text("Waiting for friends")
                    .font(.title2.bold())
                    .padding(.top, 8)
                Text("They'll show up here once they join and are nearby or online.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                ShareGroupView()
            }
        }
    }

    private var everyone: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            List {
                Section {
                    Map(position: $camera) {
                        UserAnnotation()
                        ForEach(engine.peers) { peer in
                            if let lat = peer.record.latitude, let lon = peer.record.longitude {
                                Annotation(peer.record.name, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)) {
                                    AvatarBubble(avatar: peer.record.avatar, size: 36)
                                        .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                                }
                            }
                        }
                    }
                    .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
                    .mapControls { }
                    .frame(height: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)

                    LiveSessionRow()
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 4, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }

                Section {
                    ForEach(engine.peers) { peer in
                        NavigationLink(value: Route.finder(peer.id)) {
                            PeerRow(peer: peer,
                                    proximity: engine.proximity(to: peer, now: context.date),
                                    height: engine.heightDifference(to: peer),
                                    now: context.date)
                        }
                        .listRowSeparator(.hidden)
                    }
                } header: {
                    Text("\(engine.peers.count) friend\(engine.peers.count == 1 ? "" : "s")")
                        .font(.footnote.weight(.semibold))
                        .textCase(nil)
                }
            }
            .listStyle(.plain)
        }
    }
}

struct PeerRow: View {
    var peer: Peer
    var proximity: Proximity?
    var height: Double?
    var now: Date

    private var fresh: Bool { now.timeIntervalSince(peer.record.date) < 120 }

    var body: some View {
        HStack(spacing: 14) {
            AvatarBubble(avatar: peer.record.avatar, size: 48)
                .opacity(fresh ? 1 : 0.5)
            VStack(alignment: .leading, spacing: 4) {
                Text(peer.record.name).font(.headline)
                HStack(spacing: 6) {
                    Image(systemName: viaTech.symbol)
                    if let motion = peer.record.motion.label, fresh {
                        Text(motion)
                    } else {
                        Text("Seen \(Ago.text(peer.record.date, now: now))")
                    }
                    if let h = height.flatMap(Height.short) {
                        Text(h).fontWeight(.semibold)
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) {
                Text(proximity.map { ($0.source == .bluetooth ? "~" : "") + Geo.format(meters: $0.meters) } ?? "—")
                    .font(.system(.title3, design: .rounded).weight(.bold).monospacedDigit())
                ClosenessBar(meters: proximity?.meters, height: 4)
                    .frame(width: 56)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private var viaTech: Tech {
        switch peer.via {
        case .bluetooth: .bluetooth
        case .mesh: .mesh
        case .internet: .internet
        }
    }
}

/// The logo: three rainbow rings.
struct RainbowRings: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                ForEach(0..<3) { i in
                    Circle()
                        .strokeBorder(Rainbow.angular, lineWidth: w * 0.07)
                        .padding(w * 0.16 * CGFloat(i))
                        .opacity(1 - Double(i) * 0.25)
                        .rotationEffect(.degrees(Double(i) * 50))
                }
                Circle().fill(Color.primary).frame(width: w * 0.14)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

struct EditProfileView: View {
    @EnvironmentObject var engine: MeshEngine
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var avatar = 0

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 24) {
                TextField("Nickname", text: $name)
                    .font(.title)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                    ForEach(Avatars.all.indices, id: \.self) { i in
                        Button { avatar = i } label: {
                            AvatarBubble(avatar: i, size: 60, ring: avatar == i)
                                .scaleEffect(avatar == i ? 1.08 : 1)
                                .animation(.snappy, value: avatar)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Spacer()
            }
            .padding(24)
            .navigationTitle("Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        engine.setProfile(name: name, avatar: avatar)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                name = engine.profile?.name ?? ""
                avatar = engine.profile?.avatar ?? 0
            }
        }
    }
}

/// Starts or ends the Live Activity session: your nearest friends on the
/// Lock Screen and in the Dynamic Island when you leave the app.
struct LiveSessionRow: View {
    @EnvironmentObject var liveActivity: LiveActivityController

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Color.primary.opacity(0.06))
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(liveActivity.status == .live ? AnyShapeStyle(Rainbow.diagonal) : AnyShapeStyle(.secondary))
                    .symbolEffect(.variableColor.iterative, isActive: liveActivity.status == .live)
            }
            .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 1) {
                Text("Live session").font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Live session", isOn: Binding(
                get: { liveActivity.enabled },
                set: { liveActivity.setEnabled($0) }
            ))
            .labelsHidden()
        }
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var detail: String {
        switch liveActivity.status {
        case .live: "Nearest friends on your Lock Screen"
        case .waiting: "Starts when a friend shows up"
        case .disabled: "Turn on Live Activities in Settings"
        case .failed(let reason): reason
        case .off: "Keep your nearest friends on the Lock Screen"
        }
    }
}
