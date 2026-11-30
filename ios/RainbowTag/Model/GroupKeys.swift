import CryptoKit
import Foundation

/// Keys derived from a group's 32-byte secret.
struct GroupKeys {
    let raw: Data
    let key: SymmetricKey
    /// Lets a phone drop frames from other groups without decrypting them.
    let tag: Data

    init(raw: Data) {
        self.raw = raw
        key = SymmetricKey(data: raw)
        tag = Data(SHA256.hash(data: Data("rainbowtag-tag".utf8) + raw).prefix(4))
    }

    /// Proves group membership to the server's WebSocket endpoint.
    func wsToken(groupID: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data("rainbowtag-ws-v1:\(groupID)".utf8), using: key)
        return Data(mac).hex
    }

    func seal(_ record: MemberRecord) throws -> Envelope {
        let aad = Envelope.aad(memberID: record.memberID, seq: record.seq)
        let box = try ChaChaPoly.seal(record.encoded(), using: key, authenticating: aad)
        return Envelope(memberID: record.memberID, seq: record.seq, sealed: box.combined)
    }

    /// Decrypts an envelope. Returns nil if it isn't from this group or the
    /// clear memberID/seq don't match the sealed record.
    func open(_ envelope: Envelope) -> MemberRecord? {
        let aad = Envelope.aad(memberID: envelope.memberID, seq: envelope.seq)
        guard let box = try? ChaChaPoly.SealedBox(combined: envelope.sealed),
              let plain = try? ChaChaPoly.open(box, using: key, authenticating: aad),
              let record = MemberRecord.decode(plain),
              record.memberID == envelope.memberID, record.seq == envelope.seq
        else { return nil }
        return record
    }
}
