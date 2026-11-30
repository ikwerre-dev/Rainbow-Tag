import Foundation
import simd

struct Peer: Identifiable {
    var id: Data { record.memberID }
    var record: MemberRecord
    var envelope: Envelope
    var hops: UInt8
    var via: Via
    var receivedAt: Date

    // Live proximity, not persisted.
    var rssi: Int?
    var rssiAt: Date?
    var uwbDistance: Float?
    var uwbDirection: simd_float3?
    var uwbAt: Date?
}

/// The merge rule: keep the highest seq per member, drop stale records.
struct PeerTable {
    static let maxAge: TimeInterval = 30 * 60

    private(set) var peers: [Data: Peer] = [:]

    enum Result: Equatable { case accepted, older, stale }

    mutating func merge(record: MemberRecord, envelope: Envelope, hops: UInt8, via: Via, now: Date = Date()) -> Result {
        if now.timeIntervalSince(record.date) > Self.maxAge { return .stale }
        if let existing = peers[record.memberID], existing.record.seq >= record.seq { return .older }

        var peer = Peer(record: record, envelope: envelope, hops: hops, via: via, receivedAt: now)
        if let old = peers[record.memberID] {
            peer.rssi = old.rssi
            peer.rssiAt = old.rssiAt
            peer.uwbDistance = old.uwbDistance
            peer.uwbDirection = old.uwbDirection
            peer.uwbAt = old.uwbAt
        }
        peers[record.memberID] = peer
        return .accepted
    }

    mutating func update(_ id: Data, _ change: (inout Peer) -> Void) {
        guard var peer = peers[id] else { return }
        change(&peer)
        peers[id] = peer
    }

    mutating func removeAll() { peers.removeAll() }

    /// Records to pass on to a nearby phone, each with one more hop.
    func relayFrames(groupTag: Data, now: Date = Date()) -> [Frame] {
        peers.values
            .filter { $0.hops < Frame.maxHops && now.timeIntervalSince($0.record.date) <= Self.maxAge }
            .map { Frame(isOwn: false, hops: $0.hops + 1, groupTag: groupTag, envelope: $0.envelope) }
    }
}
