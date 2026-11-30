import ActivityKit
import AppIntents
import SwiftUI

/// The Live Activity for a Rainbow Tag session. Shared by the app, which
/// starts and updates it, and the widget extension, which draws it.
///
/// It has two modes: your nearest friends, or — while a finder is open —
/// the one friend you're looking for.
struct TagActivityAttributes: ActivityAttributes {
    var groupCode: String

    struct ContentState: Codable, Hashable {
        /// Up to three friends, nearest first.
        var nearest: [Friend]
        /// Everyone in the group except you.
        var total: Int
        /// Set while you're finding one friend.
        var finding: Finding?
    }

    /// One row of the "nearest" list.
    struct Friend: Codable, Hashable, Identifiable {
        var memberHex: String
        var name: String
        var emoji: String
        var meters: Double?
        var approximate: Bool
        /// "↑ 6 m"; nil on the same level or unknown.
        var vertical: String?
        var seenAt: Date

        var id: String { memberHex }
        var url: URL { FinderLink.url(memberHex: memberHex) }
    }

    /// The friend on the finder screen, with the arrow.
    struct Finding: Codable, Hashable {
        var friend: Friend
        /// Degrees to turn an up-arrow so it points at them, or nil.
        var arrow: Double?
        /// "northeast" and so on, from GPS.
        var compass: String?
        /// What's measuring the distance: "Ultra Wideband", "GPS"…
        var source: String
        var sourceSymbol: String
        var battery: Int?
    }
}

extension TagActivityAttributes.Friend {
    var isHere: Bool { (meters ?? .infinity) < 2 }
    var closeness: Double { Rainbow.closeness(meters: meters) }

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
}

extension TagActivityAttributes.Finding {
    var directionText: String {
        if friend.isHere { return "Right here" }
        if friend.meters == nil { return "Waiting for a position" }
        if let compass { return "To the \(compass)" }
        return friend.approximate ? "Nearby" : "On their way"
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

/// Whether the session is wanted. The Stop button turns it off; the switch
/// on the home screen turns it back on.
enum LiveSession {
    static let key = "rainbowtag.liveSession"

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

/// The Stop button on the Live Activity. Runs in the app.
struct StopSessionIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "End live session"

    func perform() async throws -> some IntentResult {
        LiveSession.enabled = false
        for activity in Activity<TagActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        return .result()
    }
}
