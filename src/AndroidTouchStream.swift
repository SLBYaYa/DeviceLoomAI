import CoreGraphics
import Darwin
import Foundation

/// Reuses one ADB shell for a visible device. Scheduling is on the main thread;
/// all pipe reads and writes run on the serial worker.
final class AndroidTouchStream {
    enum Outcome { case delivered, unavailable, uncertain }

    private final class Contact {
        let size: CGSize
        let lock = NSLock()
        var pendingMove: CGPoint?
        // Accessed only on the worker.
        var outcome: Outcome = .unavailable

        init(size: CGSize) { self.size = size }

        func send(_ phase: String, at point: CGPoint, on shell: Shell) throws {
            let x = Int(min(size.width - 1, max(0, point.x * size.width)))
            let y = Int(min(size.height - 1, max(0, point.y * size.height)))
            try shell.command("\(phase) \(x) \(y)")
        }
    }

    private let serial: String
    private let worker = DispatchQueue(label: "DeviceLoomAI.AndroidTouch", qos: .userInteractive)
    private var active: Contact?
    private var preparing = false
    private var retryAt: TimeInterval = 0
    private(set) var isReady = false
    // Accessed only on the worker.
    private var shell: Shell?

    init(serial: String) { self.serial = serial }

    func prepare() {
        guard !isReady, !preparing, ProcessInfo.processInfo.systemUptime >= retryAt else { return }
        preparing = true
        worker.async { [self] in
            let result = Result { try Shell(serial: serial) }
            shell = try? result.get()
            DispatchQueue.main.async {
                self.preparing = false
                switch result {
                case .success: self.isReady = true
                case .failure(Shell.Error.unsupported): self.retryAt = .infinity
                case .failure: self.retryAt = ProcessInfo.processInfo.systemUptime + 5
                }
            }
        }
    }

    func begin(at point: CGPoint, pixels: CGSize) -> Bool {
        guard isReady, active == nil, pixels.width.isFinite, pixels.height.isFinite,
              pixels.width >= 1, pixels.height >= 1 else { return false }
        let contact = Contact(size: pixels)
        active = contact
        worker.async { [self] in
            guard let shell else { return }
            guard shell.isRunning else {
                disconnect()
                return
            }
            // Once writing starts, a lost acknowledgement can mean the event arrived.
            contact.outcome = .uncertain
            do {
                try contact.send("DOWN", at: point, on: shell)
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
            guard let point, let shell, contact.outcome == .delivered else { return }
            do { try contact.send("MOVE", at: point, on: shell) }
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
            if let shell, contact.outcome == .delivered {
                do { try contact.send(cancelled ? "CANCEL" : "UP", at: point, on: shell) }
                catch {
                    contact.outcome = .uncertain
                    disconnect()
                }
            }
            let outcome = contact.outcome
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    private func disconnect() {
        shell = nil
        DispatchQueue.main.async {
            self.isReady = false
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
                    touch_event() { cmd input touchscreen motionevent "$@"; }
                elif supports_motion input; then
                    touch_event() { input touchscreen motionevent "$@"; }
                else
                    printf 'unsupported\n'
                    exit 1
                fi
                active=0
                release() {
                    if [ "$active" = 1 ]; then touch_event CANCEL "$last_x" "$last_y" >/dev/null 2>&1; fi
                }
                trap release EXIT
                trap 'exit' HUP INT TERM
                printf 'ready\n'
                while IFS=' ' read -r phase x y; do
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
