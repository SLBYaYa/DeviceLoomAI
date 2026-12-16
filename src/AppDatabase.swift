import Foundation
import SQLite3
import Darwin

enum AppDatabase {
    enum Connection: Equatable {
        case simulator(String), android(String), exportOnly
    }

    struct Device: Equatable {
        let id: String
        let name: String
        let connection: Connection
    }

    struct Application {
        let id: String
        let name: String
        var containers: [(String, URL)] = []
    }

    enum File {
        case local(URL, String)
        case android(String, String, String)

        var title: String {
            switch self {
            case .local(_, let title): return title
            case .android(_, _, let path): return path
            }
        }
    }

    enum OpenError: LocalizedError {
        case unreadable, cipherUnavailable, cipherSaltRequired, cipherRejected

        var errorDescription: String? {
            switch self {
            case .unreadable: return L("数据库可能已加密或格式不兼容。SQLCipher 可用应用提供的开发密钥打开。")
            case .cipherUnavailable: return L("读取 SQLCipher 需要本机安装 SQLCipher CLI（brew install sqlcipher）。")
            case .cipherSaltRequired: return L("此文件保留了明文文件头。请使用 SQLCipher 4，并输入包含原始密钥和盐值的完整 x'…' 密钥（96 位十六进制）。")
            case .cipherRejected: return L("无法用该密钥读取数据库，请核对密钥、盐值和 SQLCipher 版本。")
            }
        }
    }

    struct Page {
        let columns: [String]
        let rows: [[String]]
        let hasMore: Bool
    }

    static let pageSize = 100
    private static let databaseSuffixes: Set<String> = ["sqlite", "sqlite3", "db", "db3", "database", "sqlcipher", "store"]
    private static let sqliteHeader = Data("SQLite format 3\0".utf8)

    static func applications(_ device: Device) throws -> [Application] {
        switch device.connection {
        case .exportOnly:
            return []
        case .simulator(let id):
            return try DeviceTools.simulatorApps(id).compactMap { bundle, details -> Application? in
                guard details["ApplicationType"] as? String == "User",
                      let data = details["DataContainer"] as? String else { return nil }
                let folders = [(L("应用"), containerURL(data))] +
                    (details["GroupContainers"] as? [String: String] ?? [:]).sorted { $0.key < $1.key }
                        .map { ($0.key, containerURL($0.value)) }
                return Application(id: bundle, name: (details["CFBundleDisplayName"] as? String)
                    ?? (details["CFBundleName"] as? String) ?? bundle, containers: folders)
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .android(let serial):
            let output = try DeviceTools.run("adb", ["-s", serial, "shell", "pm", "list", "packages", "-3"])
            return String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
                guard line.hasPrefix("package:") else { return nil }
                let id = String(line.dropFirst(8))
                guard id.range(of: #"^[A-Za-z][A-Za-z0-9_.]*$"#, options: .regularExpression) != nil else { return nil }
                return Application(id: id, name: id)
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    private static func containerURL(_ path: String) -> URL {
        if let url = URL(string: path), url.isFileURL { return url }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func databases(_ application: Application, on device: Device) throws -> [File] {
        switch device.connection {
        case .exportOnly:
            return []
        case .simulator:
            var seen = Set<URL>()
            return application.containers.flatMap { namespace, directory -> [File] in
                guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
                var result: [File] = []
                for case let file as URL in files {
                    guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]) else { continue }
                    if values.isDirectory == true && (values.isSymbolicLink == true || ["Caches", "tmp", "Preferences"].contains(file.lastPathComponent)) {
                        files.skipDescendants()
                        continue
                    }
                    guard values.isRegularFile == true, values.isSymbolicLink != true,
                          looksLikeDatabase(file), seen.insert(file.standardizedFileURL).inserted else { continue }
                    let directoryPath = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
                    let relative = file.path.hasPrefix(directoryPath) ? String(file.path.dropFirst(directoryPath.count)) : file.lastPathComponent
                    result.append(.local(file, namespace + " / " + relative))
                }
                return result
            }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .android(let serial):
            do {
                _ = try DeviceTools.run("adb", androidArgs(serial, application.id, ["pwd"]))
            } catch {
                throw DeviceTools.failure(L("无法读取此 Android 应用的数据。请选择开启调试的构建，或导入应用导出的 SQLite 文件。"))
            }
            let args = ["find", ".", "-maxdepth", "6", "-type", "f", "-print0"]
            let paths = try DeviceTools.run("adb", androidArgs(serial, application.id, args))
            return String(decoding: paths, as: UTF8.self).split(separator: "\0").map(String.init)
                .filter { path in
                    let url = URL(fileURLWithPath: path)
                    return (!isSidecar(url.lastPathComponent) && !path.components(separatedBy: "/").contains("..")) &&
                        (databaseSuffixes.contains(url.pathExtension.lowercased()) || path.hasPrefix("./databases/"))
                }.sorted().map { .android(serial, application.id, $0) }
        }
    }

    private static func isSidecar(_ name: String) -> Bool {
        ["-wal", "-shm", "-journal"].contains(where: name.hasSuffix)
    }

    private static func looksLikeDatabase(_ url: URL) -> Bool {
        guard !isSidecar(url.lastPathComponent) else { return false }
        return databaseSuffixes.contains(url.pathExtension.lowercased()) || hasSQLiteHeader(url)
    }

    private static func hasSQLiteHeader(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        return (try? file.read(upToCount: sqliteHeader.count)) == sqliteHeader
    }

    private static func androidArgs(_ serial: String, _ app: String, _ arguments: [String]) -> [String] {
        ["-s", serial, "shell", "-T"] + (["run-as", app] + arguments).map {
            "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
    }

    final class Session {
        let url: URL
        private let temporary: URL?
        let key: String?
        let compatibility: Int
        let tables: [String]

        init(file: File, key: String? = nil, compatibility: Int = 4) throws {
            self.key = key
            self.compatibility = compatibility
            switch file {
            case .local(let path, _):
                url = path
                temporary = nil
            case .android(let serial, let app, let path):
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DeviceLoom-DB-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                do {
                    url = try Self.copyAndroid(serial: serial, app: app, path: path, into: directory)
                } catch {
                    try? FileManager.default.removeItem(at: directory)
                    throw error
                }
                temporary = directory
            }
            do {
                tables = try Self.query(url, key: key, compatibility: compatibility,
                    sql: "SELECT name AS c0 FROM sqlite_schema WHERE type = 'table' AND substr(name, 1, 7) <> 'sqlite_' ORDER BY name COLLATE NOCASE")
                    .compactMap(\.first)
            } catch {
                if let temporary { try? FileManager.default.removeItem(at: temporary) }
                throw error
            }
        }

        deinit {
            if let temporary { try? FileManager.default.removeItem(at: temporary) }
        }

        func page(table: String, offset: Int, filter: String) throws -> Page {
            guard tables.contains(table) else { throw DeviceTools.failure(L("请先选择数据表。")) }
            let columns = try query("SELECT name AS c0, pk AS c1 FROM pragma_table_xinfo(\(Self.literal(table))) WHERE hidden <> 1 ORDER BY cid")
            guard !columns.isEmpty else { return Page(columns: [], rows: [], hasMore: false) }
            let names = columns.compactMap(\.first)
            let expressions = names.enumerated().map { index, name in
                let column = Self.identifier(name)
                return "CASE typeof(\(column)) WHEN 'blob' THEN printf('[BLOB %d B]', length(\(column))) ELSE substr(CAST(\(column) AS TEXT), 1, 2048) END AS c\(index)"
            }
            let keys = columns.filter { (Int($0[1]) ?? 0) > 0 }.sorted { (Int($0[1]) ?? 0) < (Int($1[1]) ?? 0) }
            let order = keys.isEmpty ? "" : " ORDER BY " + keys.map { Self.identifier($0[0]) }.joined(separator: ", ")
            let term = Self.literal(String(filter.prefix(200)))
            let clause = filter.isEmpty ? "" : " WHERE " + names.map {
                let column = Self.identifier($0)
                return "CASE WHEN typeof(\(column)) = 'blob' THEN 0 ELSE instr(lower(CAST(\(column) AS TEXT)), lower(\(term))) END > 0"
            }.joined(separator: " OR ")
            let rows = try query("SELECT \(expressions.joined(separator: ", ")) FROM \(Self.identifier(table))\(clause)\(order) LIMIT \(pageSize + 1) OFFSET \(max(0, offset))")
            return Page(columns: names, rows: Array(rows.prefix(pageSize)), hasMore: rows.count > pageSize)
        }

        private static func copyAndroid(serial: String, app: String, path: String, into directory: URL) throws -> URL {
            let local = directory.appendingPathComponent("snapshot.sqlite")
            let wal = URL(fileURLWithPath: local.path + "-wal")
            let journal = URL(fileURLWithPath: local.path + "-journal")
            let contents = [(path, local), (path + "-wal", wal), (path + "-journal", journal)]
            func metadata() -> [Data?] {
                contents.map { item in
                    try? DeviceTools.run("adb", androidArgs(serial, app, ["stat", "-c", "%s:%y", item.0]))
                }
            }
            let before = metadata()
            guard before[0] != nil else { throw DeviceTools.failure(L("该数据库已移除或不可读取，请刷新文件列表。")) }
            for (index, item) in contents.enumerated() where before[index] != nil {
                guard FileManager.default.createFile(atPath: item.1.path, contents: nil) else {
                    throw DeviceTools.failure(L("无法创建临时数据库副本。"))
                }
                let output = try FileHandle(forWritingTo: item.1)
                defer { try? output.close() }
                let process = try DeviceTools.process("adb", androidArgs(serial, app, ["cat", item.0]))
                process.standardInput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                process.standardOutput = output
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw DeviceTools.failure(L("数据库文件读取失败，请刷新重试。")) }
            }
            guard before == metadata() else { throw DeviceTools.failure(L("复制期间数据库仍在写入，请点刷新重试。")) }
            return local
        }

        private func query(_ sql: String) throws -> [[String]] {
            try Self.query(url, key: key, compatibility: compatibility, sql: sql)
        }

        private static func literal(_ text: String) -> String {
            "'" + text.replacingOccurrences(of: "\0", with: "").replacingOccurrences(of: "'", with: "''") + "'"
        }

        private static func identifier(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }

        private static func query(_ url: URL, key: String?, compatibility: Int, sql: String) throws -> [[String]] {
            if let key { return try cipherQuery(url, key: key, compatibility: compatibility, sql: sql) }
            guard let path = realpath(url.path, nil) else { throw DeviceTools.failure(L("找不到数据库文件。")) }
            defer { free(path) }
            var database: OpaquePointer?
            let status = sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
            defer { sqlite3_close(database) }
            guard status == SQLITE_OK, let database else { throw DeviceTools.failure(L("无法以只读方式打开数据库。")) }
            sqlite3_busy_timeout(database, 500)
            sqlite3_exec(database, "PRAGMA query_only = ON; PRAGMA trusted_schema = OFF;", nil, nil, nil)
            var milliseconds = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            return try withUnsafeMutablePointer(to: &milliseconds) { deadline in
                sqlite3_progress_handler(database, 2_000, { data in
                    DispatchTime.now().uptimeNanoseconds > data!.load(as: UInt64.self) ? 1 : 0
                }, deadline)
                defer { sqlite3_progress_handler(database, 0, nil, nil) }
                var statement: OpaquePointer?
                let prepared = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                guard prepared == SQLITE_OK, let statement else { throw databaseError(prepared, database) }
                var rows: [[String]] = []
                var step = sqlite3_step(statement)
                while step == SQLITE_ROW {
                    rows.append((0..<sqlite3_column_count(statement)).map { index in
                        guard let text = sqlite3_column_text(statement, index) else { return "NULL" }
                        return String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(statement, index))), as: UTF8.self)
                    })
                    step = sqlite3_step(statement)
                }
                guard step == SQLITE_DONE else { throw databaseError(step, database) }
                return rows
            }
        }

        private static func databaseError(_ code: Int32, _ database: OpaquePointer) -> Error {
            let message = String(cString: sqlite3_errmsg(database))
            switch code & 0xff {
            case SQLITE_NOTADB, SQLITE_CORRUPT, SQLITE_FORMAT: return OpenError.unreadable
            case SQLITE_ERROR where message == "unsupported file format": return OpenError.unreadable
            case SQLITE_INTERRUPT: return DeviceTools.failure(L("查询耗时过长，请缩小筛选范围。"))
            default: return DeviceTools.failure(message)
            }
        }

        private static func cipherQuery(_ url: URL, key: String, compatibility: Int, sql: String) throws -> [[String]] {
            guard !key.isEmpty, key.utf8.count <= 1024, !key.contains(where: { $0.isNewline || $0 == "\0" }) else {
                throw OpenError.cipherRejected
            }
            let plaintextHeader = hasSQLiteHeader(url)
            if plaintextHeader {
                guard compatibility == 4, key.range(of: #"^x'[0-9A-Fa-f]{96}'$"#, options: .regularExpression) != nil else {
                    throw OpenError.cipherSaltRequired
                }
            }
            guard let process = try? DeviceTools.process("sqlcipher", ["-batch", "-bail", "-readonly", "-init", "/dev/null",
                                                                      "-json", url.path]) else { throw OpenError.cipherUnavailable }
            let input = Pipe()
            let output = Pipe()
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let script = """
            .output /dev/null
            PRAGMA key = \(literal(key));
            PRAGMA cipher_compatibility = \(compatibility == 3 ? 3 : 4);
            \(plaintextHeader ? "PRAGMA cipher_plaintext_header_size = 32;" : "")
            PRAGMA query_only = ON;
            PRAGMA trusted_schema = OFF;
            .output stdout
            \(sql);
            """
            DispatchQueue.global(qos: .utility).async {
                try? input.fileHandleForWriting.write(contentsOf: Data((script + "\n").utf8))
                try? input.fileHandleForWriting.close()
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw OpenError.cipherRejected }
            if data.isEmpty { return [] }
            guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw OpenError.cipherRejected }
            return rows.map { row in
                (0..<row.count).map { index in
                    guard let value = row["c\(index)"], !(value is NSNull) else { return "NULL" }
                    return String(describing: value)
                }
            }
        }
    }
}
