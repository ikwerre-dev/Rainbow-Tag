import ActivityKit
import AppIntents
import Foundation

/// The Live Activity shown while you're finding one friend. Shared by the
/// app, which starts and updates it, and the widget extension, which draws it.
struct FinderActivityAttributes: ActivityAttributes {
    /// The friend, fixed for the life of the activity.
    var memberHex: String
    var name: String
    var emoji: String

    struct ContentState: Codable, Hashable {
        /// Distance in metres, or nil before there's a position.
        var meters: Double?
        /// True when the distance is a Bluetooth signal estimate.
        var approximate: Bool
        /// Degrees to turn an up-arrow so it points at them, or nil.
        var arrow: Double?
        /// "northeast" and so on, from GPS.
        var compass: String?
        /// What's measuring the distance: "Ultra Wideband", "Bluetooth", "GPS".
        var source: String
        var sourceSymbol: String
        /// When their phone last reported.
        var seenAt: Date
        var battery: Int?
    }

    var url: URL { FinderLink.url(memberHex: memberHex) }
}

extension FinderActivityAttributes.ContentState {
    var isHere: Bool { (meters ?? .infinity) < 2 }

    /// 1 when you're together, falling to 0 at a kilometre (log scale, so
    /// the last stretch still moves the bar).
    var closeness: Double {
        guard let meters else { return 0 }
        let value = 1 - log10(max(meters, 1)) / 3
        return min(1, max(0, value))
    }

    /// The number and unit, drawn in different sizes.
    var distanceParts: (value: String, unit: String) {
        guard let meters else { return ("—", "") }
        let prefix = approximate ? "~" : ""
        if meters < 1000 { return (prefix + String(Int(meters.rounded())), "m") }
        return (prefix + String(format: "%.1f", meters / 1000), "km")
    }

    var shortDistance: String {
        if meters == nil { return "…" }
        if isHere { return "Here" }
        let parts = distanceParts
        return parts.value + parts.unit
    }

    var directionText: String {
        if isHere { return "Right here" }
        if meters == nil { return "Waiting for a position" }
        if let compass { return "To the \(compass)" }
        return approximate ? "Nearby" : "On their way"
    }
}

/// `rainbowtag://find?m=<member id in hex>` opens the finder for one friend.
enum FinderLink {
    static func url(memberHex: String) -> URL {
        URL(string: "rainbowtag://find?m=\(memberHex)")!
    }

    static func memberHex(from url: URL) -> String? {
        guard url.scheme == "rainbowtag", url.host == "find" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "m" })?.value
    }
}

/// The Stop button on the Live Activity. Runs in the app.
struct StopFindingIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Stop finding"

    func perform() async throws -> some IntentResult {
        for activity in Activity<FinderActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        return .result()
    }
}
