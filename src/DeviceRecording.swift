import Cocoa

final class DeviceRecording {
    private static var active: [String: DeviceRecording] = [:]
    private static var finishQuit: (() -> Void)?
    private let process: Process
    private let log: URL
    private let temporary: URL
    private let handle: FileHandle
    private var stopping = false
    private var stopCompletions: [() -> Void] = []

    static func isRecording(_ id: String) -> Bool { active[id] != nil }

    static func stop(_ id: String, after completion: (() -> Void)? = nil) {
        guard let session = active[id] else { completion?(); return }
        if let completion { session.stopCompletions.append(completion) }
        guard !session.stopping else { return }
        session.stopping = true
        if session.process.isRunning { session.process.interrupt() }
    }

    static func finishBeforeQuit(_ done: @escaping () -> Void) {
        guard !active.isEmpty else { done(); return }
        finishQuit = done
        for id in Array(active.keys) { stop(id) }
    }

    init(id: String, android: Bool, displayID: Int? = nil, destination: URL, completed: @escaping (Result<URL, Error>) -> Void) throws {
        guard Self.active[id] == nil else { throw DeviceTools.failure(L("这台设备正在录制")) }
        temporary = destination.deletingLastPathComponent().appendingPathComponent(".simgrid-" + UUID().uuidString + ".mp4")
        let display = displayID.map { ["--display=\($0)"] } ?? []
        let args = android ? ["record-video", "--device", id, "--output", temporary.path] :
            ["simctl", "io", id, "recordVideo", "--codec=h264"] + display + [temporary.path]
        process = try DeviceTools.process(android ? "sim-use" : "xcrun", args)
        log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: log.path, contents: nil) else { throw DeviceTools.failure(L("无法创建录制日志")) }
        handle = try FileHandle(forWritingTo: log)
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        process.terminationHandler = { [weak self] process in
            DispatchQueue.main.async {
                guard let self else { return }
                let result = Result { try self.finish(destination, status: process.terminationStatus) }
                Self.active.removeValue(forKey: id)
                completed(result)
                self.stopCompletions.forEach { $0() }
                self.stopCompletions.removeAll()
                if Self.active.isEmpty {
                    Self.finishQuit?()
                    Self.finishQuit = nil
                }
            }
        }
        try process.run()
        Self.active[id] = self
    }

    private func finish(_ destination: URL, status: Int32) throws -> URL {
        try handle.close()
        let files = FileManager.default
        let size = (try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard status == 0, size > 0 else {
            let message = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            throw DeviceTools.failure(message.isEmpty ? L("录制失败，请重试。") : message)
        }
        if files.fileExists(atPath: destination.path) { _ = try files.replaceItemAt(destination, withItemAt: temporary) }
        else { try files.moveItem(at: temporary, to: destination) }
        return destination
    }
    deinit {
        try? FileManager.default.removeItem(at: log)
        try? FileManager.default.removeItem(at: temporary)
    }
}
