import Foundation
import Combine

struct PerformanceEvent: Encodable, Identifiable {
    let id = UUID()
    let time: Date
    let text: String
    let marker: Bool
}

struct PerformanceTrack: Identifiable {
    let device: PerformanceDevice
    var id: String { device.id }
    var apps: [PerformanceApp] = []
    var app: PerformanceApp?
    var online = true
    var message: String?
    var samples: [PerformanceSample] = []
    var events: [PerformanceEvent] = []
    var latest: PerformanceSample? { message == nil && online ? samples.last : nil }
    var previous: PerformanceReading?
    var processBirth: UInt64?
    var discover = true
    var retryAfter = Date.distantPast
    var generation = UUID()
    var diagnostics = PerformanceDiagnostics()

    mutating func reset() {
        diagnostics = PerformanceDiagnostics()
        processBirth = nil
        samples.removeAll()
        events.removeAll()
        invalidate()
    }

    mutating func invalidate() {
        generation = UUID()
        diagnostics.backgroundSince = nil
        diagnostics.analyzing = false
        diagnostics.launching = false
        diagnostics.nextCheck = .distantPast
        previous = nil
        retryAfter = .distantPast
    }

    mutating func log(_ message: String, at time: Date, marker: Bool = false) {
        events.append(.init(time: time, text: message, marker: marker))
        if events.count > 100 { events.removeFirst() }
    }

    mutating func accept(_ reading: PerformanceReading, at time: Date) {
        let sample = PerformanceSample(reading, previous: previous, time: time)
        if sample.cpuPercent == nil { diagnostics.markerFloors.removeAll() }
        if let processBirth, processBirth != reading.birth || samples.last?.pid != reading.pid {
            log(L("应用进程已重启"), at: time)
        } else if let previous {
            let change = Int((reading.rssMiB - previous.rssMiB).rounded(.down))
            if change >= 32 { log(L("常驻内存增加 \(change) MiB"), at: time) }
            if let cpu = sample.cpuPercent, cpu >= 80, (samples.last?.cpuPercent ?? 0) < 80 {
                log(L("CPU 达到 \(Int(cpu))%"), at: time)
            }
            if let missed = sample.missedDeadlines, missed >= 3 {
                log(L("\(missed) 帧未按时完成"), at: time)
            }
        }
        message = nil
        processBirth = reading.birth
        self.previous = reading
        samples.append(sample)
        diagnostics.inspect(samples)
        if samples.count > 600 { samples.removeFirst() }
        if let oldest = samples.first?.time { events.removeAll { $0.time < oldest } }
    }
}

@MainActor
final class PerformanceMonitor: ObservableObject {
    @Published private(set) var tracks: [PerformanceTrack] = []
    @Published var selection: String?
    @Published private(set) var paused = false
    @Published var showOnDevices = true { didSet { updateBadges() } }
    var onBadges: (([String: String]) -> Void)?
    var onClose: (() -> Void)?
    private var timer: Timer?
    private var pending = Set<String>()
    private var probing = Set<String>()
    private let probe: ((PerformanceTrack, Date, Bool) -> PerformanceProbe)?
    private let list: (PerformanceDevice) throws -> [PerformanceApp]
    private let read: (PerformanceDevice, PerformanceApp) throws -> PerformanceReading?

    convenience init() {
        self.init(list: PerformanceSampler.applications, read: PerformanceSampler.read, probe: PerformanceProbe.collect)
    }

    init(list: @escaping (PerformanceDevice) throws -> [PerformanceApp],
         read: @escaping (PerformanceDevice, PerformanceApp) throws -> PerformanceReading?,
         probe: ((PerformanceTrack, Date, Bool) -> PerformanceProbe)? = nil) {
        self.probe = probe
        self.list = list
        self.read = read
    }

    var selected: PerformanceTrack? { tracks.first { $0.id == selection } }
    var hasData: Bool { tracks.contains { !$0.samples.isEmpty } }

    func setDevices(_ devices: [PerformanceDevice], preferred: String? = nil) {
        let active = Set(devices.map(\.id))
        let old = tracks
        var next = devices.map { device -> PerformanceTrack in
            if var track = old.first(where: { $0.device == device }) {
                if !track.online {
                    track.online = true
                    track.diagnostics.since = Date()
                    track.discover = true
                    track.invalidate()
                }
                return track
            }
            return PerformanceTrack(device: device)
        }
        // Keep evidence for disconnected devices until the next reset.
        for var track in old where !active.contains(track.id) && !track.samples.isEmpty {
            track.online = false
            track.invalidate()
            next.append(track)
        }
        tracks = next
        if let preferred, active.contains(preferred) { selection = preferred }
        if selected == nil {
            selection = tracks.first { $0.device.kind != .iphone }?.id ?? tracks.first?.id
        }
        if timer != nil { sample(onlyNew: true) }
    }

    func start() {
        guard timer == nil else { return }
        if paused {
            for i in tracks.indices { tracks[i].diagnostics.since = Date() }
        }
        paused = false
        let clock = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        clock.tolerance = 0.1
        timer = clock
        RunLoop.main.add(clock, forMode: .common)
        sample()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        paused = true
        for index in tracks.indices {
            tracks[index].invalidate()
            tracks[index].discover = true
        }
        updateBadges()
    }

    deinit { timer?.invalidate() }

    func reset() {
        tracks.removeAll { !$0.online }
        for index in tracks.indices { tracks[index].reset() }
        if selected == nil { selection = tracks.first?.id }
        updateBadges()
        sample()
    }

    func mark() {
        let now = Date()
        for index in tracks.indices where tracks[index].latest != nil {
            let measurements = tracks[index].samples
            tracks[index].diagnostics.compareMarker(measurements, now: now)
            tracks[index].log(L("手动标记"), at: now, marker: true)
        }
    }

    func choose(_ app: PerformanceApp, on id: String) {
        guard let i = tracks.firstIndex(where: { $0.id == id }), app.id != tracks[i].app?.id else { return }
        tracks[i].reset()
        tracks[i].app = app
        tracks[i].message = nil
        tracks[i].discover = true
        updateBadges()
        sample()
    }

    func refresh() {
        for i in tracks.indices {
            tracks[i].invalidate()
            tracks[i].discover = true
        }
        sample()
    }

    private func updateBadges() {
        var labels = [String: String]()
        if showOnDevices && !paused {
            for track in tracks {
                if let last = track.latest {
                    let cpu = last.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "—"
                    labels[track.id] = "CPU \(cpu)  ·  \(Int(last.rssMiB.rounded())) MiB"
                }
            }
        }
        onBadges?(labels)
    }

    func input(on id: String) {
        guard !paused, let i = tracks.firstIndex(where: { $0.id == id }) else { return }
        tracks[i].diagnostics.lastInput = Date()
    }

    func measureLaunch() {
        guard let track = selected, let app = track.app, track.online, !paused, !track.diagnostics.launching,
              let index = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[index].diagnostics.launchError = nil
        tracks[index].diagnostics.launching = true
        tracks[index].diagnostics.lastInput = Date()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try PerformanceProbe.launch(track.device, app: app) }
            DispatchQueue.main.async {
                guard let self, let i = self.tracks.firstIndex(where: { $0.generation == track.generation }) else { return }
                self.tracks[i].diagnostics.launching = false
                switch result {
                case .success(let signal):
                    self.tracks[i].diagnostics.ingest([signal])
                    self.tracks[i].discover = true
                    self.tracks[i].retryAfter = .distantPast
                    self.sample()
                case .failure:
                    self.tracks[i].diagnostics.launchError = L("未取得启动耗时。请先在设备上退出应用，再重试。")
                }
            }
        }
    }

    func analyze() {
        guard let track = selected, !track.diagnostics.analyzing, !track.samples.isEmpty,
              let i = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[i].diagnostics.analyzing = true
        let snapshot = Date()
        Task { [weak self] in
            let result = await PerformanceAnalysis.generate(track)
            guard let self, let index = self.tracks.firstIndex(where: { $0.generation == track.generation }) else { return }
            self.tracks[index].diagnostics.assessment = result
            self.tracks[index].diagnostics.assessedAt = snapshot
            self.tracks[index].diagnostics.analyzing = false
        }
    }

    private func inspect(_ track: PerformanceTrack) {
        let now = Date()
        guard let probe, track.app != nil, track.diagnostics.nextCheck <= now,
              probing.insert(track.id).inserted else { return }
        let storage = now.timeIntervalSince(track.diagnostics.lastStorageCheck) >= 60
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = probe(track, track.diagnostics.since, storage)
            DispatchQueue.main.async {
                guard let self else { return }
                self.probing.remove(track.id)
                guard self.timer != nil, let i = self.tracks.firstIndex(where: { $0.generation == track.generation }) else { return }
                var d = self.tracks[i].diagnostics
                d.nextCheck = now.addingTimeInterval(4)
                d.checkedUntil = now
                if storage {
                    d.storageMiB = result.storageMiB
                    d.lastStorageCheck = now
                }
                d.container = result.container
                d.batteryC = result.batteryC
                d.batteryMW = result.batteryMW
                if track.device.kind == .android {
                    d.backgroundSince = result.background == true ? d.backgroundSince ?? now : nil
                }
                d.network.append(result.entries)
                d.ingest(result.signals)
                self.tracks[i].diagnostics = d
            }
        }
    }

    private func sample(onlyNew: Bool = false) {
        guard timer != nil else { return }
        for track in tracks where track.online && track.device.kind != .iphone &&
            (!onlyNew || track.previous == nil) && track.retryAfter <= Date() {
            guard pending.insert(track.id).inserted else { continue }
            let device = track.device
            let generation = track.generation
            let current = track.app
            let discover = track.discover
            DispatchQueue.global(qos: .utility).async { [weak self, list, read] in
                let result = Result { () -> ([PerformanceApp]?, PerformanceApp?, PerformanceReading?) in
                    let apps = discover ? try list(device) : nil
                    var target = current
                    if let apps {
                        target = current == nil ? apps.first : apps.first { $0.id == current?.id }
                    }
                    let value = try target.flatMap { try read(device, $0) }
                    return (apps, target, value)
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pending.remove(device.id)
                    guard self.timer != nil, let i = self.tracks.firstIndex(where: { $0.id == device.id }),
                          self.tracks[i].generation == generation else { return }
                    var row = self.tracks[i]
                    let now = Date()
                    do {
                        let (apps, target, value) = try result.get()
                        if let apps { row.apps = apps }
                        if let target { row.app = target }
                        // Re-resolve a reused macOS PID against this simulator before attributing it.
                        let reusedPID = device.kind == .simulator && !discover && row.processBirth != nil
                            && row.processBirth != value?.birth
                        if let value, !reusedPID {
                            row.accept(value, at: now)
                            row.discover = false
                        } else {
                            row.message = row.app == nil ? L("等待应用启动") : L("应用已退出，等待重新启动")
                        }
                    } catch {
                        row.message = String(error.localizedDescription.prefix(140))
                    }
                    if row.message != nil {
                        row.previous = nil
                        row.discover = true
                        row.retryAfter = now.addingTimeInterval(3)
                    }
                    self.tracks[i] = row
                    self.inspect(row)
                    self.updateBadges()
                }
            }
        }
    }
}
