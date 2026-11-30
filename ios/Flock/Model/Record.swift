import Foundation

/// One member's latest state. See docs/protocol.md for the byte layout.
struct MemberRecord: Equatable {
    static let version: UInt8 = 1
    static let maxNameBytes = 20

    var memberID: Data
    var seq: UInt32
    var timestamp: UInt32
    var latitude: Double?
    var longitude: Double?
    var accuracy: Double
    var battery: Int?
    var avatar: Int
    var name: String

    var date: Date { Date(timeIntervalSince1970: TimeInterval(timestamp)) }

    var hasPosition: Bool { latitude != nil && longitude != nil }

    func encoded() -> Data {
        var d = Data()
        d.append(Self.version)
        d.append(memberID)
        d.appendLE(seq)
        d.appendLE(timestamp)
        if let lat = latitude, let lon = longitude {
            d.appendLE(UInt32(bitPattern: Int32((lat * 1e7).rounded())))
            d.appendLE(UInt32(bitPattern: Int32((lon * 1e7).rounded())))
        } else {
            d.appendLE(UInt32(bitPattern: Int32.min))
            d.appendLE(UInt32(0))
        }
        d.appendLE(UInt16(min(max(accuracy, 0), 65535)))
        d.append(UInt8(battery.map { min(max($0, 0), 100) } ?? 255))
        d.append(UInt8(clamping: avatar))
        let nameBytes = Self.truncatedName(name)
        d.append(UInt8(nameBytes.count))
        d.append(nameBytes)
        return d
    }

    static func decode(_ data: Data) -> MemberRecord? {
        var r = ByteReader(data)
        guard r.read(UInt8.self) == version,
              let member = r.readBytes(8),
              let seq = r.read(UInt32.self),
              let timestamp = r.read(UInt32.self),
              let latRaw = r.read(UInt32.self),
              let lonRaw = r.read(UInt32.self),
              let accuracy = r.read(UInt16.self),
              let battery = r.read(UInt8.self),
              let avatar = r.read(UInt8.self),
              let nameLength = r.read(UInt8.self),
              Int(nameLength) <= maxNameBytes,
              let nameBytes = r.readBytes(Int(nameLength))
        else { return nil }

        let lat = Int32(bitPattern: latRaw)
        let lon = Int32(bitPattern: lonRaw)
        let hasFix = lat != Int32.min
        return MemberRecord(
            memberID: member,
            seq: seq,
            timestamp: timestamp,
            latitude: hasFix ? Double(lat) / 1e7 : nil,
            longitude: hasFix ? Double(lon) / 1e7 : nil,
            accuracy: Double(accuracy),
            battery: battery == 255 ? nil : Int(battery),
            avatar: Int(avatar),
            name: String(decoding: nameBytes, as: UTF8.self)
        )
    }

    /// The name as UTF-8, cut at a character boundary to fit the limit.
    static func truncatedName(_ name: String) -> Data {
        var out = Data()
        for ch in name {
            let bytes = Data(String(ch).utf8)
            if out.count + bytes.count > maxNameBytes { break }
            out.append(bytes)
        }
        return out
    }
}

/// A sealed record as it travels and as the server stores it.
struct Envelope: Equatable {
    static let minSealed = 12 + 16

    var memberID: Data
    var seq: UInt32
    var sealed: Data

    var bytes: Data {
        var d = memberID
        d.appendLE(seq)
        d.append(sealed)
        return d
    }

    init(memberID: Data, seq: UInt32, sealed: Data) {
        self.memberID = memberID
        self.seq = seq
        self.sealed = sealed
    }

    init?(bytes: Data) {
        var r = ByteReader(bytes)
        guard let member = r.readBytes(8), let seq = r.read(UInt32.self), r.remaining >= Self.minSealed else {
            return nil
        }
        self.init(memberID: member, seq: seq, sealed: r.readRest())
    }

    /// Additional authenticated data: binds the clear memberID and seq.
    static func aad(memberID: Data, seq: UInt32) -> Data {
        var d = memberID
        d.appendLE(seq)
        return d
    }
}

/// A record on the Bluetooth Records characteristic.
struct Frame: Equatable {
    static let magic: UInt8 = 0xF1
    static let maxHops: UInt8 = 8

    var isOwn: Bool
    var hops: UInt8
    var groupTag: Data
    var envelope: Envelope

    var bytes: Data {
        var d = Data([Self.magic, isOwn ? 1 : 0, hops])
        d.append(groupTag)
        d.append(envelope.bytes)
        return d
    }

    init(isOwn: Bool, hops: UInt8, groupTag: Data, envelope: Envelope) {
        self.isOwn = isOwn
        self.hops = hops
        self.groupTag = groupTag
        self.envelope = envelope
    }

    init?(bytes: Data) {
        var r = ByteReader(bytes)
        guard r.read(UInt8.self) == Self.magic,
              let flags = r.read(UInt8.self),
              let hops = r.read(UInt8.self),
              let tag = r.readBytes(4),
              let envelope = Envelope(bytes: r.readRest())
        else { return nil }
        self.init(isOwn: flags & 1 == 1, hops: hops, groupTag: tag, envelope: envelope)
    }
}
