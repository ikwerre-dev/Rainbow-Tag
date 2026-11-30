import MapKit
import SwiftUI

/// Everyone in the group, on a map and in a list.
struct HomeView: View {
    @EnvironmentObject var engine: MeshEngine
    @State private var sharing = false
    @State private var editingProfile = false
    @State private var confirmLeave = false
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var path: [Data] = []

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
                    Text(engine.group?.code ?? "")
                        .font(.headline.monospaced())
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { sharing = true } label: { Label("Invite friends", systemImage: "qrcode") }
                        Button { editingProfile = true } label: { Label("Edit profile", systemImage: "person.crop.circle") }
                        Button(role: .destructive) { confirmLeave = true } label: {
                            Label("Leave group", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .navigationDestination(for: Data.self) { id in
                FinderView(memberID: id)
            }
            .sheet(isPresented: $sharing) {
                NavigationStack {
                    ShareGroupView()
                        .toolbar { Button("Done") { sharing = false } }
                }
            }
            .sheet(isPresented: $editingProfile) {
                EditProfileView()
            }
            .onChange(of: engine.finderRequest, initial: true) { _, id in
                guard let id else { return }
                engine.finderRequest = nil
                sharing = false
                editingProfile = false
                if path.last != id { path = [id] }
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
            VStack(spacing: 8) {
                Text("Waiting for friends")
                    .font(.title2.bold())
                    .padding(.top, 24)
                Text("They'll show up here once they join and are nearby or online.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                ShareGroupView()
            }
        }
    }

    private var everyone: some View {
        VStack(spacing: 0) {
            Map(position: $camera) {
                UserAnnotation()
                ForEach(engine.peers) { peer in
                    if let lat = peer.record.latitude, let lon = peer.record.longitude {
                        Annotation(peer.record.name, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)) {
                            AvatarBubble(avatar: peer.record.avatar, size: 34)
                        }
                    }
                }
            }
            .mapStyle(.standard(pointsOfInterest: .excludingAll))
            .frame(height: 260)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                List(engine.peers) { peer in
                    NavigationLink(value: peer.id) {
                        PeerRow(peer: peer, proximity: engine.proximity(to: peer, now: context.date), now: context.date)
                    }
                }
                .listStyle(.plain)
            }
        }
    }
}

struct PeerRow: View {
    var peer: Peer
    var proximity: Proximity?
    var now: Date

    var body: some View {
        HStack(spacing: 14) {
            AvatarBubble(avatar: peer.record.avatar)
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.record.name).font(.headline)
                Text("Seen \(Ago.text(peer.record.date, now: now))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                if let proximity {
                    Text((proximity.source == .bluetooth ? "~" : "") + Geo.format(meters: proximity.meters))
                        .font(.headline.monospacedDigit())
                }
                Image(systemName: viaTech.symbol)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("via \(viaTech.rawValue)")
            }
        }
        .padding(.vertical, 4)
    }

    private var viaTech: Tech {
        switch peer.via {
        case .bluetooth: .bluetooth
        case .mesh: .mesh
        case .internet: .internet
        }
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
                            AvatarBubble(avatar: i, size: 60)
                                .overlay(Circle().stroke(Color.primary, lineWidth: avatar == i ? 3 : 0))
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
