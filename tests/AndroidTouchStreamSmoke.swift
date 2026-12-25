import Cocoa

@main struct AndroidTouchStreamSmoke {
    @MainActor static func main() async throws {
        let stream = AndroidTouchStream(serial: "test-device")
        let mode = ProcessInfo.processInfo.environment["ANDROID_TOUCH_TEST_MODE"]
        let size = CGSize(width: 100, height: 200)
        let point = CGPoint(x: 0.25, y: 0.5)
        let landscape = CGSize(width: size.height, height: size.width)
        precondition(AndroidTouchStream.pixels(point, in: size, rotation: 0) == (25, 100))
        precondition(AndroidTouchStream.pixels(point, in: landscape, rotation: 1) == (49, 50))
        precondition(AndroidTouchStream.pixels(point, in: size, rotation: 2) == (74, 99))
        precondition(AndroidTouchStream.pixels(point, in: landscape, rotation: 3) == (50, 149))
        precondition(AndroidTouchStream.pixels(CGPoint(x: 1, y: -0.1), in: landscape, rotation: 3) == (0, 0))
        guard !stream.begin(at: .zero, pixels: size) else {
            throw DeviceTools.failure("A contact started before the shell was ready")
        }
        stream.prepare()
        if mode == "unsupported" {
            try await Task.sleep(for: .milliseconds(250))
            guard !stream.begin(at: .zero, pixels: size) else {
                throw DeviceTools.failure("Unsupported shell did not leave the fallback path available")
            }
            return
        }
        for _ in 0..<200 where !stream.isReady {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Without a console even a rotated emulator must use logical shell coordinates.
        guard stream.begin(at: point, pixels: size, consoleRotation: 1),
              !stream.begin(at: .zero, pixels: size) else {
            throw DeviceTools.failure("The stream did not enforce one active pointer")
        }
        stream.move(to: CGPoint(x: 0.6, y: 0.7))
        let outcome = await withCheckedContinuation { continuation in
            stream.finish(at: CGPoint(x: 1, y: -0.1)) { continuation.resume(returning: $0) }
        }
        if mode == "lost" {
            guard outcome == .uncertain, !stream.isReady else {
                throw DeviceTools.failure("A lost acknowledgment must never cause a duplicate tap")
            }
            return
        }
        guard outcome == .delivered, stream.begin(at: CGPoint(x: 0.1, y: 0.2), pixels: size) else {
            throw DeviceTools.failure("The shell did not complete or reuse the first contact")
        }
        let cancellation = await withCheckedContinuation { continuation in
            stream.finish(at: CGPoint(x: 0.1, y: 0.2), cancelled: true) { continuation.resume(returning: $0) }
        }
        guard cancellation == .delivered else { throw DeviceTools.failure("Cancel did not reach the shell") }
        let keys = await withCheckedContinuation { continuation in
            if !stream.sendKeys([29, 30, 67], completion: { continuation.resume(returning: $0) }) {
                continuation.resume(returning: .unavailable)
            }
        }
        guard keys == .delivered else { throw DeviceTools.failure("The persistent shell did not handle keyboard input") }
        stream.suspend()
        precondition(!stream.isReady && !stream.begin(at: .zero, pixels: size))
        stream.prepare()
        stream.suspend() // a late callback must not resurrect the old shell
        stream.prepare()
        for _ in 0..<200 where !stream.isReady { try await Task.sleep(for: .milliseconds(10)) }
        precondition(stream.isReady)
        stream.suspend()
    }
}
