import Cocoa

// One window owns its subprocess. Closing a live report stops the stream.
final class DeviceReport: NSObject, NSWindowDelegate {
    private static var openReports: [DeviceReport] = []
    private let panel: NSWindow
    private let text = NSTextView()
    private var task: Process?
    private var timer: Timer?
    private var interruptOnClose = false
    private let lock = NSLock()
    private var pending = Data()

    init(title: String, body: String = "") {
        panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 470),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        text.frame = NSRect(origin: .zero, size: panel.contentLayoutRect.size)
        text.isEditable = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainerInset = NSSize(width: 12, height: 10)
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.string = body
        scroll.documentView = text
        panel.contentView = scroll
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        Self.openReports.append(self)
    }

    func stream(_ process: Process, status: String = L("实时日志"), interruptOnClose: Bool = false,
                completed: @escaping () -> Void = {}) throws {
        self.interruptOnClose = interruptOnClose
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] file in
            let chunk = file.availableData
            if chunk.isEmpty { file.readabilityHandler = nil; return }
            guard let self else { return }
            self.lock.withLock {
                self.pending.append(chunk)
                if self.pending.count > 96_000 { self.pending.removeFirst(self.pending.count - 96_000) }
            }
        }
        process.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                self?.panel.subtitle = L("已停止 · ") + String(finished.terminationStatus)
                self?.task = nil
                finished.terminationHandler = nil
                completed()
            }
        }
        do { try process.run() }
        catch { pipe.fileHandleForReading.readabilityHandler = nil; panel.close(); throw error }
        panel.subtitle = status
        task = process
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.flush() }
    }

    private func flush() {
        let bytes = lock.withLock { let value = pending; pending = Data(); return value }
        guard !bytes.isEmpty, let storage = text.textStorage else { return }
        let atEnd = text.visibleRect.maxY >= text.bounds.maxY - 4
        storage.append(NSAttributedString(string: String(decoding: bytes, as: UTF8.self),
                       attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)]))
        if storage.length > 180_000 {
            storage.deleteCharacters(in: NSRange(location: 0, length: storage.length - 160_000))
        }
        if atEnd { text.scrollToEndOfDocument(nil) }
    }

    static func closeAll() { for report in openReports { report.panel.close() } }

    static func finishBeforeQuit(_ done: @escaping () -> Void) {
        let running = openReports.compactMap(\.task).filter(\.isRunning)
        closeAll()
        guard !running.isEmpty else { done(); return }
        DispatchQueue.global().async {
            for process in running { process.waitUntilExit() }
            DispatchQueue.main.async { done() }
        }
    }

    func windowWillClose(_ note: Notification) {
        timer?.invalidate()
        if let task, task.isRunning {
            if interruptOnClose {
                task.interrupt()
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                    if task.isRunning { task.terminate() }
                }
            } else { task.terminate() }
        }
        task = nil
        Self.openReports.removeAll { $0 === self }
    }
}
