import CoreLocation

/// GPS position and compass heading. GPS needs no internet; without it the
/// first fix can take 30 s or more.
final class LocationService: NSObject, CLLocationManagerDelegate {
    var onLocation: ((CLLocation) -> Void)?
    var onHeading: ((Double) -> Void)?

    private let manager = CLLocationManager()
    private var wanted = false
    private static let askedAlwaysKey = "rainbowtag.askedAlways"

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 2
        manager.activityType = .otherNavigation
        manager.pausesLocationUpdatesAutomatically = false
        manager.headingFilter = 2
    }

    func start() {
        wanted = true
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else {
            begin()
        }
    }

    func stop() {
        wanted = false
        manager.stopUpdatingLocation()
        manager.stopUpdatingHeading()
    }

    private func begin() {
        let status = manager.authorizationStatus
        guard wanted, status == .authorizedWhenInUse || status == .authorizedAlways else { return }

        // Keeps the app running with the screen off, which also keeps
        // Bluetooth syncing. iOS shows the blue location pill meanwhile.
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }

        // Ask for "Always" once, after "While Using" was granted.
        if status == .authorizedWhenInUse, !UserDefaults.standard.bool(forKey: Self.askedAlwaysKey) {
            UserDefaults.standard.set(true, forKey: Self.askedAlwaysKey)
            manager.requestAlwaysAuthorization()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        begin()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last, last.horizontalAccuracy >= 0 else { return }
        onLocation?(last)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard newHeading.headingAccuracy >= 0 else { return }
        onHeading?(newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Usually transient (no fix yet, indoors). Keep going.
    }
}
