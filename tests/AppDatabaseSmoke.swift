import Foundation
import SQLite3

@main struct AppDatabaseSmoke {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let group = root.appendingPathComponent("group", isDirectory: true)
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: false)
        let database = group.appendingPathComponent("cache-without-extension")
        var writer: OpaquePointer?
        guard sqlite3_open(database.path, &writer) == SQLITE_OK, let writer else {
            throw DeviceTools.failure("Could not create SQLite fixture")
        }
        defer { sqlite3_close(writer) }
        let script = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE "notes'archive" (id INTEGER PRIMARY KEY, "display name" TEXT, bytes BLOB);
        WITH RECURSIVE numbers(n) AS (VALUES(1) UNION ALL SELECT n + 1 FROM numbers WHERE n < 105)
        INSERT INTO "notes'archive" SELECT n, 'Row ' || n, x'010203' FROM numbers;
        UPDATE "notes'archive" SET "display name" = 'Literal 50% and a quote '' here' WHERE id = 105;
        """
        guard sqlite3_exec(writer, script, nil, nil, nil) == SQLITE_OK else {
            throw DeviceTools.failure("Could not write WAL fixture")
        }
        let device = AppDatabase.Device(id: "test", name: "Test", connection: .simulator("test"))
        let app = AppDatabase.Application(id: "test.fixture", name: "Fixture", containers: [("group.fixture", group)])
        let files = try AppDatabase.databases(app, on: device)
        guard files.map(\.title) == ["group.fixture / cache-without-extension"], let file = files.first else {
            throw DeviceTools.failure("Database discovery must include extensionless SQLite files and exclude WAL sidecars")
        }

        let original = try Data(contentsOf: database)
        let wal = URL(fileURLWithPath: database.path + "-wal")
        let originalWAL = try Data(contentsOf: wal)
        let session = try AppDatabase.Session(file: file)
        guard session.tables == ["notes'archive"] else { throw DeviceTools.failure("Database table not found") }
        let page = try session.page(table: "notes'archive", offset: 0, filter: "")
        let last = try session.page(table: "notes'archive", offset: 100, filter: "")
        let filtered = try session.page(table: "notes'archive", offset: 0, filter: "50% and a quote '")
        guard page.columns == ["id", "display name", "bytes"], page.rows.count == 100, page.hasMore,
              page.rows[0] == ["1", "Row 1", "[BLOB 3 B]"], last.rows.count == 5, !last.hasMore,
              filtered.rows.map({ $0[0] }) == ["105"],
              try Data(contentsOf: database) == original, try Data(contentsOf: wal) == originalWAL else {
            throw DeviceTools.failure("Read-only WAL preview, paging or literal filtering failed")
        }

        let unknown = root.appendingPathComponent("unknown.db")
        try Data(repeating: 42, count: 2048).write(to: unknown)
        do {
            _ = try AppDatabase.Session(file: .local(unknown, "unknown"))
            throw DeviceTools.failure("The reader accepted an unsupported file")
        } catch AppDatabase.OpenError.unreadable {}

        let unsupported = root.appendingPathComponent("unsupported.db")
        var plainWriter: OpaquePointer?
        guard sqlite3_open(unsupported.path, &plainWriter) == SQLITE_OK,
              sqlite3_exec(plainWriter, "CREATE TABLE fixture (id INTEGER)", nil, nil, nil) == SQLITE_OK else {
            throw DeviceTools.failure("Could not create unsupported-format fixture")
        }
        sqlite3_close(plainWriter)
        var header = try Data(contentsOf: unsupported)
        // The schema format is a 4-byte integer at offset 44. SQLite returns SQLITE_ERROR for 7.
        header.replaceSubrange(44..<48, with: [0, 0, 0, 7])
        try header.write(to: unsupported)
        do {
            _ = try AppDatabase.Session(file: .local(unsupported, "unsupported"))
            throw DeviceTools.failure("The reader accepted an unsupported SQLite schema format")
        } catch AppDatabase.OpenError.unreadable {}
        print("Verified app-group discovery, SQLite WAL reads, paging, literal filtering, BLOB display, unchanged source files and unsupported-format handling.")

        if (try? DeviceTools.process("sqlcipher", [])) != nil {
            let rawKey = "x'" + String(repeating: "a5", count: 32) + String(repeating: "6b", count: 16) + "'"
            let fixtures = [(3, "fixture'secret", 0), (4, "fixture'secret", 0), (4, rawKey, 32)]
            for (version, key, plainHeaderSize) in fixtures {
                let encrypted = root.appendingPathComponent("encrypted-\(version)-\(plainHeaderSize).db")
                let keyLiteral = "'" + key.replacingOccurrences(of: "'", with: "''") + "'"
                _ = try DeviceTools.run("sqlcipher", ["-batch", "-bail", "-init", "/dev/null", encrypted.path], input: Data("""
                PRAGMA key = \(keyLiteral);
                PRAGMA cipher_compatibility = \(version);
                \(plainHeaderSize > 0 ? "PRAGMA cipher_plaintext_header_size = \(plainHeaderSize);" : "")
                CREATE TABLE sample (id INTEGER PRIMARY KEY, result TEXT);
                INSERT INTO sample VALUES (1, 'cipher fixture');

                """.utf8))
                let source = try Data(contentsOf: encrypted)
                let encryptedFile = AppDatabase.File.local(encrypted, "fixture")
                do {
                    _ = try AppDatabase.Session(file: encryptedFile)
                    throw DeviceTools.failure("Encrypted fixture did not require a key")
                } catch AppDatabase.OpenError.unreadable {}
                if plainHeaderSize > 0 {
                    guard source.starts(with: Data("SQLite format 3\0".utf8)) else {
                        throw DeviceTools.failure("SQLCipher fixture did not retain a plaintext header")
                    }
                    do {
                        _ = try AppDatabase.Session(file: encryptedFile, key: "missing salt")
                        throw DeviceTools.failure("SQLCipher preview accepted an incomplete key")
                    } catch AppDatabase.OpenError.cipherSaltRequired {}
                }
                let opened = try AppDatabase.Session(file: encryptedFile, key: key, compatibility: version)
                guard opened.tables == ["sample"],
                      try opened.page(table: "sample", offset: 0, filter: "cipher").rows == [["1", "cipher fixture"]],
                      try Data(contentsOf: encrypted) == source else {
                    throw DeviceTools.failure("Read-only SQLCipher \(version) preview failed")
                }
            }
            print("Verified read-only SQLCipher 3 and 4, passphrase escaping and SQLCipher 4 with a 32-byte plaintext header.")
        }
    }
}
