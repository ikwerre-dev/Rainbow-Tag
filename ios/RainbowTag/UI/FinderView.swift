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
        let them = peer.record.latitude.flatMap { lat in
            peer.record.longitude.map { CLLocationCoordinate2D(latitude: lat, longitude: $0) }
        }

        return VStack(spacing: 0) {
            Map(position: $camera) {
                UserAnnotation()
                if let them {
                    Annotation(peer.record.name, coordinate: them) {
                        AvatarBubble(avatar: peer.record.avatar, size: 40)
                    }
                    if let me = engine.myLocation?.coordinate {
                        MapPolyline(coordinates: [me, them])
                            .stroke(Color.primary, style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [1, 9]))
                    }
                }
            }
            .mapStyle(.standard(pointsOfInterest: .excludingAll))

            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    AvatarBubble(avatar: peer.record.avatar, size: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(peer.record.name).font(.title2.bold())
                        Text(subtitle(peer, now: now))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(distanceText(proximity))
                        .font(.system(size: 48, weight: .bold).monospacedDigit())
                    Text(directionText(proximity))
                        .foregroundStyle(.secondary)
                }

                TechChips(active: engine.activeTech(for: peer, now: now), hops: peer.hops, uwbSupported: engine.uwbSupported)

                HStack(spacing: 12) {
                    Button {
                        showArrow = true
                    } label: {
                        Label("Show arrow", systemImage: "location.north.fill")
                    }
                    .buttonStyle(PrimaryButtonStyle())

                    Button {
                        hapticsOn.toggle()
                    } label: {
                        Image(systemName: hapticsOn ? "iphone.radiowaves.left.and.right" : "iphone.slash")
                            .font(.title3)
                            .frame(width: 54, height: 54)
                            .overlay(Circle().stroke(Color.primary.opacity(0.2)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(hapticsOn ? "Vibration on" : "Vibration off")
                }
            }
            .padding(24)
            .background(Color(.systemBackground))
        }
    }

    private func subtitle(_ peer: Peer, now: Date) -> String {
        var parts = ["Seen \(Ago.text(peer.record.date, now: now))"]
        if let battery = peer.record.battery { parts.append("\(battery)% battery") }
        return parts.joined(separator: " · ")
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
                    Image(systemName: "arrow.up")
                        .font(.system(size: 190, weight: .bold))
                        .rotationEffect(.degrees(angle))
                        .animation(.easeOut(duration: 0.25), value: angle)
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
                        .font(.system(size: 64, weight: .bold).monospacedDigit())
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
