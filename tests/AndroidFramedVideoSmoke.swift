import CoreVideo
import Foundation

@main struct AndroidFramedVideoSmoke {
    static func main() throws {
        let phone = CGSize(width: 1080, height: 2400)
        precondition(AndroidFramedPreview.maximumSize(native: phone, displayedShortEdge: 660) == 1408)
        precondition(AndroidFramedPreview.maximumSize(native: CGSize(width: 2400, height: 1080),
                                                     displayedShortEdge: 660) == 1408)
        precondition(AndroidFramedPreview.maximumSize(native: phone, displayedShortEdge: 0) == 1696)
        precondition(AndroidFramedPreview.maximumSize(native: phone, displayedShortEdge: 1024) == 1696)
        precondition(AndroidFramedPreview.maximumSize(native: .zero, displayedShortEdge: 660) == 0)
        let accessUnit = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let decoded = DispatchSemaphore(value: 0)
        let decoder = SGAndroidVideo { frame in
            if CVPixelBufferGetWidth(frame) == 144 && CVPixelBufferGetHeight(frame) == 256 {
                decoded.signal()
            }
        }
        let reader = AndroidVideoFraming()
        var wire = Data([0x68, 0x32, 0x36, 0x34]) // h264 codec ID
        wire.append(contentsOf: [0x80, 0, 0, 0, 0, 0, 0, 144, 0, 0, 1, 0])
        wire.append(contentsOf: [0x20, 0, 0, 0, 0, 0, 0, 1])
        var size = UInt32(accessUnit.count).bigEndian
        wire.append(withUnsafeBytes(of: &size) { Data($0) })
        wire.append(accessUnit)
        for offset in stride(from: 0, to: wire.count, by: 7) {
            try reader.feed(wire.subdata(in: offset..<min(wire.count, offset + 7))) {
                decoder.feedAccessUnit($0)
            }
        }
        guard decoded.wait(timeout: .now() + 3) == .success else {
            fatalError("The final H.264 access unit was not rendered without a following frame")
        }
        let invalid = AndroidVideoFraming()
        do {
            try invalid.feed(Data([0x68, 0x32, 0x36, 0x34, 0, 0, 0, 0, 0, 0, 0, 1, 0xff, 0xff, 0xff, 0xff])) { _ in }
            fatalError("An oversized frame was accepted")
        } catch AndroidVideoFraming.Invalid.packet {}
        print("A fragmented, standalone H.264 frame was rendered; an invalid packet was rejected")
    }
}
