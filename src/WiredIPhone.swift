import Foundation
import ImageIO
import IOKit

struct WiredIPhone: Equatable {
    let udid: String
    let name: String
    var allowsCaptureNameMatch = false

    static func connected(usbSerials: Set<String>? = nil) throws -> [WiredIPhone] {
        let attached = usbSerials ?? attachedUSBSerials()
        let data = try withDeviceOutput("devices.json") { output in
            _ = try DeviceTools.run("xcrun", ["devicectl", "list", "devices", "--timeout", "5", "--json-output", output.path])
        }
        guard let output = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = output["result"] as? [String: Any],
              let records = result["devices"] as? [[String: Any]] else {
            throw DeviceTools.failure(L("无法读取 USB iPhone 与 iPad 列表。"))
        }
        let phones: [WiredIPhone] = records.compactMap { record in
            let properties = record["properties"] as? [String: Any]
            let hardware = (properties?["hardware"] ?? record["hardwareProperties"]) as? [String: Any]
            let connection = (properties?["connection"] ?? record["connectionProperties"]) as? [String: Any]
            let state = (properties?["state"] ?? record["deviceProperties"]) as? [String: Any]
            guard hardware?["platform"] as? String == "iOS",
                  (hardware?["reality"] as? String ?? "physical") == "physical",
                  connection?["pairingState"] as? String == "paired",
                  let id = hardware?["udid"] as? String,
                  id.range(of: #"^(?:[a-f0-9]{8}-[a-f0-9]{16}|[a-f0-9]{40})$"#, options: [.regularExpression, .caseInsensitive]) != nil else {
                return nil
            }
            let transport = (connection?["transportType"] as? String)?.lowercased()
            let linkState = (connection?["state"] ?? connection?["tunnelState"]) as? String
            let connectedByCable = (transport == "wired" || transport == "usb") && linkState == "connected"
            // CoreDevice can defer opening the tunnel until a device command is issued.
            guard connectedByCable || attached.contains(serialKey(id)) else { return nil }
            return WiredIPhone(udid: id.uppercased(), name: state?["name"] as? String ?? "iPhone")
        }
        let phonesByName = Dictionary(grouping: phones, by: \.name)
        return phones.map { phone in
            var phone = phone
            phone.allowsCaptureNameMatch = phonesByName[phone.name]?.count == 1
            return phone
        }
    }

    private static func attachedUSBSerials() -> Set<String> {
        var devices: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &devices) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(devices) }
        var serials = Set<String>()
        while case let device = IOIteratorNext(devices), device != 0 {
            defer { IOObjectRelease(device) }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(device, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            guard (property("idVendor") as? NSNumber)?.intValue == 1452,
                  let product = (property("USB Product Name") as? String)?.lowercased(),
                  product.hasPrefix("iphone") || product.hasPrefix("ipad"),
                  let serial = property("USB Serial Number") as? String else { continue }
            serials.insert(serialKey(serial))
        }
        return serials
    }

    static func serialKey(_ value: String) -> String {
        value.replacingOccurrences(of: "-", with: "").uppercased()
    }

    var isAttachedViaUSB: Bool { Self.attachedUSBSerials().contains(Self.serialKey(udid)) }

    func screenshot() throws -> Data {
        let data = try Self.withDeviceOutput("screen.png") { output in
            _ = try DeviceTools.run("xcrun", ["devicectl", "device", "capture", "screenshot",
                                              "--device", udid, "--destination", output.path, "--timeout", "5"])
        }
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw DeviceTools.failure(L("真机未返回 PNG 截图。"))
        }
        return data
    }

    // ImageIO and video attachments use EXIF orientation, not degrees.
    // Untagged USB frames are already in presentation order.
    static func displayTurns(_ orientation: NSNumber?) -> Int {
        switch orientation?.intValue {
        case 6: return 1
        case 3: return 2
        case 8: return 3
        default: return 0
        }
    }

    func capture() throws -> (image: CGImage, turns: Int) {
        let data = try screenshot()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw DeviceTools.failure(L("无法读取真机屏幕。"))
        }
        let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return (image, Self.displayTurns(metadata?[kCGImagePropertyOrientation] as? NSNumber))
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
