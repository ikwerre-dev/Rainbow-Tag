import Combine
import CoreLocation
import CryptoKit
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
    /// Our height above sea level (barometer, else GPS) and what we're doing.
    @Published private(set) var myAltitude: (meters: Double, accuracy: Double)?
    @Published private(set) var myMotion: Motion = .unknown
    /// Every chat message in this group, oldest first.
    @Published private(set) var messages: [ChatMessage] = []
    /// The conversation on screen, so it isn't counted as unread.
    @Published var openConversation: Data?
    @Published private var lastRead: [String: UInt32] = [:]

    private let db: Database
    private var table = PeerTable()
    private let location = LocationService()
    private let ble = BLETransport()
    private let server = ServerSync()
    private let uwb = UWBService()
    private let motion = MotionService()
    /// Strangers nearby, only while you've turned it on.
    let publicMode: PublicMode
    private var chatPrivateKey: Curve25519.KeyAgreement.PrivateKey
    /// Messages we couldn't open yet: a direct message can arrive before
    /// the sender's record with their chat key.
    private var unopened: [Data: Data] = [:]
    private var barometerAltitude: (meters: Double, accuracy: Double, at: Date)?
    /// Recent chat messages, sealed, to pass on over Bluetooth. Includes
    /// direct messages between others, which we carry but can't read.
    fileprivate var meshChat: [Data: MeshChat] = [:]
    fileprivate var chatAssembler = ChatAssembler()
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
        publicMode = PublicMode(db: db)
        group = db.get(TagGroup.self, "group")
        profile = db.get(Profile.self, "profile")
        memberID = db.get(Data.self, "memberID") ?? Data.random(8)
        seq = db.get(UInt32.self, "seq") ?? 0
        db.set(memberID, "memberID")
        if let raw = db.get(Data.self, "chatPrivateKey"),
           let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw) {
            chatPrivateKey = key
        } else {
            chatPrivateKey = Curve25519.KeyAgreement.PrivateKey()
            db.set(chatPrivateKey.rawRepresentation, "chatPrivateKey")
        }
        let stored = db.loadMessages()
        messages = stored.map(\.0)
        for (m, sealed) in stored where m.pending {
            if let sealed { meshChat[m.id] = MeshChat(sealed: sealed, hops: 0, at: m.date) }
        }
        lastRead = db.get([String: UInt32].self, "lastRead") ?? [:]

        if let keys = group?.keys {
            for stored in db.loadPeers() {
                guard let record = keys.open(stored.envelope) else { continue }
                _ = table.merge(record: record, envelope: stored.envelope, hops: stored.hops, via: stored.via)
            }
        }
        refresh()

        UIDevice.current.isBatteryMonitoringEnabled = true
        publicMode.currentProfile = { [weak self] in self?.profile }
        publicMode.currentLocation = { [weak self] in self?.myLocation }
        publicMode.relayOverBluetooth = { [weak self] id, payload in
            self?.rememberForMesh(id: id, sealed: payload, hops: 0, fromServer: false, isPublic: true)
        }
        ble.delegate = self
        location.onLocation = { [weak self] loc in
            guard let self else { return }
            self.myLocation = loc
            // GPS height only when the barometer has nothing recent.
            if loc.verticalAccuracy > 0,
               self.barometerAltitude.map({ Date().timeIntervalSince($0.at) > 30 }) ?? true {
                self.myAltitude = (loc.altitude, loc.verticalAccuracy)
            }
        }
        motion.onAltitude = { [weak self] meters, accuracy in
            self?.barometerAltitude = (meters, accuracy, Date())
            self?.myAltitude = (meters, accuracy)
        }
        motion.onMotion = { [weak self] m in
            self?.myMotion = m
        }
        location.onHeading = { [weak self] h in
            self?.heading = h
        }
        server.onRecords = { [weak self] envelopes in
            envelopes.forEach { self?.ingest($0, hops: 0, via: .internet) }
        }
        server.onConnected = { [weak self] on in
            self?.internetOn = on
            if on {
                self?.publishOwn()
                self?.resendPendingMessages()
            }
        }
        server.onGroupGone = { [weak self] in
            guard let self, self.group != nil else { return }
            self.group?.registered = false
            self.registerIfNeeded()
        }
        server.onChat = { [weak self] chat in
            for (id, sealed) in chat { self?.rememberForMesh(id: id, sealed: sealed, hops: 0, fromServer: true) }
            self?.receiveChat(chat)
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
        clearChat()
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
        chatPrivateKey = Curve25519.KeyAgreement.PrivateKey()
        db.set(chatPrivateKey.rawRepresentation, "chatPrivateKey")
        clearChat()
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
        motion.start()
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
        motion.stop()
        uwb.stopAll()
    }

    private func tick() {
        publicMode.tick()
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
            name: profile.name,
            altitude: myAltitude?.meters,
            altitudeAccuracy: myAltitude?.accuracy,
            floor: loc?.floor?.level,
            motion: myMotion,
            chatKey: chatPrivateKey.publicKey.rawRepresentation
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
            server.retryNow()
        }
    }

    /// The merge point for every path.
    private func ingest(_ envelope: Envelope, hops: UInt8, via: Via) {
        guard let group, envelope.memberID != memberID,
              let record = group.keys.open(envelope) else { return }
        let result = table.merge(record: record, envelope: envelope, hops: hops, via: via)
        guard result == .accepted else { return }
        db.savePeer(.init(envelope: envelope, hops: hops, via: via, receivedAt: Date()))
        if record.chatKey != nil, !unopened.isEmpty { retryUnopened() }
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

    /// Friends sorted nearest first; those without a distance last.
    func peersByDistance(now: Date = Date()) -> [Peer] {
        peers.sorted { (proximity(to: $0, now: now)?.meters ?? .infinity) < (proximity(to: $1, now: now)?.meters ?? .infinity) }
    }

    /// For the live session pill: "Ada", "42 m".
    var nearestFriend: (name: String, distance: String)? {
        guard let peer = peersByDistance().first, let p = proximity(to: peer) else { return nil }
        return (peer.record.name, (p.source == .bluetooth ? "~" : "") + Geo.format(meters: p.meters))
    }

    /// How far above (positive) or below us they are, in metres, when both
    /// heights are good enough to say.
    func heightDifference(to peer: Peer) -> Double? {
        guard let theirs = peer.record.altitude, let mine = myAltitude else { return nil }
        // GPS-only heights are too rough to talk about floors.
        let accuracy = (peer.record.altitudeAccuracy ?? 30) + mine.accuracy
        guard accuracy <= 25 else { return nil }
        return theirs - mine.meters
    }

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
        publicMode.bluetooth(rssi: rssi, from: device)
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

// MARK: - Chat

extension MeshEngine {
    /// Group chat and direct messages, through the server.
    var me: Data { memberID }

    private var chatKeys: ChatKeys? {
        guard let group else { return nil }
        return ChatKeys(groupKey: group.key, groupID: group.id, me: memberID, privateKey: chatPrivateKey)
    }

    func conversation(_ id: Data) -> [ChatMessage] {
        messages.filter { $0.conversation(me: memberID) == id }
    }

    func unreadCount(_ id: Data) -> Int {
        let since = lastRead[id.hex] ?? 0
        return messages.filter { $0.from != memberID && $0.timestamp > since && $0.conversation(me: memberID) == id }.count
    }

    var totalUnread: Int {
        messages.filter { m in
            m.from != memberID && m.timestamp > (lastRead[m.conversation(me: memberID).hex] ?? 0)
        }.count
    }

    func markRead(_ id: Data) {
        let newest = conversation(id).last?.timestamp ?? 0
        guard newest > (lastRead[id.hex] ?? 0) else { return }
        lastRead[id.hex] = newest
        db.set(lastRead, "lastRead")
    }

    /// Whether a direct message to them can be sealed yet.
    func canMessage(_ member: Data) -> Bool {
        member == ChatMessage.everyone || peer(member)?.record.chatKey != nil
    }

    func send(_ text: String, to member: Data?) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let keys = chatKeys else { return }
        let message = ChatMessage(
            id: Data.random(8), from: memberID, to: member, timestamp: UInt32(Date().timeIntervalSince1970),
            text: String(decoding: ChatMessage.truncated(text), as: UTF8.self), pending: true
        )
        let key: SymmetricKey
        if let member {
            guard let theirs = peer(member)?.record.chatKey, let k = keys.direct(with: member, theirKey: theirs) else { return }
            key = k
        } else {
            key = keys.group
        }
        guard let sealed = try? keys.seal(message, with: key) else { return }
        messages.append(message)
        db.saveMessage(message, sealed: sealed)
        server.sendChat(id: message.id, sealed: sealed)
        rememberForMesh(id: message.id, sealed: sealed, hops: 0, fromServer: false)
    }

    func resendPendingMessages() {
        for (message, sealed) in db.loadMessages() where message.pending {
            if let sealed { server.sendChat(id: message.id, sealed: sealed) }
        }
    }

    func receiveChat(_ chat: [(id: Data, sealed: Data)]) {
        guard let keys = chatKeys else { return }
        let others = table.peers.compactMapValues(\.record.chatKey)
        var changed = false
        for (id, sealed) in chat {
            if let i = messages.firstIndex(where: { $0.id == id }) {
                // Our own message came back: delivered.
                if messages[i].pending {
                    messages[i].pending = false
                    messages[i].sentNearby = false
                    db.markSent(id)
                    changed = true
                }
                continue
            }
            guard let message = keys.open(id: id, sealed: sealed, chatKeys: others) else {
                if unopened.count < 200 { unopened[id] = sealed }
                continue
            }
            unopened[id] = nil
            var m = message
            m.pending = false
            messages.append(m)
            db.saveMessage(m, sealed: nil)
            if m.from != memberID, m.conversation(me: memberID) == openConversation {
                markRead(m.conversation(me: memberID))
            }
            changed = true
        }
        if changed {
            messages.sort { ($0.timestamp, $0.id.hex) < ($1.timestamp, $1.id.hex) }
        }
    }

    fileprivate func retryUnopened() {
        let pending = unopened.map { (id: $0.key, sealed: $0.value) }
        receiveChat(pending)
    }

    fileprivate func clearChat() {
        messages = []
        unopened = [:]
        meshChat = [:]
        chatAssembler = ChatAssembler()
        lastRead = [:]
        openConversation = nil
        db.clearMessages()
        db.set(lastRead, "lastRead")
    }
}

// MARK: - Chat over Bluetooth

/// A sealed chat message we can pass on to nearby phones.
struct MeshChat {
    static let maxAge: TimeInterval = 6 * 3600
    static let maxKept = 150
    /// Per sync with one phone, to keep the connection short.
    static let maxPerSync = 20

    var sealed: Data
    var hops: UInt8
    var at: Date
    var fromServer = false
    /// A public-mode DM rather than group chat.
    var isPublic = false
    /// Phones that gave it to us or already have it from us.
    var known: Set<UUID> = []
}

extension MeshEngine {
    fileprivate func rememberForMesh(id: Data, sealed: Data, hops: UInt8, fromServer: Bool,
                                     from device: UUID? = nil, isPublic: Bool = false) {
        var entry = meshChat[id] ?? MeshChat(sealed: sealed, hops: hops, at: Date(), isPublic: isPublic)
        entry.hops = min(entry.hops, hops)
        entry.fromServer = entry.fromServer || fromServer
        if let device { entry.known.insert(device) }
        meshChat[id] = entry

        if meshChat.count > MeshChat.maxKept {
            let cutoff = Date().addingTimeInterval(-MeshChat.maxAge)
            meshChat = meshChat.filter { $0.value.at > cutoff }
            if meshChat.count > MeshChat.maxKept {
                let keep = meshChat.sorted { $0.value.at > $1.value.at }.prefix(MeshChat.maxKept)
                meshChat = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
            }
        }
    }

    func bleChatFrames(for device: UUID, maxLength: Int) -> [Data] {
        guard let group else { return [] }
        let cutoff = Date().addingTimeInterval(-MeshChat.maxAge)
        let publicOn = publicMode.on
        let due = meshChat
            .filter { $0.value.hops < Frame.maxHops && $0.value.at > cutoff && !$0.value.known.contains(device) }
            .filter { !$0.value.isPublic || publicOn }
            .sorted { $0.value.at > $1.value.at }
            .prefix(MeshChat.maxPerSync)

        var out: [Data] = []
        for (id, entry) in due {
            let frames = ChatFrame.split(id: id, sealed: entry.sealed, hops: entry.hops + 1,
                                         groupTag: entry.isPublic ? PublicCardFrame.tag : group.keys.tag,
                                         maxLength: maxLength)
            guard !frames.isEmpty else { continue }
            out += frames.map(\.bytes)
            meshChat[id]?.known.insert(device)
            if entry.isPublic {
                publicMode.markNearby(id)
                continue
            }
            // Our own message, still waiting for the server: say it got out.
            if let i = messages.firstIndex(where: { $0.id == id }), messages[i].pending, !messages[i].sentNearby {
                messages[i].sentNearby = true
                db.markNearby(id)
            }
        }
        return out
    }

    func ble(receivedChat frame: ChatFrame, from device: UUID) {
        if frame.groupTag == PublicCardFrame.tag {
            guard publicMode.on, frame.hops <= Frame.maxHops,
                  let (id, payload, hops) = chatAssembler.add(frame) else { return }
            let known = meshChat[id] != nil
            rememberForMesh(id: id, sealed: payload, hops: hops, fromServer: false, from: device, isPublic: true)
            if !known { publicMode.receive(id: id, payload: payload, fromServer: false) }
            return
        }
        guard let group, frame.groupTag == group.keys.tag, frame.hops <= Frame.maxHops,
              let (id, sealed, hops) = chatAssembler.add(frame) else { return }
        let known = meshChat[id] != nil
        rememberForMesh(id: id, sealed: sealed, hops: hops, fromServer: false, from: device)
        guard !known else { return }
        receiveChat([(id, sealed)])
        // Bridge: whatever we hear nearby goes up to the server too. It
        // drops duplicates, so this is safe even if it already has it.
        server.sendChat(id: id, sealed: sealed)
    }
}

// MARK: - Public mode over Bluetooth

extension MeshEngine {
    func blePublicCard() -> Data? {
        publicMode.card.map(PublicCardFrame.bytes)
    }

    func ble(receivedPublicCard card: PublicCard, from device: UUID) {
        publicMode.heard(card, device: device, rssi: nil)
    }
}
