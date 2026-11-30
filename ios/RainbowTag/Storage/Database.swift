import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Local SQLite store: settings and the last known record of every member,
/// so the app shows positions straight away after a restart.
final class Database {
    private var db: OpaquePointer?

    init(url: URL = Database.defaultURL) {
        if sqlite3_open(url.path, &db) != SQLITE_OK {
            print("Rainbow Tag: cannot open database at \(url.path)")
        }
        exec("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS peers (
                member_id   BLOB PRIMARY KEY,
                envelope    BLOB NOT NULL,
                hops        INTEGER NOT NULL,
                via         INTEGER NOT NULL,
                received_at REAL NOT NULL
            );
            """)
    }

    deinit { sqlite3_close(db) }

    static var defaultURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("rainbowtag.sqlite")
    }

    // MARK: Settings

    func get<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        guard let data = queryOne("SELECT v FROM kv WHERE k = ?", [.text(key)]) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    func set<T: Encodable>(_ value: T?, _ key: String) {
        guard let value, let data = try? JSONEncoder().encode(value) else {
            run("DELETE FROM kv WHERE k = ?", [.text(key)])
            return
        }
        run("INSERT OR REPLACE INTO kv (k, v) VALUES (?, ?)", [.text(key), .blob(data)])
    }

    // MARK: Peers

    struct StoredPeer {
        var envelope: Envelope
        var hops: UInt8
        var via: Via
        var receivedAt: Date
    }

    func savePeer(_ p: StoredPeer) {
        run("INSERT OR REPLACE INTO peers (member_id, envelope, hops, via, received_at) VALUES (?, ?, ?, ?, ?)", [
            .blob(p.envelope.memberID), .blob(p.envelope.bytes), .int(Int64(p.hops)),
            .int(Int64(p.via.rawValue)), .double(p.receivedAt.timeIntervalSince1970),
        ])
    }

    func loadPeers() -> [StoredPeer] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT envelope, hops, via, received_at FROM peers", -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(stmt) }
        var out: [StoredPeer] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let bytes = columnData(stmt, 0), let envelope = Envelope(bytes: bytes) else { continue }
            out.append(StoredPeer(
                envelope: envelope,
                hops: UInt8(clamping: sqlite3_column_int64(stmt, 1)),
                via: Via(rawValue: Int(sqlite3_column_int64(stmt, 2))) ?? .mesh,
                receivedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            ))
        }
        return out
    }

    func clearPeers() { run("DELETE FROM peers", []) }

    // MARK: SQLite plumbing

    enum Value {
        case text(String), blob(Data), int(Int64), double(Double)
    }

    private func exec(_ sql: String) {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            print("Rainbow Tag: SQL error: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    @discardableResult
    private func run(_ sql: String, _ values: [Value]) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, values)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func queryOne(_ sql: String, _ values: [Value]) -> Data? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, values)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnData(stmt, 0)
    }

    private func bind(_ stmt: OpaquePointer?, _ values: [Value]) {
        for (i, value) in values.enumerated() {
            let index = Int32(i + 1)
            switch value {
            case .text(let s):
                sqlite3_bind_text(stmt, index, s, -1, SQLITE_TRANSIENT)
            case .blob(let d):
                _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32(d.count), SQLITE_TRANSIENT) }
            case .int(let n):
                sqlite3_bind_int64(stmt, index, n)
            case .double(let x):
                sqlite3_bind_double(stmt, index, x)
            }
        }
    }

    private func columnData(_ stmt: OpaquePointer?, _ column: Int32) -> Data? {
        let count = Int(sqlite3_column_bytes(stmt, column))
        guard let pointer = sqlite3_column_blob(stmt, column) else { return count == 0 ? Data() : nil }
        return Data(bytes: pointer, count: count)
    }
}
