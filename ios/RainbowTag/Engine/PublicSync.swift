import Foundation

/// The public-mode WebSocket (`/v1/public`): announces our card to people
/// nearby, hears theirs, and carries public direct messages.
final class PublicSync: NSObject, URLSessionWebSocketDelegate {
    var onCards: (([PublicCard]) -> Void)?
    var onDMs: (([(id: Data, payload: Data)]) -> Void)?
    var onConnected: ((Bool) -> Void)?

    let baseURL: URL
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    private var task: URLSessionWebSocketTask?
    private var wanted = false
    private var connected = false
    private var attempt = 0
    private var reconnect: DispatchWorkItem?
    private var hello: Hello?
    private var outbox: [Wire] = []

    init(baseURL: URL = ServerSync.configuredURL) {
        self.baseURL = baseURL
    }

    private struct Hello: Encodable {
        var type = "hello"
        var card: String
        var cell: String
        var watch: [String]
    }

    private struct Wire: Encodable {
        var type: String
        var to: String?
        var i: String?
        var d: String?
    }

    private struct Incoming: Decodable {
        struct Card: Decodable { var c: String }
        struct DM: Decodable { var i: String; var d: String }
        var type: String
        var cards: [Card]?
        var messages: [DM]?
    }

    func start() {
        wanted = true
        open()
    }

    /// Says goodbye so we stop showing up, then disconnects.
    func stop() {
        wanted = false
        reconnect?.cancel()
        if let task, connected {
            send(Wire(type: "bye"), on: task)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { task.cancel(with: .normalClosure, reason: nil) }
        } else {
            task?.cancel(with: .normalClosure, reason: nil)
        }
        task = nil
        hello = nil
        outbox.removeAll()
        setConnected(false)
    }

    /// Our card and where we are. Sent now and again on every reconnect.
    func announce(card: PublicCard, latitude: Double, longitude: Double) {
        hello = Hello(
            card: card.encoded().base64EncodedString(),
            cell: Geohash.encode(latitude: latitude, longitude: longitude),
            watch: Geohash.neighbourhood(latitude: latitude, longitude: longitude)
        )
        if let task, connected, let hello { send(hello, on: task) }
    }

    func sendDM(to publicID: Data, id: Data, payload: Data) {
        outbox.append(Wire(type: "dm", to: publicID.hex, i: id.hex, d: payload.base64EncodedString()))
        flush()
    }

    private func open() {
        guard wanted, task == nil else { return }
        var c = URLComponents(url: baseURL.appendingPathComponent("v1/public"), resolvingAgainstBaseURL: false)!
        c.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        guard let url = c.url else { return }
        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = 4 << 20
        task = t
        t.resume()
        receive(on: t)
    }

    private func flush() {
        guard connected, let task, hello != nil else { return }
        let items = outbox
        outbox.removeAll()
        items.forEach { send($0, on: task) }
    }

    private func send<T: Encodable>(_ value: T, on task: URLSessionWebSocketTask) {
        guard let data = try? JSONEncoder().encode(value), let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { [weak self] error in
            if error != nil { DispatchQueue.main.async { self?.failed(task) } }
        }
    }

    private func receive(on t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self, t === self.task else { return }
            switch result {
            case .success(.string(let text)):
                if let msg = try? JSONDecoder().decode(Incoming.self, from: Data(text.utf8)) {
                    if msg.type == "cards", let cards = msg.cards {
                        self.onCards?(cards.compactMap { Data(base64Encoded: $0.c).flatMap(PublicCard.decode) })
                    } else if msg.type == "dms", let dms = msg.messages {
                        self.onDMs?(dms.compactMap { m in
                            guard let id = Data(hex: m.i), id.count == 8, let d = Data(base64Encoded: m.d) else { return nil }
                            return (id, d)
                        })
                    }
                }
                self.receive(on: t)
            case .success:
                self.receive(on: t)
            case .failure:
                self.failed(t)
            }
        }
    }

    private func failed(_ t: URLSessionWebSocketTask) {
        guard t === task else { return }
        task = nil
        setConnected(false)
        guard wanted else { return }
        reconnect?.cancel()
        let delay = min(30, pow(2, Double(attempt)))
        attempt += 1
        let work = DispatchWorkItem { [weak self] in self?.open() }
        reconnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func setConnected(_ value: Bool) {
        guard connected != value else { return }
        connected = value
        onConnected?(value)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard webSocketTask === task else { return }
        attempt = 0
        setConnected(true)
        if let hello { send(hello, on: webSocketTask) }
        flush()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        failed(webSocketTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let ws = task as? URLSessionWebSocketTask { failed(ws) }
    }
}
