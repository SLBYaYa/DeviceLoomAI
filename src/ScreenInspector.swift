import AppKit
import Vision

enum ScreenInspector {
    struct TextBox {
        let text: String
        let rect: CGRect   // normalized, top-left origin
    }

    struct Finding: Encodable {
        let title: String
        let rect: CGRect
    }

    struct Frame {
        let image: CGImage
        let boxes: [TextBox]
        let findings: [Finding]
        var isUniform: Bool { boxes.isEmpty && !findings.isEmpty }
        var size: String { "\(image.width) × \(image.height)" }

        func locate(_ text: String, exact: Bool) throws -> CGPoint? {
            let matches = boxes.filter {
                if exact { return $0.text.localizedCaseInsensitiveCompare(text) == .orderedSame }
                return $0.text.localizedCaseInsensitiveContains(text)
            }
            if exact && matches.count > 1 { throw DeviceTools.failure(L("找到多个相同文本，请指定更明确的目标")) }
            guard let rect = matches.first?.rect else { return nil }
            return CGPoint(x: rect.midX, y: rect.midY)
        }

        func save(to url: URL) throws {
            let scale = min(1, 1600 / CGFloat(max(image.width, image.height)))
            let w = Int(CGFloat(image.width) * scale), h = Int(CGFloat(image.height) * scale)
            guard w > 0, h > 0, let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
                throw DeviceTools.failure(L("无法保存测试截图"))
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let image = context.makeImage() else { throw DeviceTools.failure(L("无法保存测试截图")) }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw DeviceTools.failure(L("无法保存测试截图")) }
        }
    }

    static func capture(_ device: PerformanceDevice, foldable: Bool, pose: String?) throws -> Frame {
        let image: CGImage
        if device.kind == .android {
            let android = AndroidDevice(serial: device.target, name: device.name)
            var display: String?
            if foldable {
                // The hinge commits before Android swaps logical display 0 to the new panel.
                let deadline = ProcessInfo.processInfo.systemUptime + 10
                repeat {
                    if let viewport = try android.viewport(), let id = viewport.displayID {
                        if ManagedAndroid.Profile.matching(device.name) != .fold || pose == nil || viewport.isCover == (pose == "closed") {
                            display = id
                            break
                        }
                    }
                    Thread.sleep(forTimeInterval: 0.22)
                } while ProcessInfo.processInfo.systemUptime < deadline
                guard display != nil else { throw DeviceTools.failure(L("请等待设备画面加载后重试")) }
            }
            image = try android.capture(displayID: display)
        } else {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: url) }
            var args = ["simctl", "io", device.target, "screenshot"]
            if foldable {
                guard let display = try SimTile.readSimulatorPanel(device.target, foldable: true, pose: pose)?.displayId else {
                    throw DeviceTools.failure(L("请等待设备画面加载后重试"))
                }
                args.append("--display=\(display)")
            }
            _ = try DeviceTools.run("xcrun", args + [url.path], timeout: 10)
            // The PNG is removed before recognition. Keep its bytes alive for lazy ImageIO decoding.
            let bytes = try Data(contentsOf: url)
            guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let frame = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw DeviceTools.failure(L("无法读取模拟器屏幕"))
            }
            image = frame
        }
        return try inspect(image)
    }

    static func inspect(_ image: CGImage) throws -> Frame {
        if uniform(image) {
            let blank = Finding(title: L("画面接近纯色，请检查是否白屏或黑屏"), rect: CGRect(x: 0, y: 0, width: 1, height: 1))
            return Frame(image: image, boxes: [], findings: [blank])
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.005
        try VNImageRequestHandler(cgImage: image).perform([request])
        let boxes = (request.results ?? []).compactMap { observation -> TextBox? in
            guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.45 else { return nil }
            let box = observation.boundingBox
            return TextBox(text: candidate.string.trimmingCharacters(in: .whitespacesAndNewlines),
                           rect: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
        }
        return Frame(image: image, boxes: boxes, findings: review(boxes))
    }

    // Report review candidates only. A designer may have intended ellipses or edge-to-edge text.
    static func review(_ boxes: [TextBox]) -> [Finding] {
        var findings: [Finding] = []
        for (index, box) in boxes.enumerated() {
            let rect = box.rect
            guard rect.width > 0, rect.height > 0, rect.midY > 0.035, rect.midY < 0.98 else { continue }
            if rect.minX < 0.006 || rect.maxX > 0.994 {
                findings.append(Finding(title: L("文字紧贴屏幕边缘"), rect: rect))
            }
            if box.text.hasSuffix("…") || box.text.hasSuffix("...") {
                findings.append(Finding(title: L("文字可能被截断"), rect: rect))
            }
            for other in boxes.prefix(index) {
                let shared = rect.intersection(other.rect)
                guard !shared.isNull, shared.width * shared.height >
                    0.28 * min(rect.width * rect.height, other.rect.width * other.rect.height) else { continue }
                findings.append(Finding(title: L("文字区域可能重叠"), rect: rect.union(other.rect)))
                break
            }
        }
        return findings
    }

    private static func uniform(_ image: CGImage) -> Bool {
        var gray = [UInt8](repeating: 0, count: 32 * 32)
        return gray.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 32, height: 32, bitsPerComponent: 8,
                    bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 32))
            return Int(bytes.max() ?? 255) - Int(bytes.min() ?? 0) < 8
        }
    }
}
