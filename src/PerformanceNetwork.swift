import Foundation
import SQLite3

// Only completed proxy records for this device. No assumption about the originating process.
struct PerformanceNetwork {
    struct Entry {
        let seq: Int64
        let time: Date
        let key: Int
        let status: Int
        let duration: Double
        let upload: Int?
        let download: Int?
        let image: Bool
        let video: Bool
        let canRepeat: Bool
    }

    struct Summary: Encodable {
        var requests = 0
        var upload: Int?
        var download: Int?
        var images = 0
        var videos = 0
        var failures = 0
        var slow = 0
        var largestImage = 0
    }

    private(set) var entries: [Entry] = []
    private(set) var findings: [PerformanceFinding] = []
    private(set) var summary = Summary()
    var cursor: Int64 { entries.last?.seq ?? 0 }

    static let database = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/SimGrid/network-capture/requests.sqlite")

    static func read(device: String, after: Int64, since: Date, database: URL = database) -> [Entry] {
        guard FileManager.default.fileExists(atPath: database.path) else { return [] }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        sqlite3_busy_timeout(db, 80)
        let sql = """
            SELECT seq, json_extract(meta,'$.startedAt'), json_extract(meta,'$.method'),
              json_extract(meta,'$.url'), json_extract(meta,'$.status'), json_extract(meta,'$.durationMs'),
              json_extract(detail,'$.requestBody.bytes'), json_extract(detail,'$.responseBody.bytes'),
              json_extract(detail,'$.responseMediaType')
            FROM requests WHERE device=? AND seq>? AND json_extract(meta,'$.startedAt')>=?
              AND json_extract(meta,'$.kind') IN ('http','error')
              AND NOT coalesce(json_extract(meta,'$.mocked'),0)
              AND NOT coalesce(json_extract(meta,'$.websocket'),0)
              AND NOT coalesce(json_extract(meta,'$.eventStream'),0)
            ORDER BY seq LIMIT 600
            """
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_text(st, 1, device, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_int64(st, 2, after)
        sqlite3_bind_double(st, 3, since.timeIntervalSince1970)
        func text(_ i: Int32) -> String { sqlite3_column_text(st, i).map { String(cString: $0) } ?? "" }
        func bytes(_ i: Int32) -> Int? {
            guard sqlite3_column_type(st, i) == SQLITE_INTEGER else { return nil }
            let n = sqlite3_column_int64(st, i)
            return (0...1_000_000_000_000).contains(n) ? Int(n) : nil
        }
        var rows: [Entry] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let method = text(2)
            let url = text(3)
            let mime = text(8).lowercased()
            let status = Int(sqlite3_column_int(st, 4))
            let timestamp = sqlite3_column_double(st, 1)
            let ms = sqlite3_column_double(st, 5)
            guard timestamp.isFinite, ms.isFinite, ms >= 0, ms <= 1e10 else { continue }
            rows.append(Entry(seq: sqlite3_column_int64(st, 0), time: Date(timeIntervalSince1970: timestamp),
                              key: (method + " " + url).hashValue, status: status, duration: ms,
                              upload: bytes(6), download: bytes(7), image: mime.hasPrefix("image/"),
                              video: mime.hasPrefix("video/"), canRepeat: method == "GET" && !url.isEmpty && status != 206))
        }
        return rows
    }

    mutating func append(_ batch: [Entry]) {
        guard !batch.isEmpty else { return }
        let last = cursor
        entries.append(contentsOf: batch.filter { $0.seq > last })
        entries = Array(entries.suffix(600))
        summary = Summary()
        var groups: [Int: [Entry]] = [:]
        var hits: [String: PerformanceFinding] = [:]
        for r in entries.sorted(by: { $0.time < $1.time }) {
            func record(_ code: String, _ title: String, _ evidence: String, _ suggestion: String) {
                hits[code] = PerformanceFinding(code: code, time: r.time, title: title,
                    evidence: L("设备抓包") + " #\(r.seq) · " + evidence, suggestion: suggestion)
            }
            summary.requests += 1
            if let n = r.upload { summary.upload = (summary.upload ?? 0) + n }
            if let n = r.download { summary.download = (summary.download ?? 0) + n }
            if r.image {
                summary.images += 1
                summary.largestImage = max(summary.largestImage, r.download ?? 0)
            }
            if r.video { summary.videos += 1 }
            if r.status == 0 || r.status >= 400 { summary.failures += 1 }
            if r.duration >= 2000 {
                summary.slow += 1
                record("slow", L("慢请求"), "\(Int(r.duration)) ms", L("在抓包时间线检查等待和传输耗时。"))
            }
            if let n = r.download, n >= (r.image ? 2 : 5) * 1048576 {
                record(r.image ? "largeImage" : "largeBody", r.image ? L("大图响应") : L("大响应体"),
                       String(format: "%.1f MiB", Double(n) / 1048576), L("核对压缩、分页和媒体尺寸。"))
            }
            guard r.canRepeat else { continue }
            var group = groups[r.key, default: []].filter { r.time.timeIntervalSince($0.time) <= 10 }
            group.append(r)
            groups[r.key] = group
            if group.count >= 3 {
                record("repeat", L("相同 GET 请求频繁出现"), L("10 秒内 \(group.count) 次"), L("检查轮询、并发请求合并和缓存策略。"))
            }
            if group.filter({ $0.status == 0 || $0.status >= 400 }).count >= 3 {
                record("retry", L("疑似连续重试"), L("10 秒内至少 3 次失败"), L("检查重试上限和退避间隔。"))
            }
            if r.image && group.filter({ $0.image && $0.status == 200 && ($0.download ?? 0) > 0 }).count >= 2 {
                record("redownload", L("图片重复下载"), L("10 秒内多次返回完整图片"), L("检查轮询、并发请求合并和缓存策略。"))
            }
        }
        findings = Array(hits.values)
    }
}
