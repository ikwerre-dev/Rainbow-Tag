import Combine
import CoreLocation
import Foundation
import simd
import UIKit

/// How far a friend is and how we know.
struct Proximity {
    var meters: Double
    var source: Tech
    /// Compass bearing to them in degrees (from GPS), if known.
    var bearing: Double?
    /// Angle relative to where the phone points, in radians (from UWB).
    var relativeAngle: Double?
}

/// Every phone is a router. The engine keeps the newest record of every
/// member, takes records in from Bluetooth, the mesh and the server, and
/// passes them on over every path it has.
final class MeshEngine: ObservableObject {
    @Published private(set) var group: TagGroup?
    @Published private(set) var profile: Profile?
    @Published private(set) var peers: [Peer] = []
    @Published private(set) var myLocation: CLLocation?
    @Published private(set) var heading: Double?
    @Published private(set) var bluetoothOn = false
    @Published private(set) var internetOn = false
    /// The friend on the finder screen; UWB is only started for them.
    @Published var focus: Data?
    /// A finder to open, from tapping the Live Activity.
    @Published var finderRequest: Data?

    private let db: Database
    private var table = PeerTable()
    private let location = LocationService()
    private let ble = BLETransport()
    private let server = ServerSync()
    private let uwb = UWBService()
    private(set) var memberID: Data
    private var seq: UInt32
    private var ownEnvelope: Envelope?
    private var deviceToMember: [UUID: Data] = [:]
    private var timer: Timer?
    private var running = false
    private var refreshScheduled = false
    private var registering = false

    var isReady: Bool { group != nil && profile != nil }

    init(db: Database = Database()) {
        self.db = db
        group = db.get(TagGroup.self, "group")
        profile = db.get(Profile.self, "profile")
        memberID = db.get(Data.self, "memberID") ?? Data.random(8)
        seq = db.get(UInt32.self, "seq") ?? 0
        db.set(memberID, "memberID")

        if let keys = group?.keys {
            for stored in db.loadPeers() {
                guard let record = keys.open(stored.envelope) else { continue }
                _ = table.merge(record: record, envelope: stored.envelope, hops: stored.hops, via: stored.via)
            }
        }
        refresh()

        UIDevice.current.isBatteryMonitoringEnabled = true
        ble.delegate = self
        location.onLocation = { [weak self] loc in
            self?.myLocation = loc
        }
        location.onHeading = { [weak self] h in
            self?.heading = h
        }
        server.onRecords = { [weak self] envelopes in
            envelopes.forEach { self?.ingest($0, hops: 0, via: .internet) }
        }
        server.onConnected = { [weak self] on in
            self?.internetOn = on
            if on { self?.publishOwn() }
        }
        uwb.onUpdate = { [weak self] member, distance, direction in
            self?.table.update(member) {
                if let distance { $0.uwbDistance = distance }
                $0.uwbDirection = direction
                $0.uwbAt = Date()
            }
            self?.scheduleRefresh()
        }

        startIfReady()
    }

    // MARK: Onboarding

    /// Creates a group locally. It works offline straight away (QR code);
    /// the 5-digit code starts working once the server has it.
    @discardableResult
    func createGroup() -> TagGroup {
        let g = TagGroup.create()
        setGroup(g)
        registerIfNeeded()
        return g
    }

    @MainActor
    func join(code: String) async throws {
        let g = try await server.lookup(code: code)
        setGroup(g)
    }

    /// Handles `rainbowtag://join?…` from a scanned QR code or the camera app.
    @discardableResult
    func join(url: URL) -> Bool {
        guard let g = TagGroup(joinURL: url) else { return false }
        if g.id != group?.id { setGroup(g) }
        return true
    }

    func setProfile(name: String, avatar: Int) {
        let p = Profile(name: name.trimmingCharacters(in: .whitespacesAndNewlines), avatar: avatar)
        profile = p
        db.set(p, "profile")
        if running { publishOwn() } else { startIfReady() }
    }

    func leaveGroup() {
        stop()
        group = nil
        db.set(Optional<TagGroup>.none, "group")
        table.removeAll()
        db.clearPeers()
        deviceToMember.removeAll()
        refresh()
    }

    private func setGroup(_ g: TagGroup) {
        stop()
        table.removeAll()
        db.clearPeers()
        deviceToMember.removeAll()
        // A fresh identity per group, so groups can't be linked.
        memberID = Data.random(8)
        seq = 0
        db.set(memberID, "memberID")
        db.set(seq, "seq")
        group = g
        db.set(g, "group")
        refresh()
        startIfReady()
    }

    // MARK: Running

    func startIfReady() {
        guard isReady, !running, let group else { return }
        running = true
        location.start()
        ble.start()
        server.connect(group: group)
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        publishOwn()
    }

    private func stop() {
        guard running else { return }
        running = false
        timer?.invalidate()
        timer = nil
        ble.stop()
        server.disconnect()
        location.stop()
        uwb.stopAll()
    }

    private func tick() {
        publishOwn()
        registerIfNeeded()
        ble.tick()
        refresh()
    }

    /// Seals a fresh record of ourselves. Bluetooth hands it out on the
    /// next sync; the server gets it now if we're online.
    private func publishOwn() {
        guard let group, let profile else { return }
        seq &+= 1
        db.set(seq, "seq")
        let loc = myLocation
        let battery = UIDevice.current.batteryLevel
        let record = MemberRecord(
            memberID: memberID,
            seq: seq,
            timestamp: UInt32(Date().timeIntervalSince1970),
            latitude: loc?.coordinate.latitude,
            longitude: loc?.coordinate.longitude,
            accuracy: loc?.horizontalAccuracy ?? 0,
            battery: battery >= 0 ? Int(battery * 100) : nil,
            avatar: profile.avatar,
            name: profile.name
        )
        guard let envelope = try? group.keys.seal(record) else { return }
        ownEnvelope = envelope
        server.send([envelope])
    }

    private func registerIfNeeded() {
        guard let g = group, !g.registered, !registering else { return }
        registering = true
        Task { @MainActor in
            defer { registering = false }
            guard let code = try? await server.register(g), group?.id == g.id else { return }
            group?.code = code
            group?.registered = true
            db.set(group, "group")
        }
    }

    /// The merge point for every path.
    private func ingest(_ envelope: Envelope, hops: UInt8, via: Via) {
        guard let group, envelope.memberID != memberID,
              let record = group.keys.open(envelope) else { return }
        let result = table.merge(record: record, envelope: envelope, hops: hops, via: via)
        guard result == .accepted else { return }
        db.savePeer(.init(envelope: envelope, hops: hops, via: via, receivedAt: Date()))
        // Bridge: anything heard locally goes up to the server too.
        if via != .internet { server.send([envelope]) }
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.refreshScheduled = false
            self?.refresh()
        }
    }

    private func refresh() {
        peers = table.peers.values.sorted {
            $0.record.name.localizedCaseInsensitiveCompare($1.record.name) == .orderedAscending
        }
    }

    // MARK: Reading state

    func peer(_ id: Data) -> Peer? { table.peers[id] }

    func proximity(to peer: Peer, now: Date = Date()) -> Proximity? {
        var gpsBearing: Double?
        var gpsDistance: Double?
        if let me = myLocation, let lat = peer.record.latitude, let lon = peer.record.longitude {
            let them = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            gpsBearing = Geo.bearing(from: me.coordinate, to: them)
            gpsDistance = Geo.distance(from: me.coordinate, to: them)
        }

        if let d = peer.uwbDistance, let at = peer.uwbAt, now.timeIntervalSince(at) < 3 {
            let angle = peer.uwbDirection.map { Double(asin(max(-1, min(1, $0.x)))) }
            return Proximity(meters: Double(d), source: .uwb, bearing: gpsBearing, relativeAngle: angle)
        }
        if let d = gpsDistance {
            return Proximity(meters: d, source: .gps, bearing: gpsBearing, relativeAngle: nil)
        }
        if let rssi = peer.rssi, let at = peer.rssiAt, now.timeIntervalSince(at) < 20 {
            return Proximity(meters: Geo.distance(rssi: rssi), source: .bluetooth, bearing: nil, relativeAngle: nil)
        }
        return nil
    }

    /// Which technologies are helping to find this person right now.
    func activeTech(for peer: Peer, now: Date = Date()) -> Set<Tech> {
        var techs: Set<Tech> = []
        switch peer.via {
        case .bluetooth: techs.insert(.bluetooth)
        case .mesh: techs.insert(.mesh)
        case .internet: techs.insert(.internet)
        }
        if let at = peer.rssiAt, now.timeIntervalSince(at) < 20 { techs.insert(.bluetooth) }
        if let at = peer.uwbAt, now.timeIntervalSince(at) < 3 { techs.insert(.uwb) }
        if peer.record.hasPosition, myLocation != nil { techs.insert(.gps) }
        return techs
    }

    var uwbSupported: Bool { UWBService.isSupported }

    /// Called when the finder opens, to try UWB on the next Bluetooth sync.
    func setFocus(_ member: Data?) {
        focus = member
        guard let member else { return }
        for (device, m) in deviceToMember where m == member {
            ble.syncSoon(device)
        }
    }
}

// MARK: - Bluetooth

extension MeshEngine: BLETransportDelegate {
    func bleFramesToSend() -> [Frame] {
        guard let group else { return [] }
        var frames: [Frame] = []
        if let own = ownEnvelope {
            frames.append(Frame(isOwn: true, hops: 0, groupTag: group.keys.tag, envelope: own))
        }
        frames += table.relayFrames(groupTag: group.keys.tag)
        return frames
    }

    func ble(received frame: Frame, from device: UUID) {
        guard let group, frame.groupTag == group.keys.tag, frame.hops <= Frame.maxHops else { return }
        if frame.isOwn {
            deviceToMember[device] = frame.envelope.memberID
        }
        let direct = frame.isOwn && frame.hops == 0
        ingest(frame.envelope, hops: frame.hops, via: direct ? .bluetooth : .mesh)
    }

    func ble(rssi: Int, from device: UUID) {
        guard let member = deviceToMember[device] else { return }
        table.update(member) {
            $0.rssi = rssi
            $0.rssiAt = Date()
        }
        scheduleRefresh()
    }

    func ble(poweredOn: Bool) {
        bluetoothOn = poweredOn
    }

    func bleUWBRequest(for device: UUID) -> Data? {
        guard let focus, deviceToMember[device] == focus, !uwb.isRunning(focus),
              let token = uwb.token(for: focus) else { return nil }
        return memberID + token
    }

    func ble(uwbRequest: Data, from device: UUID) -> Data? {
        guard uwbRequest.count > 8 else { return nil }
        let member = Data(uwbRequest.prefix(8))
        // Only range with members of our group.
        guard table.peers[member] != nil else { return nil }
        uwb.run(member: member, peerToken: Data(uwbRequest.dropFirst(8)))
        guard let token = uwb.token(for: member) else { return nil }
        return memberID + token
    }

    func ble(uwbReply: Data, from device: UUID) {
        guard uwbReply.count > 8 else { return }
        uwb.run(member: Data(uwbReply.prefix(8)), peerToken: Data(uwbReply.dropFirst(8)))
    }
}
