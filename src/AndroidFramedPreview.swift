import Darwin
import Foundation

// scrcpy 5.0.1 sends complete MediaCodec access units over its video socket.
// This parser is intentionally pinned to that server's stream protocol.
final class AndroidVideoFraming {
    enum Invalid: Error { case packet }
    private var buffer = Data()
    private var needsCodec = true
    private let maximumPacket = 8 * 1024 * 1024

    func feed(_ bytes: Data, output: (Data) -> Void) throws {
        buffer.append(bytes)
        var cursor = buffer.startIndex
        if needsCodec {
            guard buffer.count >= 4 else { return }
            guard buffer.prefix(4).elementsEqual([0x68, 0x32, 0x36, 0x34]) else { throw Invalid.packet }
            cursor += 4
            needsCodec = false
        }
        while buffer.endIndex - cursor >= 12 {
            if buffer[cursor] & 0x80 != 0 {
                cursor += 12 // Session metadata, including size after rotation.
                continue
            }
            let size = buffer[(cursor + 8)..<(cursor + 12)].reduce(0) { ($0 << 8) | Int($1) }
            guard size > 0, size <= maximumPacket else { throw Invalid.packet }
            guard buffer.endIndex - cursor - 12 >= size else { break }
            let payload = (cursor + 12)..<(cursor + 12 + size)
            output(buffer.subdata(in: payload))
            cursor += 12 + size
        }
        buffer.removeSubrange(buffer.startIndex..<cursor)
    }
}

struct AndroidFramedPreview {
    static let version = "5.0.1"
    static let asset = "scrcpy-server-v" + version
    let process: Process
    let socket: FileHandle
    let cleanup: () -> Void

    // Size once when opening the stream. Avoid encoding pixels that a tiled
    // preview can't show, without restarting the encoder during resize/rotation.
    static func maximumSize(native: CGSize, displayedShortEdge: CGFloat) -> Int {
        let short = min(native.width, native.height), long = max(native.width, native.height)
        let target = displayedShortEdge > 0 ? min(768, max(640, (displayedShortEdge / 64).rounded() * 64)) : 768
        guard short > 0, long.isFinite else { return 0 }
        return max(16, Int(min(long, 1728, long * target / short)) / 16 * 16)
    }

    static func start(serial: String, server: URL, maxSize: Int, lowLatency: Bool = false) throws -> Self {
        let id = String(format: "%08x", UInt32.random(in: 1...UInt32(Int32.max)))
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("deviceloom-video-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent("video").path
        let local = "localfilesystem:" + path
        let remote = "/data/local/tmp/deviceloom-preview-" + id + ".jar"
        let target = ["-s", serial]
        let cleanup = {
            _ = try? DeviceTools.run("adb", target + ["forward", "--remove", local])
            _ = try? DeviceTools.run("adb", target + ["shell", "rm", "-f", remote])
            try? FileManager.default.removeItem(at: directory)
        }
        var launched: Process?
        do {
            _ = try DeviceTools.run("adb", target + ["push", server.path, remote])
            _ = try DeviceTools.run("adb", target + ["forward", "--no-rebind", local, "localabstract:scrcpy_" + id])
            var options = ["scid=" + id, "tunnel_forward=true", "audio=false", "control=false",
                           "send_device_meta=false", "log_level=warn",
                           "cleanup=false", "max_size=\(maxSize)", "video_bit_rate=6000000"]
            // The built-in 60 Hz panel already paces frames. A second 60 Hz
            // limiter drops closely spaced frames during continuous motion.
            options.append(lowLatency ? "video_codec_options=priority=0,latency=0" : "max_fps=60")
            let process = try DeviceTools.process("adb", target + ["shell", "-T", "CLASSPATH=" + remote,
                                                                    "app_process", "/", "com.genymobile.scrcpy.Server", version] + options)
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            try process.run()
            launched = process
            let socket = try openVideoSocket(path, whileRunning: process)
            return Self(process: process, socket: socket, cleanup: cleanup)
        } catch {
            if let launched, launched.isRunning { launched.terminate() }
            cleanup()
            throw error
        }
    }

    private static func openVideoSocket(_ path: String, whileRunning process: Process) throws -> FileHandle {
        let deadline = ProcessInfo.processInfo.systemUptime + 2.8
        var address = sockaddr_un()
        let name = path.utf8CString
        guard name.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw AndroidVideoFraming.Invalid.packet }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            name.withUnsafeBytes { target.copyBytes(from: $0) }
        }
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { break }
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                Darwin.close(fd)
                break
            }
            let connected = withUnsafePointer(to: &address) { address in
                address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if connected == 0 {
                // adb may accept the local socket before the device is ready.
                // A scrcpy dummy byte identifies a socket accepted by its server.
                var pending = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                var byte: UInt8 = 255
                if poll(&pending, 1, 120) > 0, Darwin.read(fd, &byte, 1) == 1, byte == 0 {
                    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                }
            }
            Darwin.close(fd)
            Thread.sleep(forTimeInterval: 0.045)
        }
        throw AndroidVideoFraming.Invalid.packet
    }
}
