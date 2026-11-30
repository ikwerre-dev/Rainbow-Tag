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
