import Foundation
import Network

enum JoinError: LocalizedError {
    case notFound, rateLimited, offline, server

    var errorDescription: String? {
        switch self {
        case .notFound: "No group with that code. Check the digits, or scan the QR code instead."
        case .rateLimited: "Too many tries. Wait a minute and try again."
        case .offline: "Joining by code needs internet. Scan the group's QR code instead, it works offline."
        case .server: "The server had a problem. Try again, or scan the QR code."
        }
    }
}

/// REST calls and the WebSocket that relays records through the server.
final class ServerSync: NSObject, URLSessionWebSocketDelegate {
    var onRecords: (([Envelope]) -> Void)?
    var onConnected: ((Bool) -> Void)?
    /// Chat messages as (messageID, sealed), oldest first.
    var onChat: (([(id: Data, sealed: Data)]) -> Void)?
    /// The server has no such group, usually because it expired while
    /// nobody was syncing. Register it again, then call `retryNow()`.
    var onGroupGone: (() -> Void)?

    let baseURL: URL
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    private var task: URLSessionWebSocketTask?
    private var group: TagGroup?
    private var pending: [Data: Envelope] = [:]
    private var pendingChat: [(id: Data, sealed: Data)] = []
    private var connected = false
    private var attempt = 0
    private var reconnect: DispatchWorkItem?
    private let monitor = NWPathMonitor()
    private var monitoring = false

    init(baseURL: URL = ServerSync.configuredURL) {
        self.baseURL = baseURL
    }

    static var configuredURL: URL {
        let value = Bundle.main.object(forInfoDictionaryKey: "RainbowTagServerURL") as? String
        return URL(string: value ?? "") ?? URL(string: "http://localhost:8080")!
    }

    // MARK: REST

    private struct GroupJSON: Codable {
        var id: String?
        var key: String?
        var code: String
    }

    /// Registers the group and returns the code the server settled on.
    func register(_ group: TagGroup) async throws -> String {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/groups"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(GroupJSON(id: group.id, key: group.key.base64EncodedString(), code: group.code))
        req.timeoutInterval = 10
        let (data, response) = try await session.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw JoinError.server }
        return try JSONDecoder().decode(GroupJSON.self, from: data).code
    }

    func lookup(code: String) async throws -> TagGroup {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/groups/\(code)"))
        req.timeoutInterval = 10
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw JoinError.offline
        }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: break
        case 404: throw JoinError.notFound
        case 429: throw JoinError.rateLimited
        default: throw JoinError.server
        }
        let json = try JSONDecoder().decode(GroupJSON.self, from: data)
        guard let id = json.id, let keyString = json.key, let key = Data(base64Encoded: keyString), key.count == 32 else {
            throw JoinError.server
        }
        return TagGroup(id: id.lowercased(), code: json.code, key: key, registered: true)
    }

    // MARK: WebSocket

    func connect(group: TagGroup) {
        self.group = group
        startMonitoring()
        open()
    }

    func disconnect() {
        group = nil
        reconnect?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        pending.removeAll()
        pendingChat.removeAll()
        setConnected(false)
    }

    /// Queues records for upload, keeping only the newest per member.
    func send(_ envelopes: [Envelope]) {
        for e in envelopes {
            if let queued = pending[e.memberID], queued.seq >= e.seq { continue }
            pending[e.memberID] = e
        }
        flush()
    }

    /// Queues a chat message; it goes as soon as the socket is open. The
    /// server echoes it back, which is the delivery receipt.
    func sendChat(id: Data, sealed: Data) {
        guard !pendingChat.contains(where: { $0.id == id }) else { return }
        pendingChat.append((id, sealed))
        flush()
    }

    private struct WireRecord: Codable {
        var m: String
        var s: UInt32
        var d: String
    }

    private struct WireChat: Codable {
        var i: String
        var d: String
        var t: Int64?
    }

    private struct Message: Codable {
        var type: String
        var records: [WireRecord]?
        var messages: [WireChat]?
    }

    private func open() {
        guard let group, task == nil else { return }
        var c = URLComponents(url: baseURL.appendingPathComponent("v1/ws"), resolvingAgainstBaseURL: false)!
        c.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        c.queryItems = [
            URLQueryItem(name: "group", value: group.id),
            URLQueryItem(name: "token", value: group.keys.wsToken(groupID: group.id)),
        ]
        guard let url = c.url else { return }
        let t = session.webSocketTask(with: url)
        task = t
        t.resume()
        receive(on: t)
    }

    private func flush() {
        guard connected, let task else { return }
        if !pendingChat.isEmpty {
            let chat = pendingChat.map { WireChat(i: $0.id.hex, d: $0.sealed.base64EncodedString(), t: nil) }
            pendingChat.removeAll()
            for start in stride(from: 0, to: chat.count, by: 16) {
                let chunk = Array(chat[start..<min(start + 16, chat.count)])
                guard let data = try? JSONEncoder().encode(Message(type: "say", messages: chunk)),
                      let text = String(data: data, encoding: .utf8) else { continue }
                task.send(.string(text)) { [weak self] error in
                    if error != nil { self?.failed(task) }
                }
            }
        }
        guard !pending.isEmpty else { return }
        let records = pending.values.map {
            WireRecord(m: $0.memberID.hex, s: $0.seq, d: $0.sealed.base64EncodedString())
        }
        pending.removeAll()
        for start in stride(from: 0, to: records.count, by: 100) {
            let chunk = Array(records[start..<min(start + 100, records.count)])
            guard let data = try? JSONEncoder().encode(Message(type: "put", records: chunk, messages: nil)),
                  let text = String(data: data, encoding: .utf8) else { continue }
            task.send(.string(text)) { [weak self] error in
                if error != nil { self?.failed(task) }
            }
        }
    }

    private func receive(on t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self, t === self.task else { return }
            switch result {
            case .success(let message):
                if case .string(let text) = message,
                   let msg = try? JSONDecoder().decode(Message.self, from: Data(text.utf8)) {
                    if msg.type == "records", let records = msg.records {
                        let envelopes = records.compactMap { r -> Envelope? in
                            guard let member = Data(hex: r.m), member.count == 8,
                                  let sealed = Data(base64Encoded: r.d) else { return nil }
                            return Envelope(memberID: member, seq: r.s, sealed: sealed)
                        }
                        self.onRecords?(envelopes)
                    } else if msg.type == "chat", let messages = msg.messages {
                        let chat = messages.compactMap { m -> (id: Data, sealed: Data)? in
                            guard let id = Data(hex: m.i), id.count == 8,
                                  let sealed = Data(base64Encoded: m.d) else { return nil }
                            return (id, sealed)
                        }
                        self.onChat?(chat)
                    }
                }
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
        scheduleReconnect()
        if (t.response as? HTTPURLResponse)?.statusCode == 404 {
            onGroupGone?()
        }
    }

    /// Reconnects now instead of waiting for the backoff.
    func retryNow() {
        guard group != nil, task == nil else { return }
        attempt = 0
        reconnect?.cancel()
        open()
    }

    private func scheduleReconnect() {
        guard group != nil else { return }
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

    private func startMonitoring() {
        guard !monitoring else { return }
        monitoring = true
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self, path.status == .satisfied, self.task == nil, self.group != nil else { return }
                self.attempt = 0
                self.reconnect?.cancel()
                self.open()
            }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    // MARK: URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard webSocketTask === task else { return }
        attempt = 0
        setConnected(true)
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
