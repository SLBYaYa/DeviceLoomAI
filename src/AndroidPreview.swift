import CoreVideo
import Darwin
import Foundation
import IOSurface

final class AndroidPreview {
    // Created and used on AppKit's main thread, including shutdown.
    private static let previews = NSHashTable<AndroidPreview>.weakObjects()
    private static let streamJobs = DispatchGroup()
    private static var shuttingDown = false

    static func stopAll(completion: @escaping () -> Void) {
        shuttingDown = true
        for preview in previews.allObjects { preview.stop() }
        // An unresponsive ADB daemon must not prevent the desktop from quitting.
        DispatchQueue.global(qos: .utility).async {
            _ = streamJobs.wait(timeout: .now() + 4)
            DispatchQueue.main.async(execute: completion)
        }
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

    private enum Transport { case framed, unlimited, timed }

    private struct Stream {
        let process: Process
        let pipe: FileHandle
        let mailbox: Mailbox
        let started: TimeInterval
        let transport: Transport
        var cleanup: (() -> Void)?

        func stop() {
            pipe.readabilityHandler = nil
            if transport == .framed { _ = Darwin.shutdown(pipe.fileDescriptor, SHUT_RDWR) }
            if process.isRunning { process.terminate() }
            if let cleanup { DispatchQueue.global(qos: .utility).async(group: streamJobs, execute: cleanup) }
        }
    }

    private let device: AndroidDevice
    private let decoderQueue = DispatchQueue(label: "SimGrid.AndroidVideo", qos: .userInteractive)
    private var stream: Stream?
    private var starting = false
    private var generation = 0
    private var preferUnlimited = true
    private var preferFramed = true
    private var retryAt: TimeInterval = 0
    private var lastVisible: TimeInterval = 0

    init(_ device: AndroidDevice) {
        self.device = device
        Self.previews.add(self)
    }

    // The tile calls this on the main thread. Only retain the newest decoded frame
    // so resizing the workbench never queues old frames for rendering.
    func update(now: TimeInterval, nativeSize: CGSize, takeFrame: Bool = true) -> Frame? {
        guard !Self.shuttingDown else { return nil }
        lastVisible = now
        if let stream, !stream.process.isRunning || (!stream.mailbox.hasFrame && now - stream.started > 2.5) {
            let wasLive = stream.mailbox.hasFrame
            stop()
            if !wasLive && stream.transport == .framed {
                preferFramed = false
                retryAt = now
            } else if !wasLive && stream.transport == .unlimited {
                preferUnlimited = false
                retryAt = now
            } else {
                retryAt = now + (wasLive ? 0.4 : 12)
            }
        }
        if stream == nil, !starting, now >= retryAt, nativeSize.width > 0, nativeSize.height > 0 {
            startInBackground(nativeSize: nativeSize)
        }
        return takeFrame ? stream?.mailbox.take() : nil
    }

    var isLive: Bool { stream?.mailbox.hasFrame == true }
    var deliversCompleteFrames: Bool { stream?.transport == .framed }

    func hide(now: TimeInterval, immediately: Bool = false) {
        if immediately { reconfigure(now: now) }
        else if stream != nil && now - lastVisible >= 0.8 { stop() }
    }

    func reconfigure(now: TimeInterval) {
        stop()
        retryAt = now
    }

    private func startInBackground(nativeSize: CGSize) {
        starting = true
        let attempt = generation
        let unlimited = preferUnlimited
        let wantsFramed = preferFramed
        Self.streamJobs.enter()
        decoderQueue.async { [weak self] in
            guard let self else { Self.streamJobs.leave(); return }
            let framed = wantsFramed ? self.startFramed(nativeSize: nativeSize) : nil
            let result: Result<Stream, Error> = framed.map(Result.success) ?? Result {
                try self.start(nativeSize: nativeSize, unlimited: unlimited)
            }
            DispatchQueue.main.async { [weak self] in
                defer { Self.streamJobs.leave() }
                self?.starting = false
                let now = ProcessInfo.processInfo.systemUptime
                guard let self, !Self.shuttingDown, self.generation == attempt, now - self.lastVisible < 0.8 else {
                    try? result.get().stop()
                    return
                }
                if wantsFramed && framed == nil { self.preferFramed = false }
                switch result {
                case let .success(stream): self.stream = stream
                case .failure: self.retryAt = now + 12
                }
            }
        }
    }

    private func startFramed(nativeSize: CGSize) -> Stream? {
        let server: URL?
#if SIMGRID_TESTING
        if let testServer = ProcessInfo.processInfo.environment["DEVICELOOM_TEST_SCRCPY"] {
            server = URL(fileURLWithPath: testServer)
        } else {
            server = Bundle.main.url(forResource: AndroidFramedPreview.asset, withExtension: nil)
        }
#else
        server = Bundle.main.url(forResource: AndroidFramedPreview.asset, withExtension: nil)
#endif
        guard let server else { return nil }
        let short = min(nativeSize.width, nativeSize.height), long = max(nativeSize.width, nativeSize.height)
        let maxSize = max(16, Int(min(long, 1728, long * 768 / short)) / 16 * 16)
        guard let connection = try? AndroidFramedPreview.start(serial: device.serial, server: server,
                                                               maxSize: maxSize) else { return nil }
        let mailbox = Mailbox()
        let decoder = SGAndroidVideo { mailbox.push($0) }
        let parser = AndroidVideoFraming()
        let queue = decoderQueue
        let process = connection.process
        connection.socket.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                if process.isRunning { process.terminate() }
                return
            }
            queue.sync {
                do { try parser.feed(data, output: decoder.feedAccessUnit) }
                catch {
                    handle.readabilityHandler = nil
                    if process.isRunning { process.terminate() }
                }
            }
        }
        return Stream(process: process, pipe: connection.socket, mailbox: mailbox,
                      started: ProcessInfo.processInfo.systemUptime, transport: .framed, cleanup: connection.cleanup)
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
                      started: ProcessInfo.processInfo.systemUptime, transport: unlimited ? .unlimited : .timed, cleanup: nil)
    }

    private func stop() {
        generation += 1
        stream?.stop()
        self.stream = nil
    }

    deinit { stop() }
}
