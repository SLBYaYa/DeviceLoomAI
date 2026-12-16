import Cocoa
import IOSurface

@_silgen_name("SGFramebufferPortForSize") private func SGFramebufferPortForSize(_ device: AnyObject, _ width: Int32, _ height: Int32) -> AnyObject?
@_silgen_name("SGFrameFromPort") private func SGFrameFromPort(_ port: AnyObject) -> AnyObject?

// Connection state is owned by the tile's frame queue. The mailbox can be read on the AppKit thread.
final class SimulatorFramebuffer {
    private let queue: DispatchQueue
    private var port: AnyObject?
    private var size: (Int32, Int32) = (0, 0)
    private var nextDiscovery: TimeInterval = 0
    private var observation: SGFramebufferObservation?
    private var updateGeneration = 0
    private var surface: IOSurface?
    private let lock = NSLock()
    private var pending: IOSurface?
    private var scheduled = false
    var onFrame: ((IOSurface) -> Void)?

    init(queue: DispatchQueue) { self.queue = queue }

    func read(device: AnyObject, size: (Int32, Int32) = (0, 0), now: TimeInterval) -> AnyObject? {
        if self.size != size {
            suspend()
            self.size = size
        }
        if port == nil, now >= nextDiscovery {
            nextDiscovery = now + 0.5
            if let found = SGFramebufferPortForSize(device, size.0, size.1) {
                port = found
                observe(found)
            }
        }
        if let port, let frame = SGFrameFromPort(port) {
            if surface == nil { surface = (frame as! IOSurface) }
            return frame
        }
        if port != nil { stop() }
        return SGFrameForSize(device, size.0, size.1)
    }

    private func observe(_ port: AnyObject) {
        let generation = updateGeneration
        observation = SGObserveFramebuffer(port, queue, { [weak self] in
            guard let self, self.updateGeneration == generation, let surface = self.surface else { return }
            self.enqueue(surface)
        }, { [weak self] surface in
            guard let self, self.updateGeneration == generation else { return }
            self.surface = surface
            if let surface { self.enqueue(surface) }
        })
    }

    private func enqueue(_ surface: IOSurface) {
        let needsDelivery = lock.withLock {
            pending = surface
            if scheduled { return false }
            scheduled = true
            return true
        }
        guard needsDelivery else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let latest = self.lock.withLock {
                self.scheduled = false
                defer { self.pending = nil }
                return self.pending
            }
            if let latest { self.onFrame?(latest) }
        }
    }

    func suspend() {
        stop()
        nextDiscovery = 0
    }

    private func stop() {
        updateGeneration += 1
        observation?.invalidate()
        observation = nil
        port = nil
        surface = nil
        lock.withLock { pending = nil }
    }
}
