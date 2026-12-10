import Foundation
import ImageIO

struct WiredIPhone {
    let udid: String
    let name: String

    static func connected() throws -> [WiredIPhone] {
        let data = try withDeviceOutput("devices.json") { output in
            _ = try DeviceTools.run("xcrun", ["devicectl", "list", "devices", "--timeout", "5", "--json-output", output.path])
        }
        guard let output = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = output["result"] as? [String: Any],
              let records = result["devices"] as? [[String: Any]] else {
            throw DeviceTools.failure("无法读取 USB iPhone 与 iPad 列表。")
        }
        return records.compactMap { record in
            let properties = record["properties"] as? [String: Any]
            let hardware = (properties?["hardware"] ?? record["hardwareProperties"]) as? [String: Any]
            let connection = (properties?["connection"] ?? record["connectionProperties"]) as? [String: Any]
            let state = (properties?["state"] ?? record["deviceProperties"]) as? [String: Any]
            guard hardware?["platform"] as? String == "iOS",
                  (hardware?["reality"] as? String ?? "physical") == "physical",
                  connection?["pairingState"] as? String == "paired",
                  (connection?["state"] ?? connection?["tunnelState"]) as? String == "connected",
                  let transport = connection?["transportType"] as? String,
                  ["wired", "usb"].contains(transport.lowercased()),
                  let id = hardware?["udid"] as? String,
                  id.range(of: #"^(?:[a-f0-9]{8}-[a-f0-9]{16}|[a-f0-9]{40})$"#, options: [.regularExpression, .caseInsensitive]) != nil else {
                return nil
            }
            return WiredIPhone(udid: id.uppercased(), name: state?["name"] as? String ?? "iPhone")
        }
    }

    func screenshot() throws -> Data {
        let data = try Self.withDeviceOutput("screen.png") { output in
            _ = try DeviceTools.run("xcrun", ["devicectl", "device", "capture", "screenshot",
                                              "--device", udid, "--destination", output.path, "--timeout", "5"])
        }
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw DeviceTools.failure("真机未返回 PNG 截图。")
        }
        return data
    }

    func capture() throws -> CGImage {
        let data = try screenshot()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw DeviceTools.failure("无法读取真机屏幕。")
        }
        return image
    }

    private static func withDeviceOutput(_ name: String, _ command: (URL) throws -> Void) throws -> Data {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let output = folder.appendingPathComponent(name)
        try command(output)
        return try Data(contentsOf: output)
    }
}
