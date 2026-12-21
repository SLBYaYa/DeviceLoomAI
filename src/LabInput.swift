import AppKit

enum LabHinge {
    static let keys = ["closed", "half-open", "open"]
    static var titles: [String] { [L("合上"), L("半开"), L("展开")] }
    static func index(_ key: String?) -> Int { keys.firstIndex(of: key ?? "") ?? -1 }

    // The managed Fold can show the swipe-only lock screen after a panel switch.
    // Never dismiss an existing lock, a secure keyguard, or a physical device's lock screen.
    static func checkPanel(_ device: PerformanceDevice, afterSwitch: Bool) throws {
        guard device.kind == .android, device.target.hasPrefix("emulator-"),
              ManagedAndroid.Profile.matching(device.name) == .fold else { return }
        let prefix = ["-s", device.target, "shell"]
        func state() throws -> Set<String> {
            let data = try DeviceTools.run("adb", prefix + ["dumpsys", "window", "policy"], timeout: 5)
            return Set(String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init))
        }
        let policy = try state()
        let locked = DeviceTools.failure(L("请先解锁折叠模拟器，再重新运行测试"))
        if policy.contains("showing=false") && !policy.contains("showing=true") { return }
        guard afterSwitch, policy.contains("showing=true"), policy.contains("secure=false"),
              !policy.contains("secure=true") else { throw locked }
        _ = try DeviceTools.run("adb", prefix + ["wm", "dismiss-keyguard"], timeout: 5)
        for _ in 0..<8 {
            Thread.sleep(forTimeInterval: 0.25)
            let next = try state()
            if next.contains("showing=false") && !next.contains("showing=true") { return }
        }
        throw locked
    }

    static func read(_ device: PerformanceDevice) throws -> String {
        let angle: Double?
        if device.kind == .android {
            let data = try DeviceTools.run("adb", ["-s", device.target, "emu", "sensor", "get", "hinge-angle0"], timeout: 5)
            angle = String(decoding: data, as: UTF8.self).split(separator: "=").dropFirst().first?
                .split(whereSeparator: \.isWhitespace).first.flatMap { Double($0) }
        } else if let helper = Bundle.main.url(forResource: "simgrid-fold", withExtension: nil) {
            let args = ["simctl", "spawn", device.target, helper.path, "hinge", "180"]
            let data: Data
            do { data = try DeviceTools.run("xcrun", args, timeout: 5) }
            catch where error.localizedDescription.contains("delivered no hinge sample") {
                // Only the cover uniquely identifies a posture without an angle.
                if let cover = try? SimTile.readSimulatorPanel(device.target, foldable: true),
                   cover.primary == true {
                    Thread.sleep(forTimeInterval: 0.25)
                    if let next = try? SimTile.readSimulatorPanel(device.target, foldable: true),
                       next.primary == true, next.displayId == cover.displayId { return "closed" }
                }
                data = try DeviceTools.run("xcrun", args, timeout: 5)
            }
            struct Reading: Decodable { let angleDegrees: Double?; let angleValid: Bool }
            let value = try JSONDecoder().decode(Reading.self, from: data)
            angle = value.angleValid ? value.angleDegrees : nil
        } else { angle = nil }
        guard let angle, angle.isFinite else { throw DeviceTools.failure(L("无法读取当前折叠姿态")) }
        return angle <= 5 ? "closed" : angle >= 175 ? "open" : "half-open"
    }
}

enum LabInput {
    case gesture(LabGesture)
    case keyboard(DeviceKeyboard.Action)
    case navigation(String)
    case geometry(String)
}

// Transport normalized visual coordinates, independent of the source screen's native orientation.
struct LabGesture {
    let from, to: CGPoint
    let duration: Double
    let dragged: Bool

    static func rotate(_ point: CGPoint, by turns: Int) -> CGPoint {
        switch (turns % 4 + 4) % 4 {
        case 1: return CGPoint(x: 1 - point.y, y: point.x)
        case 2: return CGPoint(x: 1 - point.x, y: 1 - point.y)
        case 3: return CGPoint(x: point.y, y: 1 - point.x)
        default: return point
        }
    }

    func rotated(by turns: Int) -> Self {
        Self(from: Self.rotate(from, by: turns), to: Self.rotate(to, by: turns),
             duration: min(5, max(0.05, duration)), dragged: dragged)
    }

    @MainActor func play(on digitizer: SGTouchChannel) async throws {
        guard digitizer.begin(at: from) else { throw DeviceTools.failure(L("请等待设备画面加载后重试")) }
        var point = from
        defer { digitizer.end(at: point) }
        let frames = dragged ? max(2, Int(duration * 60)) : 1
        for i in 1...frames {
            try await Task.sleep(for: .seconds(duration / Double(frames)))
            if dragged {
                let t = CGFloat(i) / CGFloat(frames)
                point = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
                digitizer.move(to: point)
            }
        }
    }
}

extension SimTile {
    var labDevice: PerformanceDevice {
        PerformanceDevice(id: inventoryKey, name: deviceName, kind: android == nil ? .simulator : .android, target: udid)
    }

    func applyLabInput(_ event: LabInput) async throws {
        try Task.checkCancellation()
        guard !geometryAction, wiredIPhone == nil else { throw DeviceTools.failure(L("设备正在切换屏幕")) }
        if case let .geometry(key) = event {
            guard supportsFolding || !LabHinge.keys.contains(key) else { throw DeviceTools.failure(L("此设备不支持折叠")) }
            try await changeLabGeometry(key)
            try await Task.sleep(for: .milliseconds(550))
            return
        }
        let lease = try DeviceTools.Lease(inventoryKey)
        defer { withExtendedLifetime(lease) {} }
        let target = udid, phone = android
        onPerformanceInput?()
        switch event {
        case let .gesture(gesture):
            if let phone {
                try await Task.detached {
                    guard let size = try phone.viewport()?.size, size.width > 0, size.height > 0 else {
                        throw DeviceTools.failure(L("无法读取 Android 屏幕。"))
                    }
                    try phone.gesture(from: gesture.from, to: gesture.to, dragged: gesture.dragged,
                                      duration: gesture.duration, pixels: size)
                }.value
            } else {
                guard let channel = labDigitizer else { throw DeviceTools.failure(L("请等待设备画面加载后重试")) }
                // A Duo can already show the new panel while its HID target is still registering.
                // Off-screen tiles do not tick continuously, so prepare the target here as well.
                if foldable && !readyForTouch {
                    if let panel = try await Task.detached(operation: {
                        try SimTile.readSimulatorPanel(target, foldable: true)
                    }).value { showPanel(panel) }
                }
                let deadline = ContinuousClock.now.advanced(by: .seconds(4))
                while !readyForTouch && ContinuousClock.now < deadline {
                    channel.prepare()
                    try await Task.sleep(for: .milliseconds(70))
                }
                guard readyForTouch else { throw DeviceTools.failure(L("请等待设备画面加载后重试")) }
                try Task.checkCancellation()
                try await gesture.rotated(by: -labTurns).play(on: channel)
            }
        case let .keyboard(action):
            if let channel = labDigitizer, channel.readyForKeyboard, action.sendDirect(to: channel) { return }
            try await Task.detached { try action.send(to: target, android: phone) }.value
        case let .navigation(key):
            if let channel = labDigitizer, channel.readyForKeyboard {
                let sent: Bool = await withCheckedContinuation { completion in
                    if !channel.pressHome(count: key == "home" ? 1 : 2, completion: { completion.resume(returning: true) }) {
                        completion.resume(returning: false)
                    }
                }
                if sent { return }
            }
            try await Task.detached {
                if let phone { try phone.keyboard(["keyevent", key == "home" ? "KEYCODE_HOME" : "KEYCODE_APP_SWITCH"]) }
                else { try DeviceTools.simulatorNavigation(key, device: target) }
            }.value
        case .geometry: break
        }
    }
}
