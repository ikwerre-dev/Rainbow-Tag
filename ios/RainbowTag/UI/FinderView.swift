import MapKit
import SwiftUI

/// One friend: a line to them on the map, the distance, which technology
/// is finding them, and taps that speed up as you get closer.
struct FinderView: View {
    @EnvironmentObject var engine: MeshEngine
    let memberID: Data

    @State private var haptics = ProximityHaptics()
    @AppStorage("rainbowtag.haptics") private var hapticsOn = true
    @State private var showArrow = false
    @State private var camera: MapCameraPosition = .automatic

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            if let peer = engine.peer(memberID) {
                content(peer, now: context.date)
            } else {
                ContentUnavailableView("Not in the group", systemImage: "person.slash")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            engine.setFocus(memberID)
            if hapticsOn { haptics.start() }
        }
        .onDisappear {
            haptics.stop()
            if engine.focus == memberID && !showArrow { engine.setFocus(nil) }
        }
        .onChange(of: hapticsOn) { _, on in on ? haptics.start() : haptics.stop() }
        .onChange(of: showArrow) { _, open in
            // The arrow screen runs its own haptics.
            if open { haptics.stop() } else if hapticsOn { haptics.start() }
        }
        .task {
            while !Task.isCancelled {
                haptics.update(distance: engine.peer(memberID).flatMap { engine.proximity(to: $0)?.meters })
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        .fullScreenCover(isPresented: $showArrow) {
            ArrowView(memberID: memberID)
        }
    }

    private func content(_ peer: Peer, now: Date) -> some View {
        let proximity = engine.proximity(to: peer, now: now)
        let height = engine.heightDifference(to: peer)
        let them = peer.record.latitude.flatMap { lat in
            peer.record.longitude.map { CLLocationCoordinate2D(latitude: lat, longitude: $0) }
        }

        return Map(position: $camera) {
            UserAnnotation()
            if let them {
                Annotation(peer.record.name, coordinate: them) {
                    AvatarBubble(avatar: peer.record.avatar, size: 44)
                        .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
                }
                if let me = engine.myLocation?.coordinate {
                    MapPolyline(coordinates: [me, them])
                        .stroke(Rainbow.linear, style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [0.5, 10]))
                }
            }
        }
        .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    AvatarBubble(avatar: peer.record.avatar, size: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(peer.record.name).font(.title3.bold())
                        Text(subtitle(peer, now: now))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    LiveActivityPill()
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(distanceText(proximity))
                            .font(.system(size: 54, weight: .bold, design: .rounded).monospacedDigit())
                            .contentTransition(.numericText())
                            .animation(.smooth, value: proximity?.meters)
                    }
                    Text(directionText(proximity))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                ClosenessBar(meters: proximity?.meters)

                FlowRow(spacing: 8) {
                    if let height {
                        InfoChip(symbol: height > 0 ? "arrow.up" : (height < 0 ? "arrow.down" : "equal"),
                                 text: [Height.long(height), Height.floors(height)].compactMap { $0 }.joined(separator: " · "))
                    }
                    if let floor = peer.record.floor {
                        InfoChip(symbol: "building.2", text: "Floor \(floor)")
                    }
                    if let motion = peer.record.motion.label {
                        InfoChip(symbol: peer.record.motion.symbol, text: motion)
                    }
                    if let battery = peer.record.battery {
                        InfoChip(symbol: battery < 20 ? "battery.25" : "battery.75", text: "\(battery)%")
                    }
                }

                TechChips(active: engine.activeTech(for: peer, now: now), hops: peer.hops, uwbSupported: engine.uwbSupported)

                HStack(spacing: 10) {
                    Button {
                        showArrow = true
                    } label: {
                        Label("Arrow", systemImage: "location.north.fill")
                    }
                    .buttonStyle(PrimaryButtonStyle())

                    NavigationLink(value: Route.chat(memberID)) {
                        Image(systemName: "bubble.left.fill")
                            .overlay(alignment: .topTrailing) {
                                UnreadBadge(count: engine.unreadCount(memberID)).offset(x: 12, y: -10)
                            }
                    }
                    .buttonStyle(CircleButtonStyle())
                    .accessibilityLabel("Message \(peer.record.name)")

                    Button {
                        hapticsOn.toggle()
                    } label: {
                        Image(systemName: hapticsOn ? "iphone.radiowaves.left.and.right" : "iphone.slash")
                    }
                    .buttonStyle(CircleButtonStyle())
                    .accessibilityLabel(hapticsOn ? "Vibration on" : "Vibration off")
                }
            }
            .padding(20)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
    }

    private func subtitle(_ peer: Peer, now: Date) -> String {
        "Seen \(Ago.text(peer.record.date, now: now))"
    }

    private func distanceText(_ p: Proximity?) -> String {
        guard let p else { return "—" }
        return (p.source == .bluetooth ? "~" : "") + Geo.format(meters: p.meters)
    }

    private func directionText(_ p: Proximity?) -> String {
        guard let p else { return "No position yet. Waiting for their phone." }
        switch p.source {
        case .uwb: return "Measured by Ultra Wideband"
        case .bluetooth: return "Nearby, estimated from Bluetooth signal"
        default:
            if let bearing = p.bearing { return "To the \(Geo.compassName(bearing)), by GPS" }
            return "By GPS"
        }
    }
}

/// Full-screen arrow pointing at the friend.
struct ArrowView: View {
    @EnvironmentObject var engine: MeshEngine
    @Environment(\.dismiss) private var dismiss
    let memberID: Data

    @State private var haptics = ProximityHaptics()
    @AppStorage("rainbowtag.haptics") private var hapticsOn = true

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            let peer = engine.peer(memberID)
            let proximity = peer.flatMap { engine.proximity(to: $0, now: context.date) }
            let angle = rotation(proximity)

            VStack(spacing: 16) {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.title2.weight(.semibold))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Close")
                }
                Spacer()

                if let angle {
                    ZStack {
                        Circle()
                            .strokeBorder(Rainbow.angular, lineWidth: 3)
                            .opacity(0.35)
                            .frame(width: 290, height: 290)
                        Image(systemName: "location.north.fill")
                            .font(.system(size: 170, weight: .bold))
                            .foregroundStyle(Rainbow.diagonal)
                            .rotationEffect(.degrees(angle))
                            .animation(.easeOut(duration: 0.25), value: angle)
                    }
                    .accessibilityLabel("Arrow pointing \(Int(angle)) degrees")
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 120))
                        .symbolEffect(.pulse)
                    Text(proximity == nil
                         ? "Waiting for a position."
                         : "No direction yet. Hold the phone flat, or step outside for GPS.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let proximity {
                    Text(proximity.meters < 2 ? "Right here" : (proximity.source == .bluetooth ? "~" : "") + Geo.format(meters: proximity.meters))
                        .font(.system(size: 64, weight: .bold, design: .rounded).monospacedDigit())
                        .contentTransition(.numericText())
                    if let peer, let h = engine.heightDifference(to: peer), abs(h) >= 2 {
                        Text([Height.long(h), Height.floors(h)].compactMap { $0 }.joined(separator: " · "))
                            .font(.headline)
                    }
                    Label(sourceText(proximity), systemImage: proximity.source.symbol)
                        .foregroundStyle(.secondary)
                }
                if let peer {
                    Text(peer.record.name).font(.title3.weight(.semibold))
                }
            }
            .padding(24)
        }
        .onAppear {
            engine.setFocus(memberID)
            if hapticsOn { haptics.start() }
        }
        .onDisappear { haptics.stop() }
        .task {
            while !Task.isCancelled {
                haptics.update(distance: engine.peer(memberID).flatMap { engine.proximity(to: $0)?.meters })
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    /// Degrees to rotate an up-arrow so it points at them.
    private func rotation(_ p: Proximity?) -> Double? {
        guard let p else { return nil }
        var degrees: Double
        if let angle = p.relativeAngle {
            degrees = angle * 180 / .pi
        } else if let bearing = p.bearing, let heading = engine.heading {
            degrees = bearing - heading
        } else {
            return nil
        }
        // Keep it in -180...180 so the arrow turns the short way.
        degrees = (degrees + 540).truncatingRemainder(dividingBy: 360) - 180
        return degrees
    }

    private func sourceText(_ p: Proximity) -> String {
        switch p.source {
        case .uwb: "Ultra Wideband"
        case .bluetooth: "Bluetooth estimate"
        case .gps: "GPS"
        default: p.source.rawValue
        }
    }
}

/// Says whether the Live Activity is on the Lock Screen, or why not.
struct LiveActivityPill: View {
    @EnvironmentObject var liveActivity: FinderActivityController

    var body: some View {
        switch liveActivity.status {
        case .live:
            pill("Live", symbol: "dot.radiowaves.left.and.right", tint: .green)
                .accessibilityLabel("Live Activity on your Lock Screen")
        case .disabled:
            Button { open() } label: { pill("Live off", symbol: "exclamationmark.circle", tint: .orange) }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Settings to allow Live Activities")
        case .failed(let reason):
            pill("Live failed", symbol: "exclamationmark.triangle", tint: .red)
                .accessibilityLabel("Live Activity failed: \(reason)")
                .help(reason)
        case .idle, .stopped:
            EmptyView()
        }
    }

    private func pill(_ text: String, symbol: String, tint: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private func open() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
}
