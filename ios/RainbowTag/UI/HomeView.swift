import MapKit
import SwiftUI

/// Where the home screen's navigation can go.
enum Route: Hashable {
    case finder(Data)
    case chats
    case chat(Data)
}

/// Everyone in the group: a map with the group on it, then each friend.
struct HomeView: View {
    @EnvironmentObject var engine: MeshEngine
    @State private var sharing = false
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var path = NavigationPath()
    /// How far the list is pulled down past the top, so the map can stretch.
    @State private var pull: CGFloat = 0
    private let mapHeight: CGFloat = 380

    var body: some View {
        NavigationStack(path: $path) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                ScrollView {
                    VStack(spacing: 0) {
                        // Until someone joins, it's just the invite: code and QR.
                        if engine.peers.isEmpty {
                            emptyState
                        } else {
                            map
                            friends(now: context.date)
                        }
                    }
                }
                .onScrollGeometryChange(for: CGFloat.self) { geo in
                    -(geo.contentOffset.y + geo.contentInsets.top)
                } action: { _, value in
                    pull = max(0, value)
                }
                .ignoresSafeArea(edges: engine.peers.isEmpty ? [] : .top)
                .background(Color(.systemGroupedBackground))
            }
            .toolbar(.hidden, for: .navigationBar)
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
            }
            .onChange(of: engine.finderRequest, initial: true) { _, id in
                guard let id else { return }
                engine.finderRequest = nil
                sharing = false
                path = NavigationPath([Route.finder(id)])
            }
        }
    }

    private var map: some View {
        Map(position: $camera) {
            UserAnnotation()
            ForEach(engine.peers) { peer in
                if let lat = peer.record.latitude, let lon = peer.record.longitude {
                    Annotation(peer.record.name, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)) {
                        AvatarBubble(avatar: peer.record.avatar, size: 38)
                            .shadow(color: .black.opacity(0.25), radius: 5, y: 2)
                    }
                }
            }
        }
        .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
        .mapControls { }
        // Pulling down stretches the map from the top instead of moving it.
        .frame(height: mapHeight + pull)
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 36, bottomTrailingRadius: 36, style: .continuous))
        .overlay(alignment: .top) {
            HStack {
                StatusDots()
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .glassEffect(.regular, in: Capsule())
                Spacer()
                Button { sharing = true } label: {
                    HStack(spacing: 8) {
                        Circle().fill(Rainbow.angular).frame(width: 10, height: 10)
                        Text(engine.group?.code ?? "")
                            .font(.headline.monospacedDigit())
                            .tracking(2)
                        Image(systemName: "qrcode").font(.subheadline)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Capsule())
                .accessibilityLabel("Group code \(engine.group?.code ?? ""). Invite friends")
            }
            .padding(.horizontal, 16)
            .padding(.top, 60)
        }
        .overlay(alignment: .bottomTrailing) {
            Button {
                withAnimation(.smooth) { camera = .userLocation(fallback: .automatic) }
            } label: {
                Image(systemName: "location.fill")
                    .font(.headline)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Circle())
            .padding(16)
            .accessibilityLabel("Show me")
        }
        // Keep its slot in the list fixed and let the extra height grow
        // upward, so the top stays pinned under the status bar.
        .frame(height: mapHeight, alignment: .bottom)
    }

    private func friends(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(engine.peers.count == 1 ? "1 friend" : "\(engine.peers.count) friends")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
            ForEach(engine.peersByDistance(now: now)) { peer in
                NavigationLink(value: Route.finder(peer.id)) {
                    PeerRow(peer: peer,
                            proximity: engine.proximity(to: peer, now: now),
                            height: engine.heightDifference(to: peer),
                            heading: engine.heading,
                            now: now)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .shadow(color: .black.opacity(0.04), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 120)
    }

    /// Until someone joins: just the invite.
    private var emptyState: some View {
        ShareGroupView()
            .padding(.top, 8)
            .padding(.bottom, 100)
    }
}

/// One friend on the Friends page: who, what they're doing, how far and
/// which way, and a rainbow bar that fills as you get closer.
struct PeerRow: View {
    var peer: Peer
    var proximity: Proximity?
    var height: Double?
    var heading: Double? = nil
    var now: Date

    private var fresh: Bool { now.timeIntervalSince(peer.record.date) < 120 }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                AvatarBubble(avatar: peer.record.avatar, size: 52)
                    .opacity(fresh ? 1 : 0.55)
                    .overlay(alignment: .bottomTrailing) {
                        Circle()
                            .fill(fresh ? Color.green : Color.gray)
                            .frame(width: 13, height: 13)
                            .overlay(Circle().strokeBorder(Color(.secondarySystemGroupedBackground), lineWidth: 2.5))
                            .offset(x: 1, y: 1)
                    }

                VStack(alignment: .leading, spacing: 4) {
                    Text(peer.record.name)
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Image(systemName: viaTech.symbol)
                            .font(.caption2.weight(.semibold))
                        Text(status)
                            .lineLimit(1)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 4) {
                    distance
                    direction
                }
            }

            ClosenessBar(meters: proximity?.meters, height: 4)
        }
        .padding(16)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// "Walking · now", or "Seen 5 min ago" once they've gone quiet.
    private var status: String {
        guard fresh else { return "Seen \(Ago.text(peer.record.date, now: now))" }
        return [peer.record.motion.label ?? "Online", Ago.text(peer.record.date, now: now)].joined(separator: " · ")
    }

    @ViewBuilder
    private var distance: some View {
        if let p = proximity {
            let parts = Self.parts(p)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(parts.value)
                    .font(.system(.title2, design: .rounded).weight(.bold).monospacedDigit())
                    .contentTransition(.numericText())
                Text(parts.unit)
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("—")
                .font(.system(.title2, design: .rounded).weight(.bold))
                .foregroundStyle(.secondary)
        }
    }

    /// Height, then an arrow towards them (turned by the compass when we
    /// have one) and the compass point.
    private var direction: some View {
        HStack(spacing: 6) {
            if let h = height.flatMap(Height.short) {
                Text(h)
            }
            if let bearing = proximity?.bearing {
                HStack(spacing: 3) {
                    Image(systemName: "location.north.fill")
                        .font(.caption2)
                        .rotationEffect(.degrees(bearing - (heading ?? 0)))
                    Text(Self.compassShort(bearing))
                }
            } else if proximity?.source == .bluetooth || proximity?.source == .uwb {
                Text("Nearby")
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
    }

    private static func parts(_ p: Proximity) -> (value: String, unit: String) {
        let prefix = p.source == .bluetooth ? "~" : ""
        if p.meters < 1 { return ("<1", "m") }
        if p.meters < 1000 { return (prefix + String(Int(p.meters.rounded())), "m") }
        return (prefix + String(format: "%.1f", p.meters / 1000), "km")
    }

    private static func compassShort(_ degrees: Double) -> String {
        let names = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return names[Int((degrees + 22.5) / 45) % 8]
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

