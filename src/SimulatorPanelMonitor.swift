import Foundation

/// Keep the guest display observer alive while a card is visible. A single
/// snapshot covers both the active display and its orientation, including 180°
/// changes that leave the framebuffer dimensions untouched.
final class SimulatorPanelMonitor {
    private let lock = NSLock()
    private let process: Process
    private var latest: SimTile.Panel?
    private var observedAt: TimeInterval = 0
    private var finished = false
    private let started = ProcessInfo.processInfo.systemUptime

    init?(id: String, helper: URL, foldable: Bool) {
        guard let process = try? DeviceTools.process("xcrun", ["simctl", "spawn", id, helper.path, "panels-watch"]) else {
            return nil
        }
        self.process = process
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                if process.isRunning { process.terminate() }
                self?.markFinished()
            }
            do {
                try process.run()
                guard self != nil else { return }
                for try await line in pipe.fileHandleForReading.bytes.lines {
                    guard let self else { return }
                    let panel = try SimTile.activePanel(in: Data(line.utf8), foldable: foldable)
                    self.record(panel)
                }
            } catch {
                // The card falls back to a one-shot read on older runtimes.
            }
        }
    }

    private func record(_ panel: SimTile.Panel?) {
        lock.withLock {
            latest = panel
            observedAt = ProcessInfo.processInfo.systemUptime
        }
    }

    private func markFinished() { lock.withLock { finished = true } }

    func sample(now: TimeInterval, since: TimeInterval) -> (healthy: Bool, panel: SimTile.Panel?) {
        lock.withLock {
            let healthy = !finished && now - max(started, observedAt) < 5
            // A display tick can run much faster than the guest observer.
            // Consume the observation once and keep only its time for the watchdog.
            defer { latest = nil }
            return (healthy, observedAt >= since ? latest : nil)
        }
    }

    deinit {
        if process.isRunning { process.terminate() }
    }
}
