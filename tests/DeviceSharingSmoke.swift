import AppKit

// Runs without booting or claiming any connected device.
@main struct DeviceSharingSmoke {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let fileManager = FileManager.default
        let folder = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sidecars = folder.appendingPathComponent(".controllers")
        try fileManager.createDirectory(at: sidecars, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: folder) }
        let key = "android:test"
        let id = String(repeating: "a", count: 32)
        let fd = open(folder.appendingPathComponent(key).path, O_RDWR | O_CREAT, 0o600)
        precondition(fd >= 0)
        defer { close(fd) }
        precondition(DeviceControl.holder(key, in: folder) == nil)
        precondition(flock(fd, LOCK_EX | LOCK_NB) == 0)
        precondition(DeviceControl.holder(key, in: folder) == .external)
        let record = sidecars.appendingPathComponent(key)
        try "0:\(id)".write(to: record, atomically: true, encoding: .ascii)
        precondition(DeviceControl.holder(key, in: folder) == .external)
        try "\(getpid()):\(id)".write(to: record, atomically: true, encoding: .ascii)
        precondition(DeviceControl.holder(key, in: folder) == .ai(id))
        try "\(getpid()):\(id):tool".write(to: record, atomically: true, encoding: .ascii)
        precondition(DeviceControl.holder(key, in: folder) == .automation(id))
        try Data().write(to: sidecars.appendingPathComponent("stop-" + id))
        precondition(DeviceControl.holder(key, in: folder) == .returning)
        precondition(flock(fd, LOCK_UN) == 0)
        precondition(DeviceControl.holder(key, in: folder) == nil)

        let snapshot = SharingSnapshot(url: nil, control: true, paused: false, owners: [
            key: .init(id: "guest", guest: true), "local": .init(id: "browser", guest: false)
        ], viewers: [key: 2, "other": 1])
        precondition(snapshot.status(key, holder: .external) == .guest("guest"))
        precondition(snapshot.status("local", holder: .external) == .browser("browser"))
        precondition(snapshot.status("other", holder: nil) == .watching(1))
        precondition(snapshot.status("other", holder: .ai(id)) == .ai(id))
        precondition(snapshot.status("idle", holder: nil) == nil)
        let layer = CALayer()
        layer.anchorPoint = .zero
        layer.bounds.size = CGSize(width: 600, height: 300)
        let motion = DeviceMotion()
        motion.rotate(layer, from: CGSize(width: 180, height: 360), to: layer.bounds.size, turns: 1)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let spin = layer.animation(forKey: "deviceRotation") as! CAKeyframeAnimation
            let frames = spin.values as! [NSValue]
            precondition(!frames.isEmpty)
            let center = CGPoint(x: layer.bounds.midX, y: layer.bounds.midY)
            for frame in frames {
                let position = center.applying(CATransform3DGetAffineTransform(frame.caTransform3DValue))
                precondition(abs(position.x - center.x) < 0.001 && abs(position.y - center.y) < 0.001)
            }
        }
        let sharing = DeviceSharing()
        precondition(sharing.button.title == L("共享设备") && sharing.button.image != nil)
        print("Device control locks, handoff, badges and sharing button OK")
    }
}
