import CryptoKit
import XCTest
@testable import RainbowTag

final class RecordTests: XCTestCase {
    let member = Data([1, 2, 3, 4, 5, 6, 7, 8])

    func record(seq: UInt32 = 42, name: String = "Sam", at date: Date = Date()) -> MemberRecord {
        MemberRecord(
            memberID: member, seq: seq, timestamp: UInt32(date.timeIntervalSince1970),
            latitude: 6.4550575, longitude: 3.3941795, accuracy: 4.5,
            battery: 81, avatar: 3, name: name
        )
    }

    func testRecordRoundTrip() throws {
        let r = record()
        let decoded = try XCTUnwrap(MemberRecord.decode(r.encoded()))
        XCTAssertEqual(decoded.memberID, r.memberID)
        XCTAssertEqual(decoded.seq, 42)
        XCTAssertEqual(decoded.latitude!, 6.4550575, accuracy: 1e-7)
        XCTAssertEqual(decoded.longitude!, 3.3941795, accuracy: 1e-7)
        XCTAssertEqual(decoded.accuracy, 4) // whole metres
        XCTAssertEqual(decoded.battery, 81)
        XCTAssertEqual(decoded.avatar, 3)
        XCTAssertEqual(decoded.name, "Sam")
    }

    func testRecordWithoutPosition() throws {
        var r = record()
        r.latitude = nil
        r.longitude = nil
        r.battery = nil
        let decoded = try XCTUnwrap(MemberRecord.decode(r.encoded()))
        XCTAssertNil(decoded.latitude)
        XCTAssertNil(decoded.battery)
    }

    func testLongNameIsCutAtCharacterBoundary() throws {
        let r = record(name: "Chukwuemeka 🦊🦊🦊🦊")
        let decoded = try XCTUnwrap(MemberRecord.decode(r.encoded()))
        XCTAssertLessThanOrEqual(decoded.name.utf8.count, MemberRecord.maxNameBytes)
        XCTAssertEqual(decoded.name, "Chukwuemeka 🦊🦊")
    }

    func testSealAndOpen() throws {
        let keys = GroupKeys(raw: Data.random(32))
        let envelope = try keys.seal(record())
        XCTAssertEqual(envelope.memberID, member)
        XCTAssertEqual(try XCTUnwrap(keys.open(envelope)).name, "Sam")

        let parsed = try XCTUnwrap(Envelope(bytes: envelope.bytes))
        XCTAssertEqual(parsed, envelope)
    }

    func testOtherGroupCannotOpen() throws {
        let envelope = try GroupKeys(raw: Data.random(32)).seal(record())
        XCTAssertNil(GroupKeys(raw: Data.random(32)).open(envelope))
    }

    func testRelayCannotChangeSeq() throws {
        let keys = GroupKeys(raw: Data.random(32))
        var envelope = try keys.seal(record(seq: 5))
        envelope.seq = 999
        XCTAssertNil(keys.open(envelope))
    }

    func testFrameRoundTrip() throws {
        let keys = GroupKeys(raw: Data.random(32))
        let frame = Frame(isOwn: true, hops: 2, groupTag: keys.tag, envelope: try keys.seal(record()))
        XCTAssertEqual(Frame(bytes: frame.bytes), frame)
        // Fits a typical iOS BLE notification (MTU 185 - 3).
        XCTAssertLessThanOrEqual(frame.bytes.count, 182)
    }

    func testJoinURLRoundTrip() throws {
        let group = TagGroup.create()
        let parsed = try XCTUnwrap(TagGroup(joinURL: group.joinURL))
        XCTAssertEqual(parsed.id, group.id)
        XCTAssertEqual(parsed.code, group.code)
        XCTAssertEqual(parsed.key, group.key)
    }

    /// Must match the Go server's api.WSToken.
    func testWSTokenMatchesServer() {
        let keys = GroupKeys(raw: Data(repeating: 7, count: 32))
        XCTAssertEqual(
            keys.wsToken(groupID: "6e3f1a40-7c2b-4d8e-9f51-2b7a9c0d4e10"),
            "2d2907693c1c9bb84a4fff0d190f4a871c6cd9358bf5b3695099bff9ad221343"
        )
    }
}

final class PeerTableTests: XCTestCase {
    let keys = GroupKeys(raw: Data.random(32))

    func make(_ member: UInt8, seq: UInt32, age: TimeInterval = 0) -> (MemberRecord, Envelope) {
        let r = MemberRecord(
            memberID: Data([member, 0, 0, 0, 0, 0, 0, 0]), seq: seq,
            timestamp: UInt32(Date().addingTimeInterval(-age).timeIntervalSince1970),
            latitude: 1, longitude: 2, accuracy: 5, battery: nil, avatar: 0, name: "m\(member)"
        )
        return (r, try! keys.seal(r))
    }

    func testKeepsHighestSeq() {
        var table = PeerTable()
        let (r5, e5) = make(1, seq: 5)
        let (r4, e4) = make(1, seq: 4)
        let (r6, e6) = make(1, seq: 6)
        XCTAssertEqual(table.merge(record: r5, envelope: e5, hops: 0, via: .bluetooth), .accepted)
        XCTAssertEqual(table.merge(record: r4, envelope: e4, hops: 0, via: .internet), .older)
        XCTAssertEqual(table.merge(record: r5, envelope: e5, hops: 1, via: .mesh), .older)
        XCTAssertEqual(table.merge(record: r6, envelope: e6, hops: 2, via: .mesh), .accepted)
        XCTAssertEqual(table.peers.count, 1)
        XCTAssertEqual(table.peers.values.first?.via, .mesh)
    }

    func testDropsStaleRecords() {
        var table = PeerTable()
        let (r, e) = make(1, seq: 1, age: PeerTable.maxAge + 60)
        XCTAssertEqual(table.merge(record: r, envelope: e, hops: 0, via: .bluetooth), .stale)
        XCTAssertTrue(table.peers.isEmpty)
    }

    func testRelayAddsHopAndStopsAtLimit() {
        var table = PeerTable()
        let (r1, e1) = make(1, seq: 1)
        let (r2, e2) = make(2, seq: 1)
        _ = table.merge(record: r1, envelope: e1, hops: 0, via: .bluetooth)
        _ = table.merge(record: r2, envelope: e2, hops: Frame.maxHops, via: .mesh)
        let frames = table.relayFrames(groupTag: keys.tag)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.hops, 1)
        XCTAssertEqual(frames.first?.isOwn, false)
    }

    func testKeepsLiveProximityAcrossUpdates() {
        var table = PeerTable()
        let (r1, e1) = make(1, seq: 1)
        let (r2, e2) = make(1, seq: 2)
        _ = table.merge(record: r1, envelope: e1, hops: 0, via: .bluetooth)
        table.update(r1.memberID) { $0.rssi = -60 }
        _ = table.merge(record: r2, envelope: e2, hops: 0, via: .bluetooth)
        XCTAssertEqual(table.peers[r1.memberID]?.rssi, -60)
    }
}

final class DatabaseTests: XCTestCase {
    func testSettingsAndPeersSurviveReopen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rainbowtag-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        let keys = GroupKeys(raw: Data.random(32))
        let record = MemberRecord(
            memberID: Data.random(8), seq: 9, timestamp: UInt32(Date().timeIntervalSince1970),
            latitude: 1, longitude: 2, accuracy: 3, battery: 50, avatar: 1, name: "Jo"
        )
        let envelope = try keys.seal(record)

        do {
            let db = Database(url: url)
            db.set(Profile(name: "Jo", avatar: 1), "profile")
            db.savePeer(.init(envelope: envelope, hops: 2, via: .mesh, receivedAt: Date()))
        }

        let db = Database(url: url)
        XCTAssertEqual(db.get(Profile.self, "profile"), Profile(name: "Jo", avatar: 1))
        let peers = db.loadPeers()
        XCTAssertEqual(peers.count, 1)
        XCTAssertEqual(peers.first?.envelope, envelope)
        XCTAssertEqual(peers.first?.via, .mesh)
        XCTAssertEqual(peers.first?.hops, 2)

        db.set(Optional<Profile>.none, "profile")
        XCTAssertNil(db.get(Profile.self, "profile"))
        db.clearPeers()
        XCTAssertTrue(db.loadPeers().isEmpty)
    }
}

final class RecordExtensionTests: XCTestCase {
    let member = Data([1, 2, 3, 4, 5, 6, 7, 8])

    func testHeightMotionAndChatKeyRoundTrip() throws {
        let key = Data((0..<32).map { UInt8($0) })
        let r = MemberRecord(
            memberID: member, seq: 1, timestamp: 1_700_000_000, latitude: 1, longitude: 2, accuracy: 3,
            battery: 50, avatar: 1, name: "Ada", altitude: 37.25, altitudeAccuracy: 1.5, floor: -2,
            motion: .walking, chatKey: key
        )
        let d = try XCTUnwrap(MemberRecord.decode(r.encoded()))
        XCTAssertEqual(d.altitude!, 37.25, accuracy: 0.01)
        XCTAssertEqual(d.altitudeAccuracy!, 1.5, accuracy: 0.01)
        XCTAssertEqual(d.floor, -2)
        XCTAssertEqual(d.motion, .walking)
        XCTAssertEqual(d.chatKey, key)
    }

    func testOldRecordsStillDecode() throws {
        let r = MemberRecord(memberID: member, seq: 1, timestamp: 1, latitude: nil, longitude: nil,
                             accuracy: 0, battery: nil, avatar: 0, name: "Old")
        // Drop the trailing fields, as a first-release phone would send.
        let old = r.encoded().dropLast(4 + 2 + 1 + 1 + 32)
        let d = try XCTUnwrap(MemberRecord.decode(Data(old)))
        XCTAssertEqual(d.name, "Old")
        XCTAssertNil(d.altitude)
        XCTAssertNil(d.chatKey)
        XCTAssertEqual(d.motion, .unknown)
    }

    func testUnknownHeightStaysUnknown() throws {
        let r = MemberRecord(memberID: member, seq: 1, timestamp: 1, latitude: nil, longitude: nil,
                             accuracy: 0, battery: nil, avatar: 0, name: "X")
        let d = try XCTUnwrap(MemberRecord.decode(r.encoded()))
        XCTAssertNil(d.altitude)
        XCTAssertNil(d.altitudeAccuracy)
        XCTAssertNil(d.floor)
    }
}

final class ChatTests: XCTestCase {
    let groupKey = Data(repeating: 7, count: 32)
    let groupID = "6f1c2b9a-8e4d-4f30-92ab-45cd00112233"
    let a = Data([1, 1, 1, 1, 1, 1, 1, 1])
    let b = Data([2, 2, 2, 2, 2, 2, 2, 2])
    let c = Data([3, 3, 3, 3, 3, 3, 3, 3])

    func keys(_ me: Data, _ pk: Curve25519.KeyAgreement.PrivateKey) -> ChatKeys {
        ChatKeys(groupKey: groupKey, groupID: groupID, me: me, privateKey: pk)
    }

    func testGroupMessageOpensForEveryone() throws {
        let ka = keys(a, .init()), kc = keys(c, .init())
        let m = ChatMessage(id: Data.random(8), from: a, to: nil, timestamp: 5, text: "Meet at the bar 🍹")
        let sealed = try ka.seal(m, with: ka.group)
        let opened = try XCTUnwrap(kc.open(id: m.id, sealed: sealed, chatKeys: [:]))
        XCTAssertEqual(opened.text, "Meet at the bar 🍹")
        XCTAssertNil(opened.to)
    }

    func testDirectMessageOnlyOpensForTheTwo() throws {
        let pa = Curve25519.KeyAgreement.PrivateKey(), pb = Curve25519.KeyAgreement.PrivateKey()
        let pc = Curve25519.KeyAgreement.PrivateKey()
        let ka = keys(a, pa), kb = keys(b, pb), kc = keys(c, pc)
        let pub = [a: pa.publicKey.rawRepresentation, b: pb.publicKey.rawRepresentation,
                   c: pc.publicKey.rawRepresentation]

        let m = ChatMessage(id: Data.random(8), from: a, to: b, timestamp: 5, text: "psst")
        let key = try XCTUnwrap(ka.direct(with: b, theirKey: pub[b]!))
        let sealed = try ka.seal(m, with: key)

        XCTAssertEqual(kb.open(id: m.id, sealed: sealed, chatKeys: pub.filter { $0.key != b })?.text, "psst")
        XCTAssertEqual(ka.open(id: m.id, sealed: sealed, chatKeys: pub.filter { $0.key != a })?.text, "psst")
        XCTAssertNil(kc.open(id: m.id, sealed: sealed, chatKeys: pub.filter { $0.key != c }))
    }

    func testWrongOuterIDIsRejected() throws {
        let ka = keys(a, .init())
        let m = ChatMessage(id: Data.random(8), from: a, to: nil, timestamp: 5, text: "hi")
        let sealed = try ka.seal(m, with: ka.group)
        XCTAssertNil(ka.open(id: Data.random(8), sealed: sealed, chatKeys: [:]))
    }

    func testHeightWords() {
        XCTAssertEqual(Height.long(1), "Same level")
        XCTAssertEqual(Height.long(6.4), "6 m above you")
        XCTAssertEqual(Height.long(-9), "9 m below you")
        XCTAssertEqual(Height.floors(6.4), "about 2 floors up")
        XCTAssertNil(Height.floors(200))
        XCTAssertEqual(Height.short(-3), "↓ 3 m")
        XCTAssertNil(Height.short(1))
    }
}

final class ChatFrameTests: XCTestCase {
    let tag = Data([9, 9, 9, 9])
    let id = Data([1, 2, 3, 4, 5, 6, 7, 8])

    func testSplitsToFitAndReassemblesInAnyOrder() throws {
        let sealed = Data((0..<650).map { UInt8($0 % 251) })
        let frames = ChatFrame.split(id: id, sealed: sealed, hops: 2, groupTag: tag, maxLength: 182)
        XCTAssertEqual(frames.count, 4)
        XCTAssertTrue(frames.allSatisfy { $0.bytes.count <= 182 })

        var assembler = ChatAssembler()
        var result: (id: Data, sealed: Data, hops: UInt8)?
        for f in frames.reversed() {
            let parsed = try XCTUnwrap(ChatFrame(bytes: f.bytes))
            XCTAssertNil(result)
            result = assembler.add(parsed)
        }
        XCTAssertEqual(result?.id, id)
        XCTAssertEqual(result?.sealed, sealed)
        XCTAssertEqual(result?.hops, 2)
    }

    func testDuplicatePartsDontCompleteEarly() {
        let sealed = Data(repeating: 1, count: 300)
        let frames = ChatFrame.split(id: id, sealed: sealed, hops: 0, groupTag: tag, maxLength: 182)
        XCTAssertEqual(frames.count, 2)
        var a = ChatAssembler()
        XCTAssertNil(a.add(frames[0]))
        XCTAssertNil(a.add(frames[0]))
        XCTAssertEqual(a.add(frames[1])?.sealed, sealed)
    }

    func testUnfinishedMessagesExpire() {
        let frames = ChatFrame.split(id: id, sealed: Data(repeating: 1, count: 300), hops: 0, groupTag: tag, maxLength: 182)
        var a = ChatAssembler()
        let start = Date()
        XCTAssertNil(a.add(frames[0], now: start))
        // The first part is forgotten, so the second alone can't finish it.
        XCTAssertNil(a.add(frames[1], now: start.addingTimeInterval(ChatAssembler.timeout + 1)))
    }

    func testRejectsBadFramesAndRecordFrames() {
        XCTAssertNil(ChatFrame(bytes: Data([0xF2, 0])))
        // part >= parts
        XCTAssertNil(ChatFrame(bytes: Data([0xF2, 0]) + tag + id + Data([3, 2, 7])))
        // a record frame is not a chat frame
        XCTAssertNil(ChatFrame(bytes: Data([0xF1, 0, 0]) + tag + Data(repeating: 0, count: 40)))
        XCTAssertTrue(ChatFrame.split(id: id, sealed: Data(count: 2000), hops: 0, groupTag: tag, maxLength: 182).isEmpty)
    }
}

final class PublicModeTests: XCTestCase {
    func testCardRoundTripRoundsPosition() throws {
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let card = PublicCard(publicKey: key, timestamp: 1_700_000_000, latitude: 51.500712, longitude: -0.124634,
                              avatar: 4, name: "Zoe", bio: "Here for the DJ 🎧")
        let d = try XCTUnwrap(PublicCard.decode(card.encoded()))
        XCTAssertEqual(d.name, "Zoe")
        XCTAssertEqual(d.bio, "Here for the DJ 🎧")
        XCTAssertEqual(d.latitude!, 51.501, accuracy: 1e-9)  // ~100 m, never exact
        XCTAssertEqual(d.longitude!, -0.125, accuracy: 1e-9)
        XCTAssertEqual(d.publicID, PublicKeys.id(of: key))
        XCTAssertEqual(PublicCardFrame.card(from: PublicCardFrame.bytes(card))?.name, "Zoe")
    }

    func testPublicDMOpensOnlyForRecipient() throws {
        let a = PublicKeys(privateKey: .init()), b = PublicKeys(privateKey: .init()), c = PublicKeys(privateKey: .init())
        let m = ChatMessage(id: Data.random(8), from: a.id, to: b.id, timestamp: 1, text: "nice shoes")
        let payload = try XCTUnwrap(a.seal(m, to: b.publicKey))
        XCTAssertEqual(payload.prefix(32), a.publicKey)
        XCTAssertEqual(b.open(id: m.id, payload: payload)?.message.text, "nice shoes")
        XCTAssertNil(c.open(id: m.id, payload: payload))
        XCTAssertNil(a.open(id: m.id, payload: payload)) // own messages are matched by ID instead
    }

    func testGeohash() {
        // Reference value from the original geohash description.
        XCTAssertEqual(Geohash.encode(latitude: 57.64911, longitude: 10.40744, precision: 11), "u4pruydqqvj")
        let cells = Geohash.neighbourhood(latitude: 51.5007, longitude: -0.1246)
        XCTAssertEqual(cells.count, 9)
        XCTAssertEqual(cells.first, Geohash.encode(latitude: 51.5007, longitude: -0.1246))
        XCTAssertEqual(Set(cells).count, 9)
    }
}
