import Cocoa
import ImageIO

struct AndroidDevice {
    let serial: String
    let name: String

    static func connected() throws -> [AndroidDevice] {
        guard (try? DeviceTools.process("adb", [])) != nil else { return [] }
        let data = try DeviceTools.run("adb", ["devices", "-l"])
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[1] == "device" else { return nil }
            let serial = String(fields[0])
            guard serial.utf8.count <= 181, serial.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.:\[\]%-]*$"#,
                options: .regularExpression) != nil else { return nil }
            let model = fields.first { $0.hasPrefix("model:") }.map { $0.dropFirst(6).replacingOccurrences(of: "_", with: " ") }
            if serial.hasPrefix("emulator-"), model?.hasPrefix("sdk gphone") != false {
                let reply = try? DeviceTools.run("adb", ["-s", serial, "emu", "avd", "name"])
                if let reply, let first = String(decoding: reply, as: UTF8.self).split(whereSeparator: \.isNewline).first,
                   !first.isEmpty, first != "OK", !first.hasPrefix("KO:") {
                    return AndroidDevice(serial: serial, name: String(first))
                }
            }
            return AndroidDevice(serial: serial, name: model ?? serial)
        }
    }

    func capture() throws -> CGImage {
        let data = try DeviceTools.run("adb", ["-s", serial, "exec-out", "screencap", "-p"])
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw DeviceTools.failure("无法读取 Android 屏幕。")
        }
        return image
    }

    struct Viewport: Equatable {
        let size: CGSize
        let rotation: Int?
        let matchesPhysicalDisplay: Bool
    }

    func viewport() throws -> Viewport? {
        let output = try DeviceTools.run("adb", ["-s", serial, "shell", "dumpsys", "input"])
        for line in String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline)
            where line.contains("Viewport INTERNAL") && line.contains("displayId=0") {
            func frame(_ name: String) -> [Int] {
                guard let marker = line.range(of: name + "=["),
                      let end = line[marker.upperBound...].firstIndex(of: "]") else { return [] }
                return line[marker.upperBound..<end].split(separator: ",").compactMap {
                    Int($0.trimmingCharacters(in: .whitespaces))
                }
            }
            let coordinates = frame("logicalFrame")
            guard coordinates.count == 4, coordinates[2] > coordinates[0], coordinates[3] > coordinates[1] else { continue }
            let rotation = line.range(of: "orientation=").flatMap { match in
                Int(line[match.upperBound...].prefix(while: \.isNumber))
            }
            let size = CGSize(width: coordinates[2] - coordinates[0], height: coordinates[3] - coordinates[1])
            return Viewport(size: size, rotation: rotation,
                            matchesPhysicalDisplay: coordinates[0] == 0 && coordinates[1] == 0 &&
                                coordinates == frame("physicalFrame"))
        }
        return nil
    }

    func gesture(from start: CGPoint, to end: CGPoint, dragged: Bool, duration: Double, pixels: CGSize) throws {
        func point(_ p: CGPoint) -> [String] {
            [String(Int(min(pixels.width - 1, max(0, pixels.width * p.x)))),
             String(Int(min(pixels.height - 1, max(0, pixels.height * p.y))))]
        }
        let args: [String]
        if dragged || duration >= 0.30 {
            args = ["swipe"] + point(start) + point(end) + [String(Int(duration * 1000))]
        } else { args = ["tap"] + point(start) }
        _ = try DeviceTools.run("adb", ["-s", serial, "shell", "input"] + args)
    }

    func keyboard(_ args: [String]) throws {
        let escaped = args.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        _ = try DeviceTools.run("adb", ["-s", serial, "shell", "input"] + escaped)
    }
}
