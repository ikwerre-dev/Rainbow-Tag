import CoreLocation
import Foundation

enum Geo {
    static func distance(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    /// Initial bearing from a to b in degrees, 0 = north, clockwise.
    static func bearing(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        let lat1 = a.latitude * .pi / 180, lat2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let deg = atan2(y, x) * 180 / .pi
        return (deg + 360).truncatingRemainder(dividingBy: 360)
    }

    static func compassName(_ degrees: Double) -> String {
        let names = ["north", "northeast", "east", "southeast", "south", "southwest", "west", "northwest"]
        return names[Int((degrees + 22.5) / 45) % 8]
    }

    /// Rough distance from Bluetooth signal strength. Bodies, walls and
    /// pockets make this noisy, so it's only shown as an estimate.
    static func distance(rssi: Int) -> Double {
        let measuredPower = -59.0 // RSSI at 1 m for a typical phone
        let pathLoss = 2.5        // indoors with people around
        return pow(10, (measuredPower - Double(rssi)) / (10 * pathLoss))
    }

    static func format(meters: Double) -> String {
        if meters < 1 { return "< 1 m" }
        if meters < 1000 { return "\(Int(meters.rounded())) m" }
        return String(format: "%.1f km", meters / 1000)
    }
}
