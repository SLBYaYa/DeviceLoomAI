import Foundation
import SQLite3

@main
struct PerformanceSmoke {
    static let ios = PerformanceDevice(id: "sim", name: "QA <iOS>", kind: .simulator, target: "sim")
    static let android = PerformanceDevice(id: "android:qa", name: "QA Android", kind: .android, target: "qa")
    static let app = PerformanceApp(id: "org.example.app", pid: 41, name: "Example")
    static let second = PerformanceApp(id: "org.example.other", pid: 51, name: "Other")

    static func reading(_ t: Double, _ cpu: Double, _ rss: Double = 10, birth: UInt64 = 123) -> PerformanceReading {
        PerformanceReading(pid: 41, birth: birth, systemSeconds: t, cpuSeconds: cpu, rssMiB: rss, threads: 4)
    }

    static func parsing() throws {
        let apps = PerformanceSampler.simulatorApps("""
            20 0 com.apple.SpringBoard
            22 0 UIKitApplication:com.apple.mobile[12][rb-legacy]
            41 0 UIKitApplication:org.example.app[ab12][rb-legacy]
            - 0 UIKitApplication:org.exited[1234]
            """, [app.id: ["CFBundleDisplayName":"Example"]])
        precondition(apps.count == 3 && apps.first == app)
        let targets = PerformanceSampler.androidApps("""
            topResumedActivity=ActivityRecord{42 u0 org.example.app/.Home t23}
            package:org.example.other
            package:org.example.app
            system:org.example.other
            package:org.bad;name
            51 org.example.other
            42 org.example.app:service
            41 org.example.app
            33 org.bad;name
            """)
        precondition(targets.map(\.pid) == [41, 51])
        precondition(targets[1].system && !targets[0].system)
        let output = """
            100
            16384
            2.00 4.00
            41 (a process) name) S 0 0 0 0 0 0 0 0 0 0 75 50 0 0 0 0 4 0 123 0 640
            Window: Example
            Flags,IntendedVsync,FrameDeadline,FrameCompleted,
            0,500000000,510000000,525000000,
            0,1100000000,1116000000,1110000000,
            0,1100000000,1116000000,1109000000,
            0,1200000000,1216000000,1230000000,
            1,1300000000,1316000000,1320000000,
            0,1400000000,1416000000,9223372036854775807,
            0,1500000000,1516000000,0,
            """
        guard let parsed = PerformanceSampler.androidReading(output) else { fatalError("stat parser") }
        precondition(parsed.rssMiB == 10 && parsed.birth == 123 && parsed.threads == 4)
        let point = PerformanceSample(parsed, previous: reading(1, 0.25), time: Date())
        precondition(point.cpuPercent == 100 && point.frameCount == 2 && point.hwuiFPS == 2)
        precondition(point.missedDeadlines == 1 && point.p95FrameMS == 30)
        var later = reading(3, 1.75)
        later.frames = parsed.frames
        let idle = PerformanceSample(later, previous: parsed, time: Date())
        precondition(idle.hwuiFPS == nil && idle.cpuPercent == 50)
        precondition(PerformanceSampler.androidReading("permission denied") == nil)
        precondition(PerformanceSample(parsed, previous: nil, time: Date()).cpuPercent == nil)
        precondition(PerformanceSample(parsed, previous: reading(1, 0, birth: 12), time: Date()).cpuPercent == nil)
        print("Process discovery, CPU deltas, 16 KiB pages, frame deduplication and deadlines passed.")
    }

    static func diagnosticTests() throws {
        let base = Date(timeIntervalSince1970: 1000)
        var row = PerformanceTrack(device: ios)
        row.app = app
        for i in 0...45 {
            var current = PerformanceReading(pid: 41, birth: 3, systemSeconds: Double(i), cpuSeconds: Double(i) / 3,
                                             rssMiB: 20 + Double(i) * 2, threads: 8 + i / 2)
            current.readBytes = UInt64(i * 1024)
            current.writtenBytes = UInt64(i * 4096)
            row.accept(current, at: base.addingTimeInterval(Double(i)))
        }
        precondition(row.latest?.readKiBPerSec == 1 && row.latest?.writeKiBPerSec == 4)
        precondition(Set(row.diagnostics.findings.map(\.code)) == ["idle", "rss", "threads"])
        var markers = PerformanceDiagnostics()
        for count in [10, 26, 45] {
            markers.compareMarker(Array(row.samples.prefix(count)), now: base.addingTimeInterval(Double(count)))
        }
        precondition(markers.findings.first?.code == "markers")
        var other = PerformanceDiagnostics()
        other.lastInput = base.addingTimeInterval(40)
        other.inspect(row.samples)
        precondition(!other.findings.contains { $0.code == "idle" })
        other.backgroundSince = base
        other.inspect(row.samples)
        precondition(other.findings.contains { $0.code == "background" })
        other = PerformanceDiagnostics()
        row.accept(reading(46, 100, 220, birth: 9), at: base.addingTimeInterval(46))
        other.inspect(row.samples)
        precondition(other.findings.isEmpty && row.latest?.readKiBPerSec == nil)
        var p = PerformanceProbe()
        let mock = """
            topResumedActivity=ActivityRecord{abc u0 org.other/.Main t103}
            voltage: 3900
            current: -100000
            temperature: 310
            logs
            999.000 12 13 I am_anr: [0,41,org.example.app,0,reason]
            1001.000 12 13 I am_anr: [0,41,org.example.app2,0,reason]
            1002.000 12 13 I am_anr: [0,41,org.example.app,0,sensitive]
            1003.000 12 13 I am_crash: [0,41,org.example.app,0,sensitive]
            1004.000 12 13 I wm_activity_launch_time: [0,42,org.example.app/.Activity,1234]
            debug
            {"event":"stall","time":1002,"value":510,"path":"sensitive"}
            {"event":"cacheHit","time":1002.1,"value":1}
            {"event":"cacheMiss","time":1002.2,"value":1}
            {"event":"unknown","time":1002.3,"value":1}
            {"event":"crash","time":1002.3,"value":1}
            {"event":"preloadKiB","time":1002.4,"value":-1}
            {"event":"videoFirstFrame","time":1002.5,"value":1200}
            {"event":"hang","time":1200,"value":600}
            """
        p.parseAndroid(mock, app: app.id, since: base, now: base.addingTimeInterval(5))
        precondition(p.signals.map(\.kind) == [.anr, .crash, .activity, .stall, .cacheHit, .cacheMiss, .videoFirstFrame])
        precondition(p.background == true && p.batteryC == 31 && p.batteryMW == 390)
        row.diagnostics.ingest(p.signals)
        row.diagnostics.ingest(p.signals)
        precondition(row.diagnostics.signals.count == 7 && row.mediaMetrics.contains { $0.value.contains("50.0%") })
        precondition(row.launchMetrics.contains { $0.value == "1234.0 ms" })
        precondition(PerformanceProbe.launchTime("Status: ok\nLaunchState: COLD\nTotalTime: 930")?.kind == .cold)
        precondition(PerformanceProbe.launchTime("Status: ok\nLaunchState: WARM\nTotalTime: 480")?.kind == .warm)
        precondition(PerformanceProbe.launchTime("Status: ok\nLaunchState: HOT\nTotalTime: 128")?.kind == .hot)
        precondition(PerformanceProbe.launchTime("Status: ok\nTotalTime: 0") == nil)
        let dual = PerformanceSignal.debugLines("""
            {"time":1001,"event":"cacheHit","value":1,"seq":1}
            {"time":1001,"event":"cacheHit","value":1,"seq":2}
            """, since: base, now: base.addingTimeInterval(10))
        precondition(Set(dual.map(\.id)).count == 2)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = folder.appendingPathComponent("test.ips")
        try Data("{\"bundleID\":\"org.example.app\",\"bug_type\":\"309\"}\n{\"pid\": 41}".utf8).write(to: fixture)
        precondition(PerformanceProbe.crashReports(app: app, pids: [41], since: base, now: Date().addingTimeInterval(1), folder: folder).count == 1)
        precondition(PerformanceProbe.crashReports(app: app, pids: [42], since: base, now: Date().addingTimeInterval(1), folder: folder).isEmpty)
        let db = folder.appendingPathComponent("requests.sqlite")
        var handle: OpaquePointer?
        precondition(sqlite3_open(db.path, &handle) == SQLITE_OK)
        let sql = """
            CREATE TABLE requests(seq INTEGER PRIMARY KEY, device TEXT, meta TEXT, detail TEXT);
            INSERT INTO requests VALUES (1,'sim','{"kind":"http","status":200,"startedAt":1001,"durationMs":2421,"method":"GET","url":"https://secret.test/?cookie=sensitive"}',
                '{"responseMediaType":"image/jpeg","requestBody":{"bytes":10},"responseBody":{"bytes":2500000}}');
            INSERT INTO requests SELECT 2,device,meta,detail FROM requests WHERE seq=1;
            INSERT INTO requests SELECT 3,'another',meta,detail FROM requests WHERE seq=1;
            INSERT INTO requests SELECT 4,device,json_set(meta,'$.status',500),detail FROM requests WHERE seq=1;
            INSERT INTO requests SELECT 5,device,meta,detail FROM requests WHERE seq=4;
            INSERT INTO requests SELECT 6,device,meta,detail FROM requests WHERE seq=4;
            INSERT INTO requests SELECT 7,device,json_set(meta,'$.mocked',1),detail FROM requests WHERE seq=1;
            INSERT INTO requests SELECT 8,device,json_set(meta,'$.startedAt',999),detail FROM requests WHERE seq=1;
            """
        precondition(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        let batch = PerformanceNetwork.read(device: ios.id, after: 0, since: base, database: db)
        row.diagnostics.network.append(batch)
        row.diagnostics.network.append(batch)
        precondition(row.diagnostics.network.summary.upload == 50 && row.diagnostics.network.summary.failures == 3)
        precondition(Set(row.diagnostics.network.findings.map(\.code)) == ["slow","retry","repeat","redownload","largeImage"])
        let facts = PerformanceAnalysis.prompt(row)
        precondition(!facts.contains("sensitive") && !facts.contains(app.id) && !facts.contains(ios.name))
        row.diagnostics.assessment = "<b>example</b>"
        row.diagnostics.assessedAt = Date()
        let report = PerformanceReport([row])
        let json = String(decoding: try report.json(), as: UTF8.self)
        precondition(!json.contains("secret.test") && !json.contains("sensitive") && json.contains("largeImage"))
        precondition(report.html().contains("&lt;b&gt;example") && !report.html().contains("sensitive"))
        row.reset()
        precondition(row.diagnostics.allFindings.isEmpty && row.diagnostics.signals.isEmpty && row.diagnostics.assessment == nil)
        print("Diagnostic rules, launch states, Debug events, crash matching, proxy isolation, redaction and reset passed.")
    }

    static func report() throws {
        var track = PerformanceTrack(device: ios)
        track.app = app
        let start = Date()
        for i in 0...605 {
            track.accept(reading(Double(i), Double(i) / 5), at: start.addingTimeInterval(Double(i)))
        }
        track.accept(reading(606, 123, 60), at: start.addingTimeInterval(606))
        precondition(track.samples.count == 600 && track.events.count == 2)
        track.accept(reading(607, 1, birth: 456), at: start.addingTimeInterval(607))
        precondition(track.events.count == 3 && track.latest?.cpuPercent == nil)
        let report = PerformanceReport([track])
        let html = report.html()
        precondition(html.contains("QA &lt;iOS&gt;") && !html.contains("QA <iOS>"))
        precondition(html.contains("<svg") && html.contains("RSS MiB"))
        let data = try report.json()
        let root = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let devices = root["devices"] as! [[String: Any]]
        precondition((devices[0]["samples"] as! [Any]).count == 600)
        print("Bounded history, event markers, process restart and HTML/JSON export passed.")
    }

    @MainActor static func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        fatalError("Timed out waiting for samples")
    }

    @MainActor static func monitorTest() async throws {
        let monitor = PerformanceMonitor(list: { _ in [app, second] }, read: { _, app in
            let t = ProcessInfo.processInfo.systemUptime
            return PerformanceReading(pid: app.pid, birth: 123, systemSeconds: t, cpuSeconds: t / 4, rssMiB: 10, threads: 4)
        })
        var badges: [String: String] = [:]
        monitor.onBadges = { badges = $0 }
        monitor.setDevices([ios, android], preferred: android.id)
        monitor.start()
        try await waitUntil { monitor.tracks.allSatisfy { $0.samples.count >= 2 } }
        precondition(badges.count == 2 && monitor.selected?.id == android.id)
        monitor.mark()
        precondition(monitor.tracks.allSatisfy { $0.events.count == 1 })
        monitor.selection = ios.id
        monitor.choose(second, on: ios.id)
        try await waitUntil { monitor.selected?.latest?.pid == second.pid }
        precondition(monitor.tracks[1].events.count == 1 && monitor.selected?.events.isEmpty == true)
        monitor.stop()
        let count = monitor.selected!.samples.count
        try await Task.sleep(for: .milliseconds(1150))
        precondition(monitor.selected?.samples.count == count && badges.isEmpty)
        monitor.setDevices([ios])
        precondition(!monitor.tracks[1].online && monitor.tracks[1].latest == nil)
        monitor.reset()
        precondition(monitor.tracks.count == 1 && !monitor.hasData)
        monitor.start()
        try await waitUntil { monitor.hasData }
        monitor.stop()
        print("Concurrent monitoring, switching, marking, pausing, disconnect, clear and resume passed.")
    }

    @MainActor static func lateResultTest() async throws {
        let monitor = PerformanceMonitor(list: { _ in [app] }, read: { _, _ in
            Thread.sleep(forTimeInterval: 0.3)
            return reading(5, 1)
        })
        monitor.setDevices([ios])
        monitor.start()
        monitor.stop()
        try await Task.sleep(for: .milliseconds(600))
        precondition(!monitor.hasData && monitor.paused)
        let failed = PerformanceMonitor(list: { _ in [app] }, read: { device, _ in
            if device == ios { throw DeviceTools.failure("test failure") }
            return reading(5, 1)
        })
        failed.setDevices([ios, android])
        failed.start()
        try await waitUntil { failed.tracks[0].message != nil && failed.tracks[1].latest != nil }
        failed.stop()
        precondition(failed.tracks[0].samples.isEmpty && failed.tracks[0].message == "test failure")
        print("Stale results are dropped and a failing device does not block the other.")
    }

    @MainActor static func live(_ sim: String, _ serial: String) async throws {
        let monitor = PerformanceMonitor()
        monitor.setDevices([.init(id: sim, name: "iOS Simulator", kind: .simulator, target: sim),
                            .init(id: "android:" + serial, name: "Android", kind: .android, target: serial)])
        monitor.start()
        defer { monitor.stop() }
        try await waitUntil { monitor.tracks.allSatisfy { $0.samples.count >= 4 && $0.diagnostics.lastStorageCheck != .distantPast } }
        for track in monitor.tracks {
            let sample = track.samples.last!
            precondition(sample.cpuPercent != nil && sample.rssMiB > 0)
            print(track.device.name, "storage", track.diagnostics.storageMiB as Any, "I/O", sample.readKiBPerSec as Any, "samples", track.samples.count, "RSS", sample.rssMiB,
                  "CPU", sample.cpuPercent!, "HWUI frames", track.samples.compactMap(\.frameCount).reduce(0,+))
        }
    }

    @MainActor static func main() async throws {
        try parsing()
        try report()
        try diagnosticTests()
        try await monitorTest()
        try await lateResultTest()
        if CommandLine.arguments.count == 3 { try await live(CommandLine.arguments[1], CommandLine.arguments[2]) }
    }
}
