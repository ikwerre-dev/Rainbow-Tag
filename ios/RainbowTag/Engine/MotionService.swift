import CoreMotion
import Foundation

/// Height from the barometer and what you're doing (still, walking…) from
/// the motion chip. Both work offline and use very little battery.
final class MotionService {
    /// Metres above sea level and its accuracy in metres.
    var onAltitude: ((Double, Double) -> Void)?
    var onMotion: ((Motion) -> Void)?

    private let altimeter = CMAltimeter()
    private let activity = CMMotionActivityManager()
    private var running = false

    /// Phones with a barometer give altitude good to about a metre between
    /// phones, enough to tell floors apart. Others fall back to GPS height.
    static var hasBarometer: Bool { CMAltimeter.isAbsoluteAltitudeAvailable() }

    func start() {
        guard !running else { return }
        running = true

        if Self.hasBarometer {
            altimeter.startAbsoluteAltitudeUpdates(to: .main) { [weak self] data, _ in
                guard let data else { return }
                self?.onAltitude?(data.altitude, max(data.accuracy, data.precision))
            }
        }

        if CMMotionActivityManager.isActivityAvailable() {
            activity.startActivityUpdates(to: .main) { [weak self] a in
                guard let a, a.confidence != .low else { return }
                let motion: Motion =
                    a.automotive ? .vehicle :
                    a.cycling ? .cycling :
                    a.running ? .running :
                    a.walking ? .walking :
                    a.stationary ? .still : .unknown
                self?.onMotion?(motion)
            }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        altimeter.stopAbsoluteAltitudeUpdates()
        activity.stopActivityUpdates()
    }
}
