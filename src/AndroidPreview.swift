import CoreVideo
import Foundation
import IOSurface

final class AndroidPreview {
    // Created and used on AppKit's main thread, including shutdown.
    private static let previews = NSHashTable<AndroidPreview>.weakObjects()
    private static var shuttingDown = false

    static func stopAll() {
        shuttingDown = true
        for preview in previews.allObjects { preview.stop() }
    }

    struct Frame {
        let pixels: CVPixelBuffer
        let surface: IOSurfaceRef

        var width: Int { CVPixelBufferGetWidth(pixels) }
        var height: Int { CVPixelBufferGetHeight(pixels) }
    }

    private final class Mailbox {
        private let lock = NSLock()
        private var frame: Frame?
        private var received = false

        func push(_ pixels: CVPixelBuffer) {
            guard let surface = CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue() else { return }
            lock.withLock {
                frame = Frame(pixels: pixels, surface: surface)
                received = true
            }
        }

        func take() -> Frame? { lock.withLock { defer { frame = nil }; return frame } }
        var hasFrame: Bool { lock.withLock { received } }
    }

    private struct Stream {
        let process: Process
        let pipe: FileHandle
        let mailbox: Mailbox
        let started: TimeInterval
        let unlimited: Bool

        func stop() {
            pipe.readabilityHandler = nil
            if process.isRunning { process.terminate() }
        }
    }

    private let device: AndroidDevice
    private let decoderQueue = DispatchQueue(label: "SimGrid.AndroidVideo", qos: .userInteractive)
    private var stream: Stream?
    private var starting = false
    private var generation = 0
    private var preferUnlimited = true
    private var retryAt: TimeInterval = 0
    private var lastVisible: TimeInterval = 0

    init(_ device: AndroidDevice) {
        self.device = device
        Self.previews.add(self)
    }

    // The tile calls this on the main thread. Only retain the newest decoded frame
    // so resizing the workbench never queues old frames for rendering.
    func update(now: TimeInterval, nativeSize: CGSize) -> Frame? {
        guard !Self.shuttingDown else { return nil }
        lastVisible = now
        if let stream, !stream.process.isRunning || (!stream.mailbox.hasFrame && now - stream.started > 2.5) {
            let wasLive = stream.mailbox.hasFrame
            stop()
            if !wasLive && stream.unlimited {
                preferUnlimited = false
                retryAt = now
            } else {
                retryAt = now + (wasLive ? 0.4 : 12)
            }
        }
        if stream == nil, !starting, now >= retryAt, nativeSize.width > 0, nativeSize.height > 0 {
            startInBackground(nativeSize: nativeSize)
        }
        return stream?.mailbox.take()
    }

    var isLive: Bool { stream?.mailbox.hasFrame == true }

    func hide(now: TimeInterval) {
        if stream != nil && now - lastVisible >= 0.8 { stop() }
    }

    func reconfigure(now: TimeInterval) {
        stop()
        retryAt = now
    }

    private func startInBackground(nativeSize: CGSize) {
        starting = true
        let attempt = generation
        let unlimited = preferUnlimited
        decoderQueue.async { [weak self] in
            guard let self else { return }
            let result = Result { try self.start(nativeSize: nativeSize, unlimited: unlimited) }
            DispatchQueue.main.async { [weak self] in
                self?.starting = false
                let now = ProcessInfo.processInfo.systemUptime
                guard let self, !Self.shuttingDown, self.generation == attempt, now - self.lastVisible < 0.8 else {
                    try? result.get().stop()
                    return
                }
                switch result {
                case let .success(stream): self.stream = stream
                case .failure: self.retryAt = now + 12
                }
            }
        }
    }

    private func start(nativeSize: CGSize, unlimited: Bool) throws -> Stream {
        let scale = min(1, 768 / min(nativeSize.width, nativeSize.height),
                        1728 / max(nativeSize.width, nativeSize.height))
        let width = max(2, Int(nativeSize.width * scale) / 2 * 2)
        let height = max(2, Int(nativeSize.height * scale) / 2 * 2)
        // Shell v2 separates stdout from stderr even without a PTY, and forwards
        // disconnect to the guest process. Legacy exec-out left encoders running.
        let process = try DeviceTools.process("adb", ["-s", device.serial, "shell", "-T", "screenrecord",
                                                      "--output-format=h264", "--size", "\(width)x\(height)", "--bit-rate", "8000000",
                                                      "--time-limit", unlimited ? "0" : "180", "-"])
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let mailbox = Mailbox()
        let decoder = SGAndroidVideo { mailbox.push($0) }
        let queue = decoderQueue
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        reader.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            // Do not queue bytes unboundedly while a device produces frames faster than we can decode.
            queue.sync { decoder.feed(data) }
        }
        return Stream(process: process, pipe: reader, mailbox: mailbox,
                      started: ProcessInfo.processInfo.systemUptime, unlimited: unlimited)
    }

    private func stop() {
        generation += 1
        stream?.stop()
        self.stream = nil
    }

    deinit { stop() }
}
