import Foundation

struct TagGroup: Codable, Equatable {
    var id: String          // lowercase UUID
    var code: String        // five digits
    var key: Data           // 32 bytes
    var registered: Bool    // the server knows it, so join-by-code works

    var keys: GroupKeys { GroupKeys(raw: key) }

    var joinURL: URL {
        var c = URLComponents()
        c.scheme = "rainbowtag"
        c.host = "join"
        c.queryItems = [
            URLQueryItem(name: "g", value: id),
            URLQueryItem(name: "c", value: code),
            URLQueryItem(name: "k", value: key.base64URL),
        ]
        return c.url!
    }

    static func create() -> TagGroup {
        TagGroup(
            id: UUID().uuidString.lowercased(),
            code: String(format: "%05d", Int.random(in: 0..<100_000)),
            key: Data.random(32),
            registered: false
        )
    }

    /// Parses `rainbowtag://join?g=…&c=…&k=…`.
    init?(joinURL url: URL) {
        guard url.scheme == "rainbowtag", url.host == "join",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "g" })?.value,
              UUID(uuidString: id) != nil,
              let code = items.first(where: { $0.name == "c" })?.value,
              let keyString = items.first(where: { $0.name == "k" })?.value,
              let key = Data(base64URL: keyString), key.count == 32
        else { return nil }
        self.init(id: id.lowercased(), code: code, key: key, registered: false)
    }

    init(id: String, code: String, key: Data, registered: Bool) {
        self.id = id
        self.code = code
        self.key = key
        self.registered = registered
    }
}

struct Profile: Codable, Equatable {
    var name: String
    var avatar: Int
}

enum Avatars {
    static let all = ["🦊", "🐼", "🐸", "🐙", "🦁", "🐵", "🐧", "🦄", "🐯", "🐨", "🐝", "🦉", "🐳", "🐢", "🦋", "🌵"]

    static func emoji(_ index: Int) -> String {
        all.indices.contains(index) ? all[index] : "🙂"
    }
}

/// How we got a member's latest record.
enum Via: Int, Codable {
    case bluetooth = 1  // straight from their phone
    case mesh = 2       // relayed by other phones
    case internet = 3   // from the server
}

/// The technologies shown on the finder screen.
enum Tech: String, CaseIterable, Identifiable {
    case uwb = "UWB"
    case bluetooth = "Bluetooth"
    case mesh = "Mesh"
    case internet = "Internet"
    case gps = "GPS"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .uwb: "scope"
        case .bluetooth: "dot.radiowaves.left.and.right"
        case .mesh: "point.3.connected.trianglepath.dotted"
        case .internet: "globe"
        case .gps: "location"
        }
    }
}
