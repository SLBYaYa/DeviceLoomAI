import CoreGraphics
import Darwin
import Foundation

/// Reuses one ADB shell for a visible device. Scheduling is on the main thread;
/// all pipe reads and writes run on the serial worker.
final class AndroidTouchStream {
    enum Outcome { case delivered, unavailable, uncertain }

    private final class Contact {
        let size: CGSize
        let consoleRotation: Int?
        let lock = NSLock()
        var pendingMove: CGPoint?
        // Accessed only on the worker.
        var outcome: Outcome = .unavailable

        init(size: CGSize, consoleRotation: Int?) {
            self.size = size
            self.consoleRotation = consoleRotation
        }

        func send(_ phase: String, at point: CGPoint, on shell: Shell?, console: AndroidEmulatorConsole?) throws {
            let (x, y) = AndroidTouchStream.pixels(point, in: size, rotation: consoleRotation ?? 0)
            if consoleRotation != nil {
                guard let console else { throw Shell.Error.pipe }
                try console.touch(x: x, y: y, down: phase == "DOWN" || phase == "MOVE")
            } else if let shell {
                try shell.command("\(phase) \(x) \(y)")
            } else {
                throw Shell.Error.pipe
            }
        }
    }

    private let serial: String
    private let worker = DispatchQueue(label: "DeviceLoomAI.AndroidTouch", qos: .userInteractive)
    private var active: Contact?
    private var preparing = false
    private var generation = 0
    private var retryAt: TimeInterval = 0
    private(set) var isReady = false
    private var consoleReady = false
    private var shellReady = false
    // Accessed only on the worker.
    private var shell: Shell?
    private var console: AndroidEmulatorConsole?

    init(serial: String) { self.serial = serial }

    func suspend() {
        guard active == nil else { return }
        generation += 1
        preparing = false
        isReady = false
        shellReady = false
        consoleReady = false
        retryAt = 0
        worker.async { [self] in
            shell = nil
            console = nil
        }
    }

    func prepare() {
        guard !isReady, !preparing, ProcessInfo.processInfo.systemUptime >= retryAt else { return }
        preparing = true
        let attempt = generation
        worker.async { [self] in
            console = try? AndroidEmulatorConsole(serial: serial)
            let result = Result { try Shell(serial: serial) }
            shell = try? result.get()
            let consoleReady = console != nil
            let shellReady = shell != nil
            DispatchQueue.main.async {
                guard self.generation == attempt else { return }
                self.preparing = false
                self.shellReady = shellReady
                self.consoleReady = consoleReady
                self.isReady = consoleReady || shellReady
                switch result {
                case .success: break
                case .failure(Shell.Error.unsupported): self.retryAt = .infinity
                case .failure: self.retryAt = ProcessInfo.processInfo.systemUptime + 5
                }
            }
        }
    }

    // The emulator console expects coordinates on the unrotated panel. ADB
    // takes logical coordinates. Freeze the mapping for the entire gesture.
    static func pixels(_ point: CGPoint, in size: CGSize, rotation: Int) -> (Int, Int) {
        let x = Int(min(size.width - 1, max(0, point.x * size.width)))
        let y = Int(min(size.height - 1, max(0, point.y * size.height)))
        switch rotation {
        case 1: return (Int(size.height) - 1 - y, x)
        case 2: return (Int(size.width) - 1 - x, Int(size.height) - 1 - y)
        case 3: return (y, Int(size.width) - 1 - x)
        default: return (x, y)
        }
    }

    func begin(at point: CGPoint, pixels: CGSize, consoleRotation: Int? = nil) -> Bool {
        let rotation = consoleRotation.flatMap { consoleReady && (0...3).contains($0) ? $0 : nil }
        guard rotation != nil || shellReady, active == nil, pixels.width.isFinite, pixels.height.isFinite,
              pixels.width >= 1, pixels.height >= 1 else { return false }
        let contact = Contact(size: pixels, consoleRotation: rotation)
        active = contact
        worker.async { [self] in
            if contact.consoleRotation != nil, console == nil { return }
            if contact.consoleRotation == nil, shell?.isRunning != true {
                disconnect()
                return
            }
            // Once writing starts, a lost acknowledgement can mean the event arrived.
            contact.outcome = .uncertain
            do {
                try contact.send("DOWN", at: point, on: shell, console: console)
                contact.outcome = .delivered
            } catch { disconnect() }
        }
        return true
    }

    func move(to point: CGPoint) {
        guard let contact = active else { return }
        let shouldSchedule = contact.lock.withLock {
            let waiting = contact.pendingMove != nil
            contact.pendingMove = point
            return !waiting
        }
        guard shouldSchedule else { return }
        worker.async { [self] in
            let point = contact.lock.withLock {
                defer { contact.pendingMove = nil }
                return contact.pendingMove
            }
            guard let point, contact.outcome == .delivered else { return }
            do { try contact.send("MOVE", at: point, on: shell, console: console) }
            catch {
                contact.outcome = .uncertain
                disconnect()
            }
        }
    }

    func finish(at point: CGPoint, cancelled: Bool = false, completion: @escaping (Outcome) -> Void) {
        guard let contact = active else {
            completion(.unavailable)
            return
        }
        active = nil
        worker.async { [self] in
            if contact.outcome == .delivered {
                do { try contact.send(cancelled ? "CANCEL" : "UP", at: point, on: shell, console: console) }
                catch {
                    contact.outcome = .uncertain
                    disconnect()
                }
            }
            let outcome = contact.outcome
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    @discardableResult
    func sendKeys(_ keys: [Int], completion: @escaping (Outcome) -> Void) -> Bool {
        guard shellReady, !keys.isEmpty else { return false }
        worker.async { [self] in
            guard let shell, shell.isRunning else {
                disconnect()
                DispatchQueue.main.async { completion(.unavailable) }
                return
            }
            let outcome: Outcome
            do {
                try shell.command("KEY " + keys.map(String.init).joined(separator: " "))
                outcome = .delivered
            } catch {
                disconnect()
                outcome = .uncertain
            }
            DispatchQueue.main.async { completion(outcome) }
        }
        return true
    }

    private func disconnect() {
        shell = nil
        console = nil
        DispatchQueue.main.async {
            self.isReady = false
            self.shellReady = false
            self.consoleReady = false
            self.retryAt = ProcessInfo.processInfo.systemUptime + 5
        }
    }

    private final class Shell {
        enum Error: Swift.Error { case unsupported, pipe }

        private let process: Process
        private let writer: FileHandle
        private let reader: FileHandle
        var isRunning: Bool { process.isRunning }

        init(serial: String) throws {
            let program = """
                supports_motion() { "$@" help 2>&1 | grep -q 'motionevent.*DOWN.*MOVE.*CANCEL'; }
                if supports_motion cmd input; then
                    device_input() { cmd input "$@"; }
                elif supports_motion input; then
                    device_input() { input "$@"; }
                else
                    printf 'unsupported\n'
                    exit 1
                fi
                touch_event() { device_input touchscreen motionevent "$@"; }
                if device_input help 2>&1 | grep -q 'keyevent.*--async'; then
                    key_event() { device_input keyevent --async "$@"; }
                else
                    key_event() { device_input keyevent "$@"; }
                fi
                active=0
                release() {
                    if [ "$active" = 1 ]; then touch_event CANCEL "$last_x" "$last_y" >/dev/null 2>&1; fi
                }
                trap release EXIT
                trap 'exit' HUP INT TERM
                printf 'ready\n'
                while IFS=' ' read -r phase x y; do
                    if [ "$phase" = KEY ]; then
                        # The client sends only decimal keycodes.
                        if key_event "$x" $y >/dev/null 2>&1; then printf 'ok\n'; continue; fi
                        printf 'error\n'
                        exit 1
                    fi
                    case "$phase" in DOWN|MOVE|UP|CANCEL) ;; *) break ;; esac
                    if touch_event "$phase" "$x" "$y" >/dev/null 2>&1; then
                        last_x="$x"
                        last_y="$y"
                        case "$phase" in DOWN) active=1 ;; UP|CANCEL) active=0 ;; esac
                        printf 'ok\n'
                    else
                        printf 'error\n'
                        exit 1
                    fi
                done
                """
            let input = Pipe(), output = Pipe()
            writer = input.fileHandleForWriting
            reader = output.fileHandleForReading
            process = try DeviceTools.process("adb", ["-s", serial, "shell", "-T", program])
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw Error.pipe }
            try process.run()
            do {
                switch try answer(timeout: 2.5) {
                case "ready": break
                case "unsupported": throw Error.unsupported
                default: throw Error.pipe
                }
            } catch {
                try? writer.close()
                if process.isRunning { process.terminate() }
                throw error
            }
        }

        deinit {
            // EOF lets the remote script cancel an unfinished touch before exiting.
            try? writer.close()
            try? reader.close()
        }

        func command(_ line: String) throws {
            try writer.write(contentsOf: Data((line + "\n").utf8))
            guard try answer(timeout: 1.5) == "ok" else { throw Error.pipe }
        }

        private func answer(timeout: TimeInterval) throws -> String {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var result: [UInt8] = []
            while result.count < 80 {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw Error.pipe }
                var waiting = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let status = poll(&waiting, 1, Int32(remaining * 1000))
                if status < 0, errno == EINTR { continue }
                guard status > 0 else { throw Error.pipe }
                var byte: UInt8 = 0
                guard Darwin.read(reader.fileDescriptor, &byte, 1) == 1 else { throw Error.pipe }
                if byte == 10 {
                    return String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                result.append(byte)
            }
            throw Error.pipe
        }
    }
}

private final class AndroidEmulatorConsole {
    private let socket: Int32
    private var contact: (x: Int, y: Int)?

    private init(socket: Int32) { self.socket = socket }

    convenience init(serial: String) throws {
        let environment = ProcessInfo.processInfo.environment
        guard serial.hasPrefix("emulator-"), let port = UInt16(serial.dropFirst(9)),
              port >= 5554, port.isMultiple(of: 2), environment["ADB_SERVER_SOCKET"] == nil,
              environment["ANDROID_ADB_SERVER_ADDRESS"] == nil else { throw AndroidTouchStreamError.unavailable }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { throw AndroidTouchStreamError.unavailable }
        self.init(socket: descriptor)
        var timeout = timeval(tv_sec: 0, tv_usec: 180_000)
        var enabled: Int32 = 1
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            guard setsockopt(socket, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw AndroidTouchStreamError.unavailable
            }
        }
        guard setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw AndroidTouchStreamError.unavailable
        }
        _ = setsockopt(socket, IPPROTO_TCP, TCP_NODELAY, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw AndroidTouchStreamError.unavailable }
        let greeting = try response()
        guard greeting.contains("Android Console") else { throw AndroidTouchStreamError.unavailable }
        if greeting.localizedCaseInsensitiveContains("authentication required") {
            let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".emulator_console_auth_token")
            let token = try String(contentsOf: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty, token.utf8.count <= 256,
                  token.range(of: #"^[A-Za-z0-9+/=_-]+$"#, options: .regularExpression) != nil else {
                throw AndroidTouchStreamError.unavailable
            }
            try command("auth " + token)
        }
    }

    deinit {
        if let contact { try? touch(x: contact.x, y: contact.y, down: false) }
        Darwin.close(socket)
    }

    func touch(x: Int, y: Int, down: Bool) throws {
        // The emulator console uses native, unrotated display pixels.
        if down { contact = (x, y) }
        try command("event mouse \(x) \(y) 0 \(down ? 1 : 0)")
        if !down { contact = nil }
    }

    private func command(_ command: String) throws {
        let bytes = Array((command + "\n").utf8)
        try bytes.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let size = Darwin.write(socket, buffer.baseAddress!.advanced(by: sent), buffer.count - sent)
                if size < 0 && errno == EINTR { continue }
                guard size > 0 else { throw AndroidTouchStreamError.unavailable }
                sent += size
            }
        }
        _ = try response()
    }

    private func response() throws -> String {
        var lines: [String] = []
        var line: [UInt8] = []
        for _ in 0..<4096 {
            var byte: UInt8 = 0
            var count: Int
            repeat { count = Darwin.read(socket, &byte, 1) } while count < 0 && errno == EINTR
            guard count == 1 else { break }
            if byte == 10 {
                let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if text == "OK" { return lines.joined(separator: "\n") }
                if text.hasPrefix("KO:") { break }
                lines.append(text)
                line.removeAll(keepingCapacity: true)
            } else {
                line.append(byte)
            }
        }
        throw AndroidTouchStreamError.unavailable
    }
}

private enum AndroidTouchStreamError: Error { case unavailable }
