import CoreLocation
import CryptoKit
import Foundation

/// Public mode: off unless you turn it on. While on, Rainbow Tag users
/// outside your group who are also in public mode can see your card
/// (name, avatar, bio, position to about 100 m) when they're near you, over
/// Bluetooth or through the server, and send you encrypted messages.
/// Turning it off says goodbye to the server and stops everything at once.
final class PublicMode: ObservableObject {
    @Published private(set) var on = false
    @Published private(set) var bio = ""
    /// People we can see, nearest first.
    @Published private(set) var people: [PublicPerson] = []
    @Published private(set) var messages: [ChatMessage] = []
    @Published private(set) var contacts: [String: PublicContact] = [:]
    @Published var openConversation: Data?
    @Published private(set) var serverConnected = false
    @Published private var lastRead: [String: UInt32] = [:]

    /// Sends a public DM over Bluetooth too (set by the engine).
    var relayOverBluetooth: ((Data, Data) -> Void)?
    /// Our name, avatar and position, from the engine.
    var currentProfile: (() -> Profile?)?
    var currentLocation: (() -> CLLocation?)?

    private let db: Database
    private let sync = PublicSync()
    private var keys: PublicKeys
    private var table: [Data: PublicPerson] = [:]
    private var deviceToPerson: [UUID: Data] = [:]
    private var lastAnnounce = Date.distantPast
    private var lastCard: PublicCard?

    var myID: Data { keys.id }

    init(db: Database) {
        self.db = db
        if let raw = db.get(Data.self, "publicPrivateKey"),
           let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw) {
            keys = PublicKeys(privateKey: key)
        } else {
            let key = Curve25519.KeyAgreement.PrivateKey()
            db.set(key.rawRepresentation, "publicPrivateKey")
            keys = PublicKeys(privateKey: key)
        }
        bio = db.get(String.self, "publicBio") ?? ""
        contacts = db.get([String: PublicContact].self, "publicContacts") ?? [:]
        lastRead = db.get([String: UInt32].self, "publicLastRead") ?? [:]
        messages = db.loadMessages(from: .publicMode).map(\.0)

        sync.onCards = { [weak self] cards in
            cards.forEach { self?.heard($0, device: nil, rssi: nil) }
        }
        sync.onDMs = { [weak self] dms in
            dms.forEach { self?.receive(id: $0.id, payload: $0.payload, fromServer: true) }
        }
        sync.onConnected = { [weak self] connected in
            self?.serverConnected = connected
        }

        if db.get(Bool.self, "publicOn") == true { setOn(true) }
    }

    // MARK: Switching

    func setOn(_ value: Bool) {
        guard value != on else { return }
        on = value
        db.set(value, "publicOn")
        if value {
            sync.start()
            announce(force: true)
            // Resend anything that didn't go out last time.
            for (m, payload) in db.loadMessages(from: .publicMode) where m.pending {
                if let payload, let to = m.to { sync.sendDM(to: to, id: m.id, payload: payload) }
            }
        } else {
            sync.stop()
            table.removeAll()
            deviceToPerson.removeAll()
            people = []
            lastCard = nil
        }
    }

    func setBio(_ text: String) {
        bio = String(decoding: PublicCard.truncatedBio(text), as: UTF8.self)
        db.set(bio, "publicBio")
        announce(force: true)
    }

    /// A fresh public identity: strangers can no longer link you to before.
    func resetIdentity() {
        let key = Curve25519.KeyAgreement.PrivateKey()
        db.set(key.rawRepresentation, "publicPrivateKey")
        keys = PublicKeys(privateKey: key)
        if on {
            sync.stop()
            sync.start()
            announce(force: true)
        }
    }

    // MARK: Our card

    var card: PublicCard? {
        guard on, let profile = currentProfile?() else { return nil }
        let loc = currentLocation?()
        return PublicCard(
            publicKey: keys.publicKey,
            timestamp: UInt32(Date().timeIntervalSince1970),
            latitude: loc.map { PublicCard.coarse($0.coordinate.latitude) },
            longitude: loc.map { PublicCard.coarse($0.coordinate.longitude) },
            avatar: profile.avatar, name: profile.name, bio: bio
        )
    }

    /// Called every few seconds by the engine.
    func tick() {
        guard on else { return }
        announce(force: false)
        prune()
    }

    private func announce(force: Bool) {
        guard on, let card, let loc = currentLocation?() else { return }
        var compare = card
        compare.timestamp = lastCard?.timestamp ?? 0
        let changed = compare != lastCard
        guard force || changed || Date().timeIntervalSince(lastAnnounce) >= 30 else { return }
        lastAnnounce = Date()
        lastCard = card
        sync.announce(card: card, latitude: loc.coordinate.latitude, longitude: loc.coordinate.longitude)
    }

    // MARK: People

    func heard(_ card: PublicCard, device: UUID?, rssi: Int?) {
        guard on, card.publicKey != keys.publicKey,
              Date().timeIntervalSince(card.date) < PublicCard.maxAge else { return }
        var person = table[card.publicID] ?? PublicPerson(card: card, seenAt: Date(), viaBluetooth: false)
        if card.timestamp >= person.card.timestamp { person.card = card }
        person.seenAt = Date()
        if let device {
            person.viaBluetooth = true
            deviceToPerson[device] = card.publicID
        }
        if let rssi {
            person.rssi = rssi
            person.rssiAt = Date()
        }
        table[card.publicID] = person
        if contacts[card.publicID.hex] != nil { remember(card) }
        publish()
    }

    func bluetooth(rssi: Int, from device: UUID) {
        guard on, let id = deviceToPerson[device], var person = table[id] else { return }
        person.rssi = rssi
        person.rssiAt = Date()
        person.seenAt = Date()
        table[id] = person
    }

    private func prune() {
        table = table.filter { Date().timeIntervalSince($0.value.seenAt) < PublicCard.maxAge }
        publish() // distances change as we move
    }

    private func publish() {
        people = table.values.sorted { (distance(to: $0) ?? .infinity) < (distance(to: $1) ?? .infinity) }
    }

    /// Metres, from their rounded position, or a Bluetooth estimate.
    func distance(to p: PublicPerson) -> Double? {
        if let at = p.rssiAt, let rssi = p.rssi, Date().timeIntervalSince(at) < 20 {
            return Geo.distance(rssi: rssi)
        }
        if let lat = p.card.latitude, let lon = p.card.longitude, let me = currentLocation?() {
            return Geo.distance(from: me.coordinate, to: CLLocationCoordinate2D(latitude: lat, longitude: lon))
        }
        return nil
    }

    func person(_ id: Data) -> PublicPerson? { table[id] }

    /// A name and avatar for anyone we've seen or talked to.
    func display(_ id: Data) -> (name: String, avatar: Int) {
        if let p = table[id] { return (p.card.name, p.card.avatar) }
        if let c = contacts[id.hex] { return (c.name, c.avatar) }
        return ("Someone", 0)
    }

    private func remember(_ card: PublicCard) {
        let contact = PublicContact(key: card.publicKey, name: card.name, avatar: card.avatar)
        guard contacts[card.publicID.hex] != contact else { return }
        contacts[card.publicID.hex] = contact
        db.set(contacts, "publicContacts")
    }

    // MARK: Messages

    /// Conversations, newest first.
    var conversations: [Data] {
        var seen: [Data] = []
        for m in messages.reversed() {
            let other = m.from == myID ? (m.to ?? Data()) : m.from
            if !seen.contains(other) { seen.append(other) }
        }
        return seen
    }

    func conversation(_ id: Data) -> [ChatMessage] {
        messages.filter { $0.from == id || $0.to == id }
    }

    func unreadCount(_ id: Data) -> Int {
        let since = lastRead[id.hex] ?? 0
        return messages.filter { $0.from == id && $0.timestamp > since }.count
    }

    var totalUnread: Int { conversations.reduce(0) { $0 + unreadCount($1) } }

    func markRead(_ id: Data) {
        let newest = conversation(id).last?.timestamp ?? 0
        guard newest > (lastRead[id.hex] ?? 0) else { return }
        lastRead[id.hex] = newest
        db.set(lastRead, "publicLastRead")
    }

    func canMessage(_ id: Data) -> Bool {
        on && (table[id]?.card.publicKey ?? contacts[id.hex]?.key) != nil
    }

    func send(_ text: String, to id: Data) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard on, !text.isEmpty, let theirKey = table[id]?.card.publicKey ?? contacts[id.hex]?.key else { return }
        let m = ChatMessage(id: Data.random(8), from: myID, to: id, timestamp: UInt32(Date().timeIntervalSince1970),
                            text: String(decoding: ChatMessage.truncated(text), as: UTF8.self), pending: true)
        guard let payload = keys.seal(m, to: theirKey) else { return }
        if let card = table[id]?.card { remember(card) }
        messages.append(m)
        db.saveMessage(m, sealed: payload, in: .publicMode)
        sync.sendDM(to: id, id: m.id, payload: payload)
        relayOverBluetooth?(m.id, payload)
    }

    /// A public DM from the server or Bluetooth.
    func receive(id: Data, payload: Data, fromServer: Bool) {
        if let i = messages.firstIndex(where: { $0.id == id }) {
            // Our own, echoed by the server: delivered.
            if fromServer, messages[i].pending {
                messages[i].pending = false
                messages[i].sentNearby = false
                db.markSent(id, in: .publicMode)
            }
            return
        }
        guard on, let (message, senderKey) = keys.open(id: id, payload: payload) else { return }
        var m = message
        m.pending = false
        messages.append(m)
        messages.sort { ($0.timestamp, $0.id.hex) < ($1.timestamp, $1.id.hex) }
        db.saveMessage(m, sealed: nil, in: .publicMode)
        if let card = table[m.from]?.card {
            remember(card)
        } else if contacts[m.from.hex] == nil {
            contacts[m.from.hex] = PublicContact(key: senderKey, name: "Someone", avatar: 0)
            db.set(contacts, "publicContacts")
        }
        if openConversation == m.from { markRead(m.from) }
    }

    /// Our own message got handed to a phone nearby.
    func markNearby(_ id: Data) {
        guard let i = messages.firstIndex(where: { $0.id == id }), messages[i].pending, !messages[i].sentNearby else { return }
        messages[i].sentNearby = true
        db.markNearby(id, in: .publicMode)
    }
}
