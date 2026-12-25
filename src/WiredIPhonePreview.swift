import AVFoundation
import CoreMediaIO
import CoreVideo
import ImageIO

final class WiredIPhonePreview {
    struct Frame {
        let pixels: CVPixelBuffer
        let turns: Int

        init(_ pixels: CVPixelBuffer, sample: CMSampleBuffer) {
            self.pixels = pixels
            let tag = (CMGetAttachment(sample, key: kCGImagePropertyOrientation, attachmentModeOut: nil) as? NSNumber)
                ?? (CVBufferCopyAttachment(pixels, kCGImagePropertyOrientation, nil) as? NSNumber)
            turns = WiredIPhone.displayTurns(tag)
        }
    }
    struct SourceIdentity {
        let id: String
        let name: String
    }

    static func sourceIndex(for phone: WiredIPhone, in sources: [SourceIdentity]) -> Int? {
        let serial = WiredIPhone.serialKey(phone.udid)
        if let exact = sources.firstIndex(where: { WiredIPhone.serialKey($0.id) == serial }) { return exact }
        // Recent CMIO devices expose an opaque UUID instead of the USB serial.
        // Require an unambiguous name in both the wired inventory and capture sources.
        guard phone.allowsCaptureNameMatch else { return nil }
        let names = sources.indices.filter { sources[$0].name == phone.name }
        return names.count == 1 ? names[0] : nil
    }

    private static let enableWiredSources: Bool = {
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var allow = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIOHardwarePropertyAllowScreenCaptureDevices),
                                             mScope: UInt32(kCMIOObjectPropertyScopeGlobal),
                                             mElement: UInt32(kCMIOObjectPropertyElementMain))
        var enabled: UInt32 = 1
        guard CMIOObjectSetPropertyData(system, &allow, 0, nil, 4, &enabled) == noErr else { return false }

        // CoreMediaIO discovers USB screens asynchronously. Prime the device list
        // and keep its listener alive so newly attached sources become visible.
        var devices = allow
        devices.mSelector = UInt32(kCMIOHardwarePropertyDevices)
        CMIOObjectAddPropertyListenerBlock(system, &devices, .main) { _, _ in }
        var count: UInt32 = 0
        if CMIOObjectGetPropertyDataSize(system, &devices, 0, nil, &count) == noErr, count > 0 {
            var used: UInt32 = 0
            var ids = [CMIOObjectID](repeating: 0, count: Int(count) / MemoryLayout<CMIOObjectID>.size)
            _ = ids.withUnsafeMutableBytes { buffer in
                CMIOObjectGetPropertyData(system, &devices, 0, nil, count, &used, buffer.baseAddress)
            }
        }
        return true
    }()

    private final class Capture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
        private let sessionQueue = DispatchQueue(label: "DeviceLoom.WiredPreview.Session", qos: .userInitiated)
        private let frameQueue = DispatchQueue(label: "DeviceLoom.WiredPreview.Frames", qos: .userInteractive)
        private let lock = NSLock()
        private var session: AVCaptureSession? // sessionQueue
        private var stopped = false
        private var frame: Frame?
        private var lastFrame: TimeInterval?
        let started: TimeInterval

        init(phone: WiredIPhone, now: TimeInterval) {
            started = now
            super.init()
            sessionQueue.async { self.start(phone) }
        }

        private var isStopped: Bool { lock.withLock { stopped } }

        private func start(_ phone: WiredIPhone) {
            let permission = AVCaptureDevice.authorizationStatus(for: .video)
            guard !isStopped, permission != .denied, permission != .restricted, enableWiredSources else {
                stop(); return
            }
            let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed,
                                                              position: .unspecified)
            let deadline = ProcessInfo.processInfo.systemUptime + 1.6
            while !isStopped && ProcessInfo.processInfo.systemUptime < deadline {
                let candidates = discovery.devices.filter { $0.modelID == "iOS Device" }
                let identities = candidates.map { SourceIdentity(id: $0.uniqueID, name: $0.localizedName) }
                if let index = sourceIndex(for: phone, in: identities),
                   WiredIPhone.serialKey(identities[index].id) == WiredIPhone.serialKey(phone.udid) || phone.isAttachedViaUSB {
                    if beginSession(for: candidates[index]) { return }
                    break
                }
                Thread.sleep(forTimeInterval: 0.10)
            }
            stop()
        }

        private func beginSession(for device: AVCaptureDevice) -> Bool {
            guard let input = try? AVCaptureDeviceInput(device: device), !isStopped else { return false }
            let session = AVCaptureSession()
            let video = AVCaptureVideoDataOutput()
            video.alwaysDiscardsLateVideoFrames = true
            video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            video.setSampleBufferDelegate(self, queue: frameQueue)
            guard session.canAddInput(input) else { return false }
            session.addInput(input)
            guard session.canAddOutput(video) else { return false }
            session.addOutput(video)
            self.session = session
            session.startRunning()
            return session.isRunning
        }

        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                           from connection: AVCaptureConnection) {
            guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer), CVPixelBufferGetIOSurface(pixels) != nil else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let latest = Frame(pixels, sample: sampleBuffer)
            lock.withLock {
                guard !stopped else { return }
                frame = latest
                lastFrame = now
            }
        }

        func read() -> (frame: Frame?, lastFrame: TimeInterval?, stopped: Bool) {
            lock.withLock {
                defer { frame = nil }
                return (frame, lastFrame, stopped)
            }
        }

        func stop() {
            let needsStop = lock.withLock {
                guard !stopped else { return false }
                stopped = true
                frame = nil
                return true
            }
            guard needsStop else { return }
            sessionQueue.async {
                self.session?.stopRunning()
                self.session = nil
            }
        }
    }

    private let phone: WiredIPhone
    private var capture: Capture?
    private var lastVisible: TimeInterval = 0
    private var retryAt: TimeInterval = 0

    init(_ phone: WiredIPhone) { self.phone = phone }

    // Called by the desktop's display timer. Never enqueue old video for rendering.
    func update(now: TimeInterval) -> (frame: Frame?, live: Bool) {
        lastVisible = now
        if let capture {
            let state = capture.read()
            let live = state.lastFrame.map { now - $0 < 2.0 } ?? false
            if !state.stopped && (live || (state.lastFrame == nil && now - capture.started < 4.0)) {
                return (state.frame, live)
            }
            stop()
            retryAt = now + (state.lastFrame == nil ? 8 : 0.5)
        }
        if now >= retryAt { capture = Capture(phone: phone, now: now) }
        return (nil, false)
    }

    func hide(now: TimeInterval, immediately: Bool = false) {
        if immediately { retryAt = now }
        if immediately || now - lastVisible >= 0.8 { stop() }
    }

    private func stop() {
        capture?.stop()
        capture = nil
    }

    deinit { stop() }
}
