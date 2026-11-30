import CryptoKit
import Foundation

/// What strangers see in public mode. See "Public mode" in docs/protocol.md.
struct PublicCard: Equatable {
    static let version: UInt8 = 1
    static let maxBioBytes = 60
    static let maxAge: TimeInterval = 180

    var publicKey: Data      // X25519, 32 bytes
    var timestamp: UInt32
    var latitude: Double?    // rounded to 0.001°
    var longitude: Double?
    var avatar: Int
    var name: String
    var bio: String

    var publicID: Data { PublicKeys.id(of: publicKey) }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(timestamp)) }

    /// About 100 m, so a card never gives away exactly where someone is.
    static func coarse(_ degrees: Double) -> Double { (degrees * 1000).rounded() / 1000 }

    func encoded() -> Data {
        var d = Data([Self.version])
        d.append(publicKey)
        d.appendLE(timestamp)
        if let lat = latitude, let lon = longitude {
            d.appendLE(UInt32(bitPattern: Int32((Self.coarse(lat) * 1e7).rounded())))
            d.appendLE(UInt32(bitPattern: Int32((Self.coarse(lon) * 1e7).rounded())))
        } else {
            d.appendLE(UInt32(bitPattern: Int32.min))
            d.appendLE(UInt32(0))
        }
        d.append(UInt8(clamping: avatar))
        let name = MemberRecord.truncatedName(name)
        d.append(UInt8(name.count))
        d.append(name)
        let bio = Self.truncatedBio(bio)
        d.append(UInt8(bio.count))
        d.append(bio)
        return d
    }

    static func decode(_ data: Data) -> PublicCard? {
        var r = ByteReader(data)
        guard r.read(UInt8.self) == version,
              let key = r.readBytes(32),
              let ts = r.read(UInt32.self),
              let latRaw = r.read(UInt32.self),
              let lonRaw = r.read(UInt32.self),
              let avatar = r.read(UInt8.self),
              let nameLength = r.read(UInt8.self), Int(nameLength) <= MemberRecord.maxNameBytes,
              let name = r.readBytes(Int(nameLength)),
              let bioLength = r.read(UInt8.self), Int(bioLength) <= maxBioBytes,
              let bio = r.readBytes(Int(bioLength))
        else { return nil }
        let lat = Int32(bitPattern: latRaw), lon = Int32(bitPattern: lonRaw)
        let fix = lat != Int32.min
        return PublicCard(
            publicKey: key, timestamp: ts,
            latitude: fix ? Double(lat) / 1e7 : nil, longitude: fix ? Double(lon) / 1e7 : nil,
            avatar: Int(avatar),
            name: String(decoding: name, as: UTF8.self), bio: String(decoding: bio, as: UTF8.self)
        )
    }

    static func truncatedBio(_ text: String) -> Data {
        var out = Data()
        for ch in text {
            let bytes = Data(String(ch).utf8)
            if out.count + bytes.count > maxBioBytes { break }
            out.append(bytes)
        }
        return out
    }
}

/// `0xF3 ‖ card` on the Bluetooth Records characteristic. Never relayed.
enum PublicCardFrame {
    static let magic: UInt8 = 0xF3
    /// Public DMs ride chat frames with this group tag.
    static let tag = Data(count: 4)

    static func bytes(_ card: PublicCard) -> Data { Data([magic]) + card.encoded() }

    static func card(from bytes: Data) -> PublicCard? {
        guard bytes.first == magic else { return nil }
        return PublicCard.decode(bytes.dropFirst())
    }
}

/// Keys for public direct messages.
struct PublicKeys {
    let privateKey: Curve25519.KeyAgreement.PrivateKey

    var publicKey: Data { privateKey.publicKey.rawRepresentation }
    var id: Data { Self.id(of: publicKey) }

    static func id(of key: Data) -> Data { Data(SHA256.hash(data: key).prefix(8)) }

    func key(with theirKey: Data) -> SymmetricKey? {
        guard let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirKey),
              let shared = try? privateKey.sharedSecretFromKeyAgreement(with: theirs) else { return nil }
        let me = id, them = Self.id(of: theirKey)
        let (low, high) = me.lexicographicallyPrecedes(them) ? (me, them) : (them, me)
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("rainbowtag-public".utf8),
            sharedInfo: Data("rainbowtag-public-dm-v1".utf8) + low + high,
            outputByteCount: 32
        )
    }

    /// `my public key ‖ sealed`, so they can open it without my card.
    func seal(_ message: ChatMessage, to theirKey: Data) -> Data? {
        guard let key = key(with: theirKey),
              let sealed = try? ChaChaPoly.seal(message.encoded(), using: key, authenticating: message.id).combined
        else { return nil }
        return publicKey + sealed
    }

    /// Opens a public DM sent to us. (Our own, echoed back by the server,
    /// the caller recognises by its message ID.)
    func open(id: Data, payload: Data) -> (message: ChatMessage, senderKey: Data)? {
        guard payload.count >= 32 + 28 else { return nil }
        let senderKey = Data(payload.prefix(32))
        guard senderKey != publicKey,
              let box = try? ChaChaPoly.SealedBox(combined: Data(payload.dropFirst(32))),
              let key = key(with: senderKey),
              let plain = try? ChaChaPoly.open(box, using: key, authenticating: id),
              let m = ChatMessage.decode(plain), m.id == id,
              m.from == Self.id(of: senderKey), m.to == self.id
        else { return nil }
        return (m, senderKey)
    }
}

/// Someone in public mode that we can see.
struct PublicPerson: Identifiable, Equatable {
    var card: PublicCard
    var seenAt: Date
    var viaBluetooth: Bool
    var rssi: Int?
    var rssiAt: Date?

    var id: Data { card.publicID }
}

/// Someone we've talked to in public mode, remembered after they leave.
struct PublicContact: Codable, Equatable {
    var key: Data
    var name: String
    var avatar: Int
}

/// Geohash cells, so the server only learns roughly where you are (a
/// precision-5 cell is about 5 km across).
enum Geohash {
    private static let alphabet = Array("0123456789bcdefghjkmnpqrstuvwxyz")

    static func encode(latitude: Double, longitude: Double, precision: Int = 5) -> String {
        var lat = (-90.0, 90.0), lon = (-180.0, 180.0)
        var out = "", bit = 0, ch = 0, even = true
        while out.count < precision {
            if even {
                let mid = (lon.0 + lon.1) / 2
                if longitude >= mid { ch |= 1 << (4 - bit); lon.0 = mid } else { lon.1 = mid }
            } else {
                let mid = (lat.0 + lat.1) / 2
                if latitude >= mid { ch |= 1 << (4 - bit); lat.0 = mid } else { lat.1 = mid }
            }
            even.toggle()
            if bit < 4 { bit += 1 } else { out.append(alphabet[ch]); bit = 0; ch = 0 }
        }
        return out
    }

    /// Your cell and the eight around it.
    static func neighbourhood(latitude: Double, longitude: Double, precision: Int = 5) -> [String] {
        let bits = precision * 5
        let height = 180 / pow(2, Double(bits / 2))
        let width = 360 / pow(2, Double((bits + 1) / 2))
        var cells: [String] = []
        for dy in [-1.0, 0, 1] {
            for dx in [-1.0, 0, 1] {
                let lat = max(-89.999, min(89.999, latitude + dy * height))
                var lon = longitude + dx * width
                if lon > 180 { lon -= 360 }
                if lon < -180 { lon += 360 }
                let cell = encode(latitude: lat, longitude: lon, precision: precision)
                if !cells.contains(cell) { cells.append(cell) }
            }
        }
        // Own cell first.
        let own = encode(latitude: latitude, longitude: longitude, precision: precision)
        return [own] + cells.filter { $0 != own }
    }
}
