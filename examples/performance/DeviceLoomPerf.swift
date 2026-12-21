#if DEBUG && targetEnvironment(simulator)
import Foundation
import UIKit

/// Add to your iOS Debug target. Calls only write timestamps, event names and numeric values.
enum DeviceLoomPerf {
    private static let writer = DispatchQueue(label: "DeviceLoomPerf.writer", qos: .utility)
    private static let started = ProcessInfo.processInfo.systemUptime

    static func record(_ event: String, _ value: Double = 0) {
        guard value.isFinite, value >= 0 else { return }
        let time = Date().timeIntervalSince1970
        let sequence = DispatchTime.now().uptimeNanoseconds
        writer.async {
            let fm = FileManager.default
            guard let file = fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("DeviceLoomPerf.jsonl"),
                  var line = try? JSONSerialization.data(withJSONObject: ["time": time, "event": event, "value": value, "seq": sequence]) else { return }
            line.append(10)
            if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil) }
            guard let handle = try? FileHandle(forWritingTo: file) else { return }
            defer { try? handle.close() }
            do {
                if try handle.seekToEnd() > 262144 { try handle.truncate(atOffset: 0) }
                try handle.write(contentsOf: line)
            } catch { return }
        }
    }

    // Call from app startup, once. Timings are relative to this hook.
    @MainActor static func begin() {
        _ = started
        FrameProbe.shared.install()
    }

    static func milestone(_ event: String) {
        record(event, (ProcessInfo.processInfo.systemUptime - started) * 1000)
    }

    @MainActor private final class FrameProbe: NSObject {
        static let shared = FrameProbe()
        private var previous: CFTimeInterval?
        private var link: CADisplayLink?

        func install() {
            guard link == nil else { return }
            let ticker = CADisplayLink(target: self, selector: #selector(tick))
            link = ticker
            ticker.add(to: .main, forMode: .common)
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(pause), name: UIApplication.willResignActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(resume), name: UIApplication.didBecomeActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(enteredBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        }

        @objc private func pause() { link?.isPaused = true; previous = nil }
        @objc private func resume() {
            link?.isPaused = false
            previous = nil
            DeviceLoomPerf.record("foreground")
        }
        @objc private func enteredBackground() { DeviceLoomPerf.record("background") }

        @objc private func tick(_ sender: CADisplayLink) {
            defer { previous = sender.timestamp }
            guard let previous else { return }
            let ms = (sender.timestamp - previous) * 1000
            if ms >= 100 { DeviceLoomPerf.record("frame", ms) }
        }
    }
}
#endif
