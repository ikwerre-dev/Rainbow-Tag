import CryptoKit
import Foundation

/// One chat message, to the whole group (`to == nil`) or to one member.
/// See docs/protocol.md for the byte layout.
struct ChatMessage: Identifiable, Equatable {
    static let version: UInt8 = 1
    static let maxTextBytes = 600
    static let everyone = Data(count: 8)

    var id: Data          // 8 random bytes
    var from: Data        // memberID
    var to: Data?         // memberID, nil = everyone
    var timestamp: UInt32
    var text: String
    /// Ours and not yet echoed back by the server.
    var pending = false
    /// Ours, not on the server yet, but handed to a phone nearby over
    /// Bluetooth.
    var sentNearby = false

    var date: Date { Date(timeIntervalSince1970: TimeInterval(timestamp)) }

    /// Which conversation it belongs to, seen from `me`: the other member
    /// for a direct message, `everyone` for the group.
    func conversation(me: Data) -> Data {
        guard let to else { return Self.everyone }
        return from == me ? to : from
    }

    func encoded() -> Data {
        var d = Data([Self.version])
        d.append(id)
        d.append(from)
        d.append(to ?? Self.everyone)
        d.appendLE(timestamp)
        d.append(1) // kind: text
        let text = Self.truncated(text)
        d.appendLE(UInt16(text.count))
        d.append(text)
        return d
    }

    static func decode(_ data: Data) -> ChatMessage? {
        var r = ByteReader(data)
        guard r.read(UInt8.self) == version,
              let id = r.readBytes(8),
              let from = r.readBytes(8),
              let to = r.readBytes(8),
              let timestamp = r.read(UInt32.self),
              r.read(UInt8.self) == 1,
              let length = r.read(UInt16.self),
              Int(length) <= maxTextBytes,
              let text = r.readBytes(Int(length))
        else { return nil }
        return ChatMessage(id: id, from: from, to: to == everyone ? nil : to, timestamp: timestamp,
                           text: String(decoding: text, as: UTF8.self))
    }

    /// UTF-8, cut at a character boundary to fit.
    static func truncated(_ text: String) -> Data {
        var out = Data()
        for ch in text {
            let bytes = Data(String(ch).utf8)
            if out.count + bytes.count > maxTextBytes { break }
            out.append(bytes)
        }
        return out
    }
}

/// The keys that seal chat messages.
struct ChatKeys {
    let groupID: String
    let me: Data
    let group: SymmetricKey
    let privateKey: Curve25519.KeyAgreement.PrivateKey

    init(groupKey: Data, groupID: String, me: Data, privateKey: Curve25519.KeyAgreement.PrivateKey) {
        self.groupID = groupID
        self.me = me
        self.privateKey = privateKey
        group = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: groupKey),
            salt: Data(),
            info: Data("rainbowtag-chat-v1".utf8),
            outputByteCount: 32
        )
    }

    var publicKey: Data { privateKey.publicKey.rawRepresentation }

    /// The key only `me` and `member` can derive.
    func direct(with member: Data, theirKey: Data) -> SymmetricKey? {
        guard let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirKey),
              let shared = try? privateKey.sharedSecretFromKeyAgreement(with: theirs) else { return nil }
        let (low, high) = me.lexicographicallyPrecedes(member) ? (me, member) : (member, me)
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(groupID.utf8),
            sharedInfo: Data("rainbowtag-dm-v1".utf8) + low + high,
            outputByteCount: 32
        )
    }

    func seal(_ message: ChatMessage, with key: SymmetricKey) throws -> Data {
        try ChaChaPoly.seal(message.encoded(), using: key, authenticating: message.id).combined
    }

    /// Opens a message with the group key or, failing that, the direct key
    /// of any member who published one. `chatKeys` maps memberID → key.
    func open(id: Data, sealed: Data, chatKeys: [Data: Data]) -> ChatMessage? {
        guard let box = try? ChaChaPoly.SealedBox(combined: sealed) else { return nil }
        var candidates: [(SymmetricKey, Data?)] = [(group, nil)]
        for (member, key) in chatKeys {
            if let k = direct(with: member, theirKey: key) { candidates.append((k, member)) }
        }
        for (key, member) in candidates {
            guard let plain = try? ChaChaPoly.open(box, using: key, authenticating: id),
                  let message = ChatMessage.decode(plain), message.id == id else { continue }
            if let member {
                // A direct key must carry a direct message between us two.
                guard message.to != nil, Set([message.from, message.to!]) == Set([me, member]) else { return nil }
            } else if message.to != nil {
                // Direct messages are never sealed with the group key.
                return nil
            }
            return message
        }
        return nil
    }
}

/// A chat message, or one part of it, on the Bluetooth Records
/// characteristic. Messages are split because a notification only carries
/// about 180 bytes between iPhones, and a message can be ~650.
///
/// `0xF2 ‖ hops ‖ groupTag (4) ‖ messageID (8) ‖ part ‖ parts ‖ data`
struct ChatFrame: Equatable {
    static let magic: UInt8 = 0xF2
    static let headerSize = 1 + 1 + 4 + 8 + 1 + 1
    static let maxParts = 16
    static let maxSealed = 1024

    var hops: UInt8
    var groupTag: Data
    var messageID: Data
    var part: UInt8
    var parts: UInt8
    var data: Data

    var bytes: Data {
        var d = Data([Self.magic, hops])
        d.append(groupTag)
        d.append(messageID)
        d.append(part)
        d.append(parts)
        d.append(data)
        return d
    }

    init(hops: UInt8, groupTag: Data, messageID: Data, part: UInt8, parts: UInt8, data: Data) {
        self.hops = hops
        self.groupTag = groupTag
        self.messageID = messageID
        self.part = part
        self.parts = parts
        self.data = data
    }

    init?(bytes: Data) {
        var r = ByteReader(bytes)
        guard r.read(UInt8.self) == Self.magic,
              let hops = r.read(UInt8.self),
              let tag = r.readBytes(4),
              let id = r.readBytes(8),
              let part = r.read(UInt8.self),
              let parts = r.read(UInt8.self),
              parts >= 1, Int(parts) <= Self.maxParts, part < parts,
              r.remaining > 0
        else { return nil }
        self.init(hops: hops, groupTag: tag, messageID: id, part: part, parts: parts, data: r.readRest())
    }

    /// Splits a sealed message into frames of at most `maxLength` bytes.
    /// Empty if it can't fit in `maxParts`.
    static func split(id: Data, sealed: Data, hops: UInt8, groupTag: Data, maxLength: Int) -> [ChatFrame] {
        let room = maxLength - headerSize
        guard room > 0, !sealed.isEmpty, sealed.count <= maxSealed else { return [] }
        let count = (sealed.count + room - 1) / room
        guard count <= maxParts else { return [] }
        return (0..<count).map { i in
            let start = sealed.startIndex + i * room
            let chunk = sealed[start..<min(start + room, sealed.endIndex)]
            return ChatFrame(hops: hops, groupTag: groupTag, messageID: id,
                             part: UInt8(i), parts: UInt8(count), data: Data(chunk))
        }
    }
}

/// Puts split chat frames back together. Parts can arrive in any order
/// and over more than one sync; unfinished messages are dropped after a
/// couple of minutes.
struct ChatAssembler {
    static let timeout: TimeInterval = 120

    private struct Partial {
        var parts: [UInt8: Data]
        var count: UInt8
        var hops: UInt8
        var started: Date
    }
    private var partials: [Data: Partial] = [:]

    /// The whole message once its last part is in.
    mutating func add(_ f: ChatFrame, now: Date = Date()) -> (id: Data, sealed: Data, hops: UInt8)? {
        partials = partials.filter { now.timeIntervalSince($0.value.started) < Self.timeout }
        if f.parts == 1 { return (f.messageID, f.data, f.hops) }

        var p = partials[f.messageID] ?? Partial(parts: [:], count: f.parts, hops: f.hops, started: now)
        guard p.count == f.parts else {
            partials[f.messageID] = nil // inconsistent; start over next time
            return nil
        }
        p.parts[f.part] = f.data
        p.hops = min(p.hops, f.hops)
        guard p.parts.count == Int(p.count) else {
            partials[f.messageID] = p
            return nil
        }
        partials[f.messageID] = nil
        let sealed = (0..<p.count).reduce(into: Data()) { $0.append(p.parts[$1]!) }
        guard sealed.count <= ChatFrame.maxSealed else { return nil }
        return (f.messageID, sealed, p.hops)
    }
}
