import Foundation
import NearbyInteraction
import simd

/// Ultra Wideband ranging between two iPhones (iPhone 11 or later), for
/// exact distance and direction up close. Both apps must be open.
final class UWBService: NSObject, NISessionDelegate {
    static var isSupported: Bool {
        NISession.deviceCapabilities.supportsPreciseDistanceMeasurement
    }

    /// member, distance in metres, direction (unit vector in the phone's frame)
    var onUpdate: ((Data, Float?, simd_float3?) -> Void)?

    private var sessions: [Data: NISession] = [:]
    private var running: Set<Data> = []

    func isRunning(_ member: Data) -> Bool { running.contains(member) }

    /// Our discovery token for ranging with `member`, archived for Bluetooth.
    func token(for member: Data) -> Data? {
        guard Self.isSupported else { return nil }
        let session: NISession
        if let existing = sessions[member] {
            session = existing
        } else {
            session = NISession()
            session.delegate = self
            sessions[member] = session
        }
        guard let token = session.discoveryToken else { return nil }
        return try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
    }

    func run(member: Data, peerToken data: Data) {
        guard token(for: member) != nil,
              let session = sessions[member],
              let peer = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from: data)
        else { return }
        session.run(NINearbyPeerConfiguration(peerToken: peer))
        running.insert(member)
    }

    func stopAll() {
        sessions.values.forEach { $0.invalidate() }
        sessions.removeAll()
        running.removeAll()
    }

    private func member(of session: NISession) -> Data? {
        sessions.first { $0.value === session }?.key
    }

    // MARK: NISessionDelegate

    func session(_ session: NISession, didUpdate nearbyObjects: [NINearbyObject]) {
        guard let member = member(of: session), let object = nearbyObjects.first else { return }
        onUpdate?(member, object.distance, object.direction)
    }

    func session(_ session: NISession, didRemove nearbyObjects: [NINearbyObject], reason: NINearbyObject.RemovalReason) {
        // Lost (timeout) or the other side stopped: allow a new exchange.
        guard let member = member(of: session) else { return }
        running.remove(member)
        session.invalidate()
        sessions[member] = nil
    }

    func sessionSuspensionEnded(_ session: NISession) {
        if let config = session.configuration { session.run(config) }
    }

    func session(_ session: NISession, didInvalidateWith error: Error) {
        guard let member = member(of: session) else { return }
        running.remove(member)
        sessions[member] = nil
    }
}
