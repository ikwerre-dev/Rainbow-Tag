import SwiftUI

/// The one accent in an otherwise black-and-white app.
enum Rainbow {
    static let colors: [Color] = [
        Color(red: 1.00, green: 0.33, blue: 0.40),
        Color(red: 1.00, green: 0.62, blue: 0.25),
        Color(red: 1.00, green: 0.86, blue: 0.30),
        Color(red: 0.36, green: 0.86, blue: 0.52),
        Color(red: 0.30, green: 0.66, blue: 1.00),
        Color(red: 0.66, green: 0.45, blue: 1.00),
    ]

    static var linear: LinearGradient {
        LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
    }

    static var diagonal: LinearGradient {
        LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static var angular: AngularGradient {
        AngularGradient(colors: colors + [colors[0]], center: .center)
    }

    /// 1 when together, 0 at a kilometre or more (log scale).
    static func closeness(meters: Double?) -> Double {
        guard let meters else { return 0 }
        return min(1, max(0, 1 - log10(max(meters, 1)) / 3))
    }
}

/// Words for how far above or below someone is.
enum Height {
    static let floor = 3.2

    /// "6 m above you", or "Same level".
    static func long(_ meters: Double) -> String {
        if abs(meters) < 2 { return "Same level" }
        return "\(Int(abs(meters).rounded())) m \(meters > 0 ? "above" : "below") you"
    }

    /// "about 2 floors up": a hint, since we can't tell a building from a hill.
    static func floors(_ meters: Double) -> String? {
        let n = Int((abs(meters) / floor).rounded())
        guard n >= 1, abs(meters) < 60 else { return nil }
        return "about \(n) floor\(n == 1 ? "" : "s") \(meters > 0 ? "up" : "down")"
    }

    /// "↑ 6 m" for tight spaces.
    static func short(_ meters: Double) -> String? {
        guard abs(meters) >= 2 else { return nil }
        return "\(meters > 0 ? "↑" : "↓") \(Int(abs(meters).rounded())) m"
    }
}
