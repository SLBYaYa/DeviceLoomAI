import Foundation

struct LabPlan {
    var postures = true
    var rotate = false
    var steps: [LabStep]?
    var iterations = 1
    var apps: [String: String] = [:]
    var mode: String { steps == nil ? "Screen Inspector" : "AI Auto Test" }
}

@MainActor
final class LabRunner {
    let tile: SimTile
    let device: PerformanceDevice
    let folder: URL
    let plan: LabPlan
    let progress: (String) -> Void
    var connected: () -> Bool
    private var track: PerformanceTrack
    private var result: LabResult
    private var pose: String?
    private var orientation: String?
    private var requestedPose: String?
    private var requestedOrientation: String?
    private var settling = false
    private var hingeChanged = false
    private var orientationChanged = false
    private var freeRotation = false
    private var currentFrame: ScreenInspector.Frame?

    init(tile: SimTile, folder: URL, plan: LabPlan, connected: @escaping () -> Bool, progress: @escaping (String) -> Void) {
        self.tile = tile
        device = tile.labDevice
        self.plan = plan
        self.folder = folder
        self.connected = connected
        self.progress = progress
        result = LabResult(id: device.id, name: device.name)
        track = PerformanceTrack(device: device)
    }

    private func readSample() async {
        let device = device, appID = track.app?.id ?? plan.apps[device.id], previous = track.app
        do {
            let (app, reading) = try await Task.detached { () -> (PerformanceApp, PerformanceReading) in
                if let previous, let reading = try PerformanceSampler.read(device, previous) { return (previous, reading) }
                let apps = try PerformanceSampler.applications(device)
                guard let app = apps.first(where: { appID == nil || $0.id == appID }),
                      let sample = try PerformanceSampler.read(device, app) else {
                    throw DeviceTools.failure(L("没有可采样的运行中应用"))
                }
                return (app, sample)
            }.value
            track.app = app
            track.accept(reading, at: Date())
        } catch {
            result.performanceError = L("性能采样中断")
            track.previous = nil
        }
    }

    private func frame() async throws -> ScreenInspector.Frame {
        let device = device, foldable = tile.supportsFolding, pose = requestedPose
        defer { settling = false }
        var attempts = settling ? 4 : 1
        while true {
            try Task.checkCancellation()
            let frame = try await Task.detached {
                try ScreenInspector.capture(device, foldable: foldable, pose: pose)
            }.value
            attempts -= 1
            if !frame.isUniform || attempts == 0 { return frame }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    private func execute(_ action: LabStep) async throws {
        switch action {
        case .inspect:
            let snapshot = try await frame()
            currentFrame = snapshot
            if let requestedOrientation,
               (snapshot.image.width > snapshot.image.height) != (requestedOrientation != "portrait") {
                throw DeviceTools.failure(L("画面方向与目标不符，请检查应用是否支持旋转"))
            }
        case .tap(let text), .expect(let text):
            let tapping = action == .tap(text)
            for attempt in 0..<4 {
                let snapshot = try await frame()
                currentFrame = snapshot
                try Task.checkCancellation()
                if let point = try snapshot.locate(text, exact: tapping) {
                    if tapping {
                        try await tile.applyLabInput(.gesture(LabGesture(from: point, to: point, duration: 0.07, dragged: false)))
                        try await Task.sleep(for: .milliseconds(400))
                    }
                    return
                }
                if attempt < 3 { try await Task.sleep(for: .milliseconds(400)) }
            }
            throw DeviceTools.failure(L("未找到屏幕文本") + " · " + text)
        case .wait(let seconds): try await Task.sleep(for: .seconds(seconds))
        case .home:
            try await tile.applyLabInput(.navigation("home"))
            try await Task.sleep(for: .milliseconds(450))
        case .swipe(let direction):
            let x = direction == "left" ? 0.76 : direction == "right" ? 0.24 : 0.5
            let y = direction == "up" ? 0.76 : direction == "down" ? 0.24 : 0.5
            let gesture = LabGesture(from: CGPoint(x: x, y: y), to: CGPoint(x: 1-x, y: 1-y), duration: 0.34, dragged: true)
            try await tile.applyLabInput(.gesture(gesture))
            try await Task.sleep(for: .milliseconds(450))
        case .geometry(let key):
            if LabHinge.keys.contains(key) {
                let device = device
                try await Task.detached { try LabHinge.checkPanel(device, afterSwitch: false) }.value
                try Task.checkCancellation()
                // Re-dispatching an already settled angle can start a second panel transition.
                if requestedPose == key || (!hingeChanged && pose == key) {
                    requestedPose = key
                    return
                }
                requestedPose = nil
                hingeChanged = true
                try await tile.applyLabInput(.geometry(key))
                try await Task.detached { try LabHinge.checkPanel(device, afterSwitch: true) }.value
                requestedPose = key
                requestedOrientation = nil
            } else {
                orientationChanged = true
                try await tile.applyLabInput(.geometry(key))
                requestedOrientation = key
            }
            settling = true
        }
    }

    private func step(_ action: LabStep, number: Int, iteration: Int) async -> Bool {
        let start = ContinuousClock.now
        let context = [requestedPose, requestedOrientation].compactMap { $0 }.map { LabStep.geometry($0).label }
        let label = action == .inspect ? (context + [action.label]).joined(separator: " · ") : action.label
        var record = LabRecord(iteration: iteration, step: number, action: label, started: Date())
        currentFrame = nil
        do {
            try await execute(action)
            try Task.checkCancellation()
        } catch is CancellationError {
            result.cancelled = true
            return false
        } catch {
            record.failure = String(error.localizedDescription.prefix(400))
            // A geometry error can mean that the display is inactive or locked.
            if currentFrame == nil, connected(), !Task.isCancelled, action.needsFailureFrame {
                currentFrame = try? await frame()
            }
        }
        if let snapshot = currentFrame {
            record.resolution = snapshot.size
            if action == .inspect { record.findings = snapshot.findings }
            let name = UUID().uuidString + ".jpg"
            let url = folder.appendingPathComponent(name)
            do {
                try await Task.detached { try snapshot.save(to: url) }.value
                record.screenshot = name
            } catch { record.failure = [record.failure, error.localizedDescription].compactMap { $0 }.joined(separator: " · ") }
        }
        currentFrame = nil
        let elapsed = start.duration(to: .now).components
        record.seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        result.records.append(record)
        return record.failure == nil
    }

    private func prepareGeometry(_ steps: [LabStep]) async throws {
        let device = device
        let changesHinge = steps.contains { if case let .geometry(key) = $0 { return LabHinge.keys.contains(key) }; return false }
        if changesHinge {
            guard tile.supportsFolding else { throw DeviceTools.failure(L("此设备不支持折叠")) }
            pose = try await Task.detached { try LabHinge.read(device) }.value
        }
        if steps.contains(.geometry("portrait")) || steps.contains(.geometry("landscapeLeft")) {
            orientation = tile.isDeviceLandscape ? (tile.labTurns == 1 ? "landscapeRight" : "landscapeLeft") : "portrait"
            if device.kind == .android {
                let value = try await Task.detached {
                    try DeviceTools.run("adb", ["-s", device.target, "shell", "wm", "user-rotation"], timeout: 5)
                }.value
                freeRotation = String(decoding: value, as: UTF8.self).contains("free")
            }
        }
    }

    private func restore() async {
        guard connected() else { return }
        let device = device
        let commands = [hingeChanged && requestedPose != pose ? pose : nil, orientationChanged ? orientation : nil,
                        orientationChanged && freeRotation ? "freeRotation" : nil]
        for key in commands.compactMap({ $0 }) {
            do {
                try await tile.applyLabInput(.geometry(key))
                if LabHinge.keys.contains(key) {
                    try await Task.detached { try LabHinge.checkPanel(device, afterSwitch: true) }.value
                }
            }
            catch {
                result.error = L("恢复原屏幕状态失败") + " · " + String(error.localizedDescription.prefix(200))
            }
        }
    }

    func run() async -> LabResult {
        let steps = plan.steps ?? LabStep.screens(foldable: tile.supportsFolding, postures: plan.postures,
                                                  rotate: plan.rotate)
        var sampling: Task<Void, Never>?
        do {
            try Task.checkCancellation()
            try await prepareGeometry(steps)
            if plan.steps != nil {
                await readSample()
                sampling = Task {
                    while !Task.isCancelled && connected() {
                        do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
                        await readSample()
                    }
                }
            }
            scenarios: for iteration in 1...plan.iterations {
                for (index, action) in steps.enumerated() {
                    try Task.checkCancellation()
                    guard connected() else { throw DeviceTools.failure(L("设备已断开")) }
                    let count = (iteration - 1) * steps.count + index + 1
                    progress("\(count)/\(steps.count * plan.iterations) · " + action.label)
                    if !(await step(action, number: index + 1, iteration: iteration)) {
                        if plan.steps != nil || result.cancelled { break scenarios }
                        // A failed geometry change must not label a stale frame as the requested variant.
                        if case .geometry = action { break scenarios }
                    }
                }
            }
        } catch is CancellationError { result.cancelled = true }
        catch { result.error = String(error.localizedDescription.prefix(400)) }
        sampling?.cancel()
        await sampling?.value
        if sampling != nil, !Task.isCancelled, connected() { await readSample() }
        if hingeChanged || orientationChanged {
            progress(L("正在恢复屏幕"))
            // A cancelled run still has to restore the device.
            await Task { await self.restore() }.value
        }
        if !track.samples.isEmpty {
            if !Task.isCancelled {
                progress(L("性能分析"))
                track.diagnostics.assessment = await PerformanceAnalysis.generate(track)
                track.diagnostics.assessedAt = Date()
            }
            result.performance = PerformanceReport([track])
        }
        result.cancelled = result.cancelled || Task.isCancelled
        progress(result.status)
        return result
    }
}
