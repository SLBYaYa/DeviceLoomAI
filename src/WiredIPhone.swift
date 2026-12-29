import CoreImage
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

    static func captureBusy(_ error: Error) -> Bool {
        let message = error.localizedDescription
        return message.contains("CoreDeviceError") && message.contains("25003")
    }

    private func rawScreenshot() throws -> Data {
        let data = try Self.withDeviceOutput("screen.png") { output in
            // CoreDevice allows only one outstanding capture per device. The
            // preview and the dashboard can ask for a still at the same time.
            for attempt in 0...2 {
                do {
                    _ = try DeviceTools.run("xcrun", ["devicectl", "device", "capture", "screenshot",
                                                      "--device", udid, "--destination", output.path, "--timeout", "5"])
                    return
                } catch where attempt < 2 && Self.captureBusy(error) {
                    Thread.sleep(forTimeInterval: attempt == 0 ? 0.12 : 0.25)
                }
            }
        }
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw DeviceTools.failure(L("真机未返回 PNG 截图。"))
        }
        return data
    }

    // ImageIO and video attachments use EXIF orientation, not degrees.
    static func displayTurns(_ orientation: NSNumber?) -> Int {
        switch orientation?.intValue {
        case 6: return 1
        case 3: return 2
        case 8: return 3
        default: return 0
        }
    }

    // CoreDevice screenshots can use the panel's portrait pixel order even
    // when AVFoundation delivers landscape video from the same device.
    private func screenshotTurns() -> Int? {
        let data = try? Self.withDeviceOutput("orientation.json") { output in
            _ = try DeviceTools.run("xcrun", ["devicectl", "device", "orientation", "get",
                "--device", udid, "--timeout", "5", "--json-output", output.path], timeout: 1)
        }
        guard let data,
              let output = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = output["result"] as? [String: Any] else { return nil }
        // The physical turn is the inverse of the correction applied to the pixels.
        for key in ["deviceOrientation", "deviceOrientationNonFlat"] {
            switch result[key] as? String {
            case "portrait": return 0
            case "landscapeLeft": return 3
            case "portraitUpsideDown": return 2
            case "landscapeRight": return 1
            default: continue
            }
        }
        return nil
    }

    private func decodeScreen(_ data: Data, previousTurns: Int) throws -> (image: CGImage, turns: Int) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw DeviceTools.failure(L("无法读取真机屏幕。"))
        }
        let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let tag = metadata?[kCGImagePropertyOrientation] as? NSNumber
        let turns = tag == nil && image.width < image.height
            ? (screenshotTurns() ?? previousTurns) : Self.displayTurns(tag)
        return (image, turns)
    }

    func capture(previousTurns: Int = 0) throws -> (image: CGImage, turns: Int) {
        try decodeScreen(rawScreenshot(), previousTurns: previousTurns)
    }

    func screenshot() throws -> Data {
        try orientScreenshot(rawScreenshot())
    }

    func orientScreenshot(_ data: Data) throws -> Data {
        let frame = try decodeScreen(data, previousTurns: 0)
        guard frame.turns != 0 else { return data }
        let image = CIImage(cgImage: frame.image).oriented(forExifOrientation: [1, 6, 3, 8][frame.turns])
        guard let png = CIContext().pngRepresentation(of: image, format: .RGBA8,
                colorSpace: frame.image.colorSpace ?? CGColorSpaceCreateDeviceRGB()) else {
            throw DeviceTools.failure(L("无法读取真机屏幕。"))
        }
        return png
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
