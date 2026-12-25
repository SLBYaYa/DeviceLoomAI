import Cocoa
import CoreImage
import IOSurface

@_silgen_name("SGLoadFrameworks") func SGLoadFrameworks() -> Bool
@_silgen_name("SGFetchBooted") func SGFetchBooted() -> NSArray?
@_silgen_name("SGFrameForSize") func SGFrameForSize(_ dev: AnyObject, _ width: Int32, _ height: Int32) -> AnyObject?

// Use the same display selection and clockwise rotation as the macOS preview.
private struct Panel: Decodable {
    struct List: Decodable { let displays: [Panel] }
    let nativeSize: [Int32]
    let uniqueId: String
    let currentOrientation: String
    let backlightState: String
    var turns: Int { ["rot0", "rot90", "rot180", "rot270"].firstIndex(of: currentOrientation) ?? 0 }

    static func active(_ data: Data) -> Panel? {
        guard let list = try? JSONDecoder().decode(List.self, from: data) else { return nil }
        let lit = list.displays.filter { ["activeOn", "activeDimmed"].contains($0.backlightState) }
        guard lit.count == 1, lit[0].nativeSize.count == 2 else { return nil }
        return lit[0]
    }

    func native(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        switch turns {
        case 1: return CGPoint(x: y, y: 1 - x)
        case 2: return CGPoint(x: 1 - x, y: 1 - y)
        case 3: return CGPoint(x: 1 - y, y: x)
        default: return CGPoint(x: x, y: y)
        }
    }
}

// One encoder per watched display. A slow consumer can never queue additional render jobs.
private final class Encoder {
    private let queue = DispatchQueue(label: "dashboard.jpeg", qos: .userInteractive)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private let lock = NSLock()
    private var pending: (CIImage, Int)?
    private var scheduled = false
    private var previous: Data?
    private var nextFrame = DispatchTime.now()

    func offer(_ image: CIImage, turns: Int = 0) {
        let start = lock.withLock {
            pending = (image, turns)
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        if DispatchTime.now() < nextFrame {
            queue.asyncAfter(deadline: nextFrame) { self.drain() }
            return
        }
        let next = lock.withLock {
            defer { pending = nil; scheduled = false }
            return pending
        }
        guard let (image, turns) = next else { return }
        nextFrame = .now() + .milliseconds(16)
        autoreleasepool {
            let rotated = image.oriented(forExifOrientation: [1, 6, 3, 8][turns])
            let scale = min(1, 1280 / max(rotated.extent.width, rotated.extent.height))
            let scaled = rotated.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let bounds = CGRect(x: 0, y: 0, width: floor(scaled.extent.width), height: floor(scaled.extent.height))
            guard let jpeg = context.jpegRepresentation(of: scaled.cropped(to: bounds), colorSpace: space,
                    options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.72]),
                  jpeg != previous else { return }
            previous = jpeg
            var size = UInt32(jpeg.count).bigEndian
            do {
                try FileHandle.standardOutput.write(contentsOf: Data(bytes: &size, count: 4))
                try FileHandle.standardOutput.write(contentsOf: jpeg)
            } catch { DispatchQueue.main.async { Preview.finish() } }
        }
    }
}

@main
struct Preview {
    private static var android: AndroidFramedPreview?
    private static var timer: DispatchSourceTimer?
    private static var term: DispatchSourceSignal?

    private static var monitor: Process?
    private static var onPanel: ((Panel) -> Void)?
    private static var currentPanel: Panel?
    private static var lastObservation: TimeInterval = 0

    private static func observePanels(id: String, helper: String) throws {
        let process = try DeviceTools.process("xcrun", ["simctl", "spawn", id, helper, "panels-watch"])
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        monitor = process
        DispatchQueue.global(qos: .userInitiated).async {
            var pending = Data()
            while true {
                let chunk = pipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let end = pending.firstIndex(of: 10) {
                    let panel = Panel.active(pending[..<end])
                    pending.removeSubrange(...end)
                    let timestamp = ProcessInfo.processInfo.systemUptime
                    DispatchQueue.main.async {
                        currentPanel = panel
                        if let panel { onPanel?(panel) }
                        lastObservation = timestamp
                    }
                }
            }
            DispatchQueue.main.async { currentPanel = nil }
        }
    }

    static func finish() -> Never {
        if let cancelInput {
            cancelInput()
            // Allow the channel worker to flush UP/CANCEL before the lease is released.
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
        }
        if let process = monitor, process.isRunning { process.terminate() }
        if let connection = android {
            android = nil
            Darwin.shutdown(connection.socket.fileDescriptor, SHUT_RDWR)
            if connection.process.isRunning { connection.process.terminate() }
            connection.cleanup()
        }
        exit(0)
    }

    private static func startAndroid(_ serial: String, asset: String) throws {
        let encoder = Encoder()
        let connection = try AndroidFramedPreview.start(serial: serial, server: URL(fileURLWithPath: asset), maxSize: 1280)
        android = connection
        let decoder = SGAndroidVideo { pixels in encoder.offer(CIImage(cvPixelBuffer: pixels)) }
        let parser = AndroidVideoFraming()
        DispatchQueue.global(qos: .userInteractive).async {
            defer { DispatchQueue.main.async { finish() } }
            while true {
                do {
                    let more = try autoreleasepool {
                        let data = connection.socket.availableData
                        if data.isEmpty { return false }
                        try parser.feed(data, output: decoder.feedAccessUnit)
                        return true
                    }
                    if !more { return }
                } catch { return }
            }
        }
    }

    private static func startSimulator(_ device: AnyObject, foldable: Bool) {
        let encoder = Encoder()
        let queue = DispatchQueue(label: "dashboard.framebuffer", qos: .userInteractive)
        let reader = SimulatorFramebuffer(queue: queue)
        var lastFrame: TimeInterval = 0
        var lastPanel: Panel?
        let startup = ProcessInfo.processInfo.systemUptime
        func submit(_ surface: IOSurface) {
            let panel = currentPanel
            if foldable && panel == nil { return }
            if let panel, (IOSurfaceGetWidth(surface) != panel.nativeSize[0] ||
                           IOSurfaceGetHeight(surface) != panel.nativeSize[1]) { return }
            lastFrame = ProcessInfo.processInfo.systemUptime
            lastPanel = panel
            encoder.offer(CIImage(ioSurface: surface), turns: panel?.turns ?? 0)
        }
        reader.onFrame = submit
        let clock = DispatchSource.makeTimerSource(queue: .main)
        clock.schedule(deadline: .now(), repeating: .milliseconds(75), leeway: .milliseconds(5))
        var reading = false
        func requestFrame() {
            guard !reading else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let panel = currentPanel
            if panel == nil && (foldable || (lastObservation == 0 && now - startup < 0.7)) { return }
            if now - lastFrame < 0.2 && lastPanel?.uniqueId == panel?.uniqueId && lastPanel?.turns == panel?.turns { return }
            let size = panel.map { ($0.nativeSize[0], $0.nativeSize[1]) } ?? (0, 0)
            reading = true
            queue.async {
                let frame = reader.read(device: device, size: size, now: now)
                DispatchQueue.main.async {
                    reading = false
                    if let frame { submit(frame as! IOSurface) }
                }
            }
        }
        // Start the first frame and panel changes as soon as the simulator reports
        // the display. The timer covers silent panels and missed notifications.
        onPanel = { panel in
            if lastPanel?.uniqueId != panel.uniqueId || lastPanel?.turns != panel.turns {
                requestFrame()
            }
        }
        clock.setEventHandler(handler: requestFrame)
        clock.resume()
        timer = clock
    }

    // The MCP peer owns the device lease for the entire lifetime of this input channel.
    // One contact at a time, in displayed coordinates. Each line is acknowledged
    // before the next is consumed. Lost clients cannot leave a finger held down.
    private static var cancelInput: (() -> Void)?
    private static func readInput(ready: @escaping () -> Bool,
                                  hidStalled: @escaping () -> Bool = { false },
                                  button: @escaping (String, @escaping (String) -> Void) -> Void,
                                  begin: @escaping (CGPoint, [Double]) -> Bool,
                                  move: @escaping (CGPoint) -> Void,
                                  end: @escaping (CGPoint, Bool, @escaping (String) -> Void) -> Void) {
        var last: CGPoint?
        var watchdog: DispatchWorkItem?
        func cancel() {
            watchdog?.cancel()
            if let point = last {
                last = nil
                end(point, true) { _ in }
            }
        }
        cancelInput = cancel
        func consume(_ line: String, reply: @escaping (String) -> Void) {
            if line == "ready" {
                let deadline = ProcessInfo.processInfo.systemUptime + 3.5
                func check() {
                    if ready() { reply("ok") }
                    else if ProcessInfo.processInfo.systemUptime >= deadline {
                        reply(hidStalled() ? "hid-timeout" : "unavailable")
                    }
                    else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { check() } }
                }
                // A transferred channel must not inherit the previous user's drag.
                if let point = last {
                    watchdog?.cancel()
                    last = nil
                    end(point, true) { result in
                        if result == "ok" { check() } else { reply("unavailable") }
                    }
                } else { check() }
                return
            }
            if ["home", "recents", "back"].contains(line) {
                guard last == nil else { reply("unavailable"); return }
                button(line, reply)
                return
            }
            let parts = line.split(separator: " ")
            let event = String(parts.first ?? "")
            let tap = Double(event) != nil
            let args = tap ? parts[...] : parts.dropFirst()
            let values = args.compactMap { Double($0) }
            guard values.count == args.count, [2,5].contains(values.count),
                  values.allSatisfy({ $0.isFinite }), values.prefix(2).allSatisfy({ (0...1).contains($0) }) else {
                reply("unavailable"); return
            }
            let point = CGPoint(x: values[0], y: values[1])
            if tap || event == "down" {
                guard last == nil, begin(point, values) else { reply("unavailable"); return }
                if tap {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(36)) { end(point, false, reply) }
                    return
                }
            } else {
                guard last != nil else { reply("unavailable"); return }
                if event == "up" || event == "cancel" {
                    watchdog?.cancel()
                    last = nil
                    end(point, event == "cancel", reply)
                    return
                }
                guard event == "move" else { reply("unavailable"); return }
                move(point)
            }
            last = point
            watchdog?.cancel()
            let timeout = DispatchWorkItem { cancel() }
            watchdog = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: timeout)
            reply("ok")
        }
        DispatchQueue.global(qos: .userInteractive).async {
            while let line = readLine() {
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async {
                    consume(line) { value in print(value); fflush(stdout); done.signal() }
                }
                done.wait()
            }
            DispatchQueue.main.async { finish() }
        }
    }

    private static func startInput(_ device: AnyObject, foldable: Bool) {
        let channel = SGTouchChannel(device: device)
        channel.prepare()
        var panel: Panel?
        onPanel = { current in
            if foldable && panel == nil { channel.displayUUID = current.uniqueId.uppercased() }
            channel.prepare()
        }
        func native(_ p: CGPoint) -> CGPoint { panel?.native(p.x, p.y) ?? p }
        readInput(ready: {
            guard let current = currentPanel else { return false }
            if foldable { channel.displayUUID = current.uniqueId.uppercased() }
            channel.prepare()
            return channel.readyForTouch && ProcessInfo.processInfo.systemUptime - lastObservation < 0.5
        }, hidStalled: {
            foldable && currentPanel != nil && !channel.readyForKeyboard &&
                ProcessInfo.processInfo.systemUptime - lastObservation < 0.5
        }, button: { name, reply in
            if name == "back" || !channel.pressHome(count: name == "recents" ? 2 : 1, completion: { reply("ok") }) {
                reply("unavailable")
            }
        }, begin: { point, _ in
            guard let current = currentPanel,
                  ProcessInfo.processInfo.systemUptime - lastObservation < 0.5 else { return false }
            panel = current
            if foldable { channel.displayUUID = current.uniqueId.uppercased() }
            channel.prepare()
            return channel.readyForTouch && channel.begin(at: native(point))
        }, move: { channel.move(to: native($0)) }, end: { point, _, reply in
            channel.end(at: native(point))
            panel = nil
            reply("ok")
        })
    }

    private static func startAndroidInput(_ serial: String) {
        let channel = AndroidTouchStream(serial: serial)
        channel.prepare()
        readInput(ready: { channel.prepare(); return channel.isReady }, button: { name, reply in
            let keys = ["home": 3, "back": 4, "recents": 187]
            guard let key = keys[name], channel.sendKeys([key], completion: { outcome in
                switch outcome {
                case .delivered: reply("ok")
                case .unavailable: reply("unavailable")
                case .uncertain: reply("uncertain")
                }
            }) else { reply("unavailable"); return }
        }, begin: { point, values in
            guard values.count == 5, values[2] > 0, values[3] > 0 else { return false }
            channel.prepare()
            return channel.begin(at: point, pixels: CGSize(width: values[2], height: values[3]),
                                 consoleRotation: values[4] == 1 ? 0 : nil)
        }, move: { channel.move(to: $0) }, end: { point, cancelled, reply in
            channel.finish(at: point, cancelled: cancelled) { result in
                switch result {
                case .delivered: reply("ok")
                case .unavailable: reply("unavailable")
                case .uncertain: reply("uncertain")
                }
            }
        })
    }

    static func main() throws {
        let args = CommandLine.arguments
        if args.count == 3, args[1] == "annotate" {
            // The host supplies a staging directory and a frame from its own preview.
            // Never pass guest text in arguments, file names or the process environment.
            struct Mark: Decodable {
                let x, y: Double
                let device, name, note, source: String
            }
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let split = data.firstIndex(of: 10),
                  let mark = try? JSONDecoder().decode(Mark.self, from: data.prefix(upTo: split)),
                  (0...1).contains(mark.x), (0...1).contains(mark.y),
                  let image = NSBitmapImageRep(data: data.suffix(from: split + 1))?.cgImage else { exit(2) }
            let annotation = IssueAnnotation(frame: image, point: CGPoint(x: mark.x, y: mark.y))
            print(try annotation.save(note: mark.note, device: mark.device, name: mark.name,
                                      root: URL(fileURLWithPath: args[2], isDirectory: true), source: mark.source))
            return
        }
        guard args.count == 4 else { exit(2) }
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { finish() }
        source.resume()
        term = source
        if args[1] == "android-tap" {
            startAndroidInput(args[2])
        } else if args[1] == "android" {
            try startAndroid(args[2], asset: args[3])
        } else {
            try observePanels(id: args[2], helper: args[3])
            guard SGLoadFrameworks(), let records = SGFetchBooted() as? [[String:Any]],
                  let item = records.first(where: { ($0["udid"] as? String) == args[2] }),
                  let device = item["dev"], let foldable = item["foldable"] as? Bool else { finish() }
            if args[1] == "tap" { startInput(device as AnyObject, foldable: foldable) }
            else { startSimulator(device as AnyObject, foldable: foldable) }
        }
        RunLoop.main.run()
    }
}
