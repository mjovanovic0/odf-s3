import Foundation
import S3Core
import SQLite3
import Synchronization

/// One folder or file that Finder knows. Its number stays the same when it is renamed or moved, which a key can't do.
public struct Entry: Sendable, Equatable {
    public enum Kind: Int, Sendable { case connection = 1, bucket, folder, file }

    public var id: Int64
    /// 0 for the location itself.
    public var parent: Int64
    public var kind: Kind
    public var connection: String
    /// A bucket, or one part of a key. For a connection, its ID.
    public var name: String
    /// The name in Finder. Differs from `name` when macOS would see two names as the same.
    public var shown: String
    public var size: Int64 = 0
    public var modified: Date?
    public var etag = ""
    public var isWritable: Bool

    public var isFolder: Bool { kind != .file }
    /// Changes with the contents.
    public var version: String { isFolder ? "folder" : Self.version(etag: etag, size: size) }

    public static func version(etag: String?, size: Int64) -> String { "\(clean(etag))-\(size)" }
    /// Listings and HEAD may quote the ETag differently.
    static func clean(_ etag: String?) -> String { etag?.trimmingCharacters(in: ["\""]) ?? "" }
}

/// Something a server or the Keychain listed.
struct Found {
    var kind: Entry.Kind
    var name: String
    var shown: String?
    var connection: String
    var size: Int64 = 0
    /// In whole seconds, because HEAD gives no more, and some listings do.
    var modified: Date? { didSet { modified = Self.seconds(modified) } }
    var etag = ""
    var isWritable: Bool

    init(kind: Entry.Kind, name: String, shown: String? = nil, connection: String, size: Int64 = 0, modified: Date? = nil, etag: String = "", isWritable: Bool) {
        (self.kind, self.name, self.shown, self.connection, self.size, self.etag, self.isWritable) = (kind, name, shown, connection, size, etag, isWritable)
        self.modified = Self.seconds(modified)
    }

    private static func seconds(_ date: Date?) -> Date? { date.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) } }
}

/// Remembers what Finder was told, so that a new listing can be compared with it. One small database for each location.
public final class FinderStore: Sendable {
    public struct Problem: Error { var code: Int32 }

    fileprivate struct Database: @unchecked Sendable { var handle: OpaquePointer }
    private let database: Mutex<Database>
    /// Different for every new database, so that numbers from a lost one are not taken for new ones.
    public let id: String

    public init(_ file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Problem(code: status)
        }
        sqlite3_busy_timeout(handle, 5000)
        let database = Database(handle: handle)
        do {
            try database.run("""
                PRAGMA journal_mode = WAL;
                CREATE TABLE IF NOT EXISTS meta (name TEXT PRIMARY KEY, value) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, parent INTEGER NOT NULL, kind INTEGER NOT NULL, connection TEXT NOT NULL,
                    name TEXT NOT NULL, shown TEXT NOT NULL, fold TEXT NOT NULL, size INTEGER NOT NULL, modified REAL, etag TEXT NOT NULL,
                    writable INTEGER NOT NULL, change INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0);
                CREATE INDEX IF NOT EXISTS byName ON items (parent, name) WHERE deleted = 0;
                CREATE INDEX IF NOT EXISTS byFold ON items (parent, fold) WHERE deleted = 0;
                CREATE INDEX IF NOT EXISTS byChange ON items (change);
                """)
            try database.query("INSERT OR IGNORE INTO meta VALUES ('id', ?), ('change', 1)", [.text(String(UUID().uuidString.prefix(8)))])
            id = try database.query("SELECT value FROM meta WHERE name = 'id'") { $0.text(0) }.first ?? ""
        } catch {
            sqlite3_close(handle)
            throw error
        }
        self.database = Mutex(database)
    }

    deinit { database.withLock { _ = sqlite3_close($0.handle) } }

    // MARK: Reading

    public func entry(_ id: Int64) throws -> Entry? { try database.withLock { try $0.entry(id) } }

    func children(_ parent: Int64) throws -> [Entry] {
        try database.withLock { try $0.query("SELECT \(Database.columns) FROM items WHERE parent = ? AND deleted = 0 ORDER BY fold", [.int(parent)], Database.entry) }
    }

    func child(_ parent: Int64, _ name: String, isFolder: Bool) throws -> Entry? {
        try database.withLock { try $0.child(parent, name, isFolder: isFolder, connection: nil) }
    }

    /// From the top to the entry itself.
    func path(_ id: Int64) throws -> [Entry] {
        try database.withLock { database in
            var path: [Entry] = [], next = id
            while next != 0 {
                guard let entry = try database.entry(next) else { return [] }
                path.insert(entry, at: 0)
                next = entry.parent
            }
            return path
        }
    }

    /// Grows with every change.
    public func change() throws -> Int64 { try database.withLock { try $0.change() } }

    /// What changed after `change`, oldest first. An entry that is gone comes as nil.
    public func changes(after change: Int64, limit: Int) throws -> (changes: [(id: Int64, entry: Entry?)], upTo: Int64, isComplete: Bool) {
        try database.withLock { database in
            let latest = try database.change()
            var rows = try database.query("SELECT \(Database.columns), change, deleted FROM items WHERE change > ? ORDER BY change LIMIT ?", [.int(change), .int(Int64(limit + 1))]) {
                (Database.entry($0), $0.int(11), $0.int(12) == 1)
            }
            guard rows.count > limit else { return (rows.map { ($0.0.id, $0.2 ? nil : $0.0) }, latest, true) }
            // Changes made together have the same number, and must not be split.
            let last = rows[limit - 1].1
            if rows[limit].1 == last {
                if rows[0].1 < last { rows.removeAll { $0.1 >= last } } else {
                    rows = try database.query("SELECT \(Database.columns), change, deleted FROM items WHERE change = ?", [.int(last)]) { (Database.entry($0), $0.int(11), $0.int(12) == 1) }
                }
            } else { rows.removeLast() }
            return (rows.map { ($0.0.id, $0.2 ? nil : $0.0) }, rows.last!.1, false)
        }
    }

    public func all(after id: Int64, limit: Int) throws -> [Entry] {
        try database.withLock { try $0.query("SELECT \(Database.columns) FROM items WHERE id > ? AND deleted = 0 ORDER BY id LIMIT ?", [.int(id), .int(Int64(limit))], Database.entry) }
    }

    // MARK: Changing

    /// Stores what a listing of `parent` found, and returns it as entries.
    @discardableResult
    func add(_ found: [Found], to parent: Int64) throws -> [Entry] {
        try database.withLock { database in
            try database.transaction { change in try found.map { try database.store($0, in: parent, change: change) } }
        }
    }

    /// Removes the children that a complete listing did not have.
    func keep(only ids: Set<Int64>, in parent: Int64) throws {
        try database.withLock { database in
            let gone = try database.query("SELECT id FROM items WHERE parent = ? AND deleted = 0", [.int(parent)]) { $0.int(0) }.filter { !ids.contains($0) }
            if gone.isEmpty { return }
            try database.transaction { change in for id in gone { try database.remove(id, change: change) } }
        }
    }

    func remove(_ id: Int64) throws { try database.withLock { database in try database.transaction { try database.remove(id, change: $0) } } }

    /// Gives an entry a new place, name or contents. What is inside a folder moves with it.
    func update(_ id: Int64, parent: Int64, _ found: Found) throws -> Entry {
        try database.withLock { database in
            try database.transaction { change in
                let shown = try database.free(found.shown ?? found.name, in: parent, except: id)
                try database.query("UPDATE items SET parent = ?, connection = ?, name = ?, shown = ?, fold = ?, size = ?, modified = ?, etag = ?, writable = ?, change = ? WHERE id = ?",
                                   [.int(parent), .text(found.connection), .text(found.name), .text(shown), .text(Self.fold(shown)), .int(found.size),
                                    .real(found.modified?.timeIntervalSince1970), .text(found.etag), .int(found.isWritable ? 1 : 0), .int(change), .int(id)])
                try database.passDown(from: id, change: change)
            }
            return try database.entry(id)!
        }
    }

    /// macOS usually sees upper and lower case, and both spellings of "č", as the same.
    static func fold(_ name: String) -> String { name.decomposedStringWithCanonicalMapping.lowercased() }
}

private extension FinderStore.Database {
    enum Value { case int(Int64), text(String), real(Double?) }

    struct Row {
        let statement: OpaquePointer
        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
        func date(_ column: Int32) -> Date? { sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, column)) }
    }

    static let columns = "id, parent, kind, connection, name, shown, size, modified, etag, writable, fold"
    static func entry(_ row: Row) -> Entry {
        Entry(id: row.int(0), parent: row.int(1), kind: .init(rawValue: Int(row.int(2))) ?? .file, connection: row.text(3), name: row.text(4), shown: row.text(5),
              size: row.int(6), modified: row.date(7), etag: row.text(8), isWritable: row.int(9) == 1)
    }

    func run(_ sql: String) throws {
        let status = sqlite3_exec(handle, sql, nil, nil, nil)
        if status != SQLITE_OK { throw FinderStore.Problem(code: status) }
    }

    @discardableResult
    func query<T>(_ sql: String, _ values: [Value] = [], _ read: (Row) -> T) throws -> [T] {
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard status == SQLITE_OK, let statement else { throw FinderStore.Problem(code: status) }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .int(let number): sqlite3_bind_int64(statement, position, number)
            case .real(let number?): sqlite3_bind_double(statement, position, number)
            case .real(nil): sqlite3_bind_null(statement, position)
            // -1 tells SQLite to copy the text. The length keeps text with a zero byte whole.
            case .text(let text): sqlite3_bind_text(statement, position, text, Int32(text.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(read(Row(statement: statement)))
            case SQLITE_DONE: return rows
            case let status: throw FinderStore.Problem(code: status)
            }
        }
    }

    func query(_ sql: String, _ values: [Value]) throws { try query(sql, values) { _ in } }

    func change() throws -> Int64 { try query("SELECT value FROM meta WHERE name = 'change'") { $0.int(0) }.first ?? 1 }

    func transaction<T>(_ body: (_ change: Int64) throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let change = try change() + 1, result = try body(change)
            // Listings that found nothing new use no number.
            if try !query("SELECT 1 FROM items WHERE change = ? LIMIT 1", [.int(change)], { _ in }).isEmpty {
                try query("UPDATE meta SET value = ? WHERE name = 'change'", [.int(change)])
            }
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func entry(_ id: Int64) throws -> Entry? { try query("SELECT \(Self.columns) FROM items WHERE id = ? AND deleted = 0", [.int(id)], Self.entry).first }

    func child(_ parent: Int64, _ name: String, isFolder: Bool, connection: String?) throws -> Entry? {
        // Text in a database compares byte by byte, as keys do. Swift would see both spellings of "č" as equal.
        try query("SELECT \(Self.columns) FROM items WHERE parent = ? AND name = ? AND deleted = 0", [.int(parent), .text(name)], Self.entry)
            .first { $0.isFolder == isFolder && (connection == nil || $0.connection == connection) }
    }

    func store(_ found: Found, in parent: Int64, change: Int64) throws -> Entry {
        if let old = try child(parent, found.name, isFolder: found.kind != .file, connection: found.connection) {
            // The same connection can point to another server now. Then nothing Finder has is right.
            if parent == 0, found.kind != .file, old.etag != found.etag { try remove(old.id, change: change) } else {
                let isSame = old.etag == found.etag && old.size == found.size && old.isWritable == found.isWritable && (old.isFolder || old.modified == found.modified)
                    && (found.shown == nil || old.shown.hasPrefix(found.shown!))
                if isSame { return old }
                let shown = found.shown == nil ? old.shown : try free(found.shown!, in: parent, except: old.id)
                try query("UPDATE items SET size = ?, modified = ?, etag = ?, writable = ?, shown = ?, fold = ?, change = ? WHERE id = ?",
                          [.int(found.size), .real(found.modified?.timeIntervalSince1970), .text(found.etag), .int(found.isWritable ? 1 : 0),
                           .text(shown), .text(FinderStore.fold(shown)), .int(change), .int(old.id)])
                if old.isWritable != found.isWritable { try passDown(from: old.id, change: change) }
                return try entry(old.id)!
            }
        }
        let shown = try free(found.shown ?? found.name, in: parent, except: nil)
        try query("INSERT INTO items (parent, kind, connection, name, shown, fold, size, modified, etag, writable, change) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                  [.int(parent), .int(Int64(found.kind.rawValue)), .text(found.connection), .text(found.name), .text(shown), .text(FinderStore.fold(shown)),
                   .int(found.size), .real(found.modified?.timeIntervalSince1970), .text(found.etag), .int(found.isWritable ? 1 : 0), .int(change)])
        return try entry(sqlite3_last_insert_rowid(handle))!
    }

    /// A name no neighbour has, such as "a 2.txt".
    func free(_ name: String, in parent: Int64, except id: Int64?) throws -> String {
        let base = (name as NSString).deletingPathExtension, ending = (name as NSString).pathExtension
        var candidate = name, number = 2
        while try !query("SELECT id FROM items WHERE parent = ? AND fold = ? AND deleted = 0", [.int(parent), .text(FinderStore.fold(candidate))], { $0.int(0) }).allSatisfy({ $0 == id }) {
            candidate = "\(base) \(number)" + (ending.isEmpty ? "" : ".\(ending)")
            number += 1
        }
        return candidate
    }

    static let below = """
        WITH RECURSIVE below(id) AS (SELECT id FROM items WHERE parent = ? AND deleted = 0
        UNION ALL SELECT items.id FROM items JOIN below ON items.parent = below.id WHERE items.deleted = 0)
        """

    func remove(_ id: Int64, change: Int64) throws {
        try query(Self.below + " UPDATE items SET deleted = 1, change = ? WHERE id IN below OR id = ?", [.int(id), .int(change), .int(id)])
    }

    /// Everything inside belongs to the same connection, and has the same switch.
    func passDown(from id: Int64, change: Int64) throws {
        guard let entry = try entry(id) else { return }
        try query(Self.below + " UPDATE items SET connection = ?, writable = ?, change = ? WHERE id IN below AND (connection <> ? OR writable <> ?)",
                  [.int(id), .text(entry.connection), .int(entry.isWritable ? 1 : 0), .int(change), .text(entry.connection), .int(entry.isWritable ? 1 : 0)])
    }
}
