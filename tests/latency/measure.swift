import Cocoa
import CoreMedia
import ScreenCaptureKit

private func failure(_ message: String) -> NSError {
    NSError(domain: "SimGrid latency", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    AXUIElementCopyAttributeValue(element, key as CFString, &result)
    return result
}

private func findTile(in element: AXUIElement, label: String) -> AXUIElement? {
    if attribute(element, kAXDescriptionAttribute) as? String == label { return element }
    for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let tile = findTile(in: child, label: label) { return tile }
    }
    return nil
}

private final class ColorSample: NSObject, SCStreamOutput {
    let point: CGPoint
    private let lock = NSLock()
    private var color = 0
    private var expectedColor = 0
    private var started: TimeInterval = 0
    private var delay: TimeInterval?

    init(point: CGPoint) { self.point = point }

    func arm() throws {
        try lock.withLock {
            guard color != 0 else { throw failure("Open the test button and make the whole device visible.") }
            expectedColor = color == 1 ? 2 : 1
            delay = nil
            started = ProcessInfo.processInfo.systemUptime
        }
    }

    func result() throws -> Int {
        try lock.withLock {
            guard let delay else { throw failure("The button did not change color.") }
            return Int((delay * 1000).rounded())
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let image = sample.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { return }
        let x = Int(point.x * CGFloat(CVPixelBufferGetWidth(image)))
        let y = Int(point.y * CGFloat(CVPixelBufferGetHeight(image)))
        let pixel = base.advanced(by: 4 * x + CVPixelBufferGetBytesPerRow(image) * y).assumingMemoryBound(to: UInt8.self)
        let red = Int(pixel[2]), green = Int(pixel[1])
        lock.withLock {
            color = red > 135 && red > 2 * green ? 1 : (green > 120 && green > 2 * red ? 2 : 0)
            if expectedColor != 0 && color == expectedColor && delay == nil {
                delay = ProcessInfo.processInfo.systemUptime - started
            }
        }
    }
}

@main struct Measure {
    static func main() async {
        do { try await measure() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    private static func measure() async throws {
        guard CommandLine.arguments.count == 3, let pid = Int32(CommandLine.arguments[1]),
              let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "run.local.simgrid"
        else { throw failure("Usage: measure SIMGRID_PID TEST_DEVICE_NAME") }
        let name = CommandLine.arguments[2]
        app.activate(options: .activateAllWindows)
        try await Task.sleep(for: .milliseconds(300))
        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let window = shareable.windows.first(where: {
            $0.owningApplication?.processID == pid && ($0.title == "DeviceLoomAI" || $0.title == name)
        }), let windows = attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement],
            let axWindow = windows.first, let tile = findTile(in: axWindow, label: name + " 模拟器屏幕"),
            let position = attribute(tile, kAXPositionAttribute), let dimensions = attribute(tile, kAXSizeAttribute)
        else { throw failure("Show the test device in SimGrid. Check screen recording and accessibility access.") }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { throw failure("Missing device frame.") }
        let click = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        let point = CGPoint(x: (origin.x + size.width * 0.35 - window.frame.minX) / window.frame.width,
                            y: (click.y - window.frame.minY) / window.frame.height)
        guard (0..<1).contains(point.x), (0..<1).contains(point.y) else { throw failure("Device is outside the window.") }
        let sample = ColorSample(point: point)
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width)
        config.height = Int(window.frame.height)
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: nil)
        try stream.addStreamOutput(sample, type: .screen, sampleHandlerQueue: DispatchQueue(label: "color sample"))
        try await stream.startCapture()
        try await Task.sleep(for: .milliseconds(300))
        for _ in 0..<8 {
            var hit: AXUIElement?
            AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(click.x), Float(click.y), &hit)
            var owner: pid_t = 0
            guard let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid,
                  let current = attribute(tile, kAXPositionAttribute), CFEqual(position, current),
                  let currentSize = attribute(tile, kAXSizeAttribute), CFEqual(dimensions, currentSize),
                  let visibleTile = findTile(in: axWindow, label: name + " 模拟器屏幕"), CFEqual(tile, visibleTile)
            else { throw failure("The test device moved or is covered.") }
            try sample.arm()
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: click, mouseButton: .left)?.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(90))
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: click, mouseButton: .left)?.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(1100))
            print(try sample.result())
        }
        try await stream.stopCapture()
    }
}
