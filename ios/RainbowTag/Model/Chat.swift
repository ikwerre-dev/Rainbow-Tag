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
