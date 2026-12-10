import CoreVideo
import Foundation

@main struct AndroidVideoSmoke {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { exit(2) }
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let lock = NSLock()
        var sizes: [String] = []
        let decoder = SGAndroidVideo { pixels in
            guard CVPixelBufferGetIOSurface(pixels) != nil else { return }
            lock.withLock {
                sizes.append("\(CVPixelBufferGetWidth(pixels))x\(CVPixelBufferGetHeight(pixels))")
            }
        }

        // Deliberately split a start code, and then feed the rest in uneven chunks.
        let sizesToFeed = [2, 3, 241, 2017, 871, 16391]
        var offset = 0, index = 0
        while offset < data.count {
            let end = min(offset + sizesToFeed[index % sizesToFeed.count], data.count)
            decoder.feed(data.subdata(in: offset..<end))
            offset = end
            index += 1
        }
        let deadline = Date().addingTimeInterval(3)
        while lock.withLock({ sizes.count < 10 }) && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let result = lock.withLock { sizes }
        guard result.count >= 10, Set(result) == ["144x256"] else {
            print("Unexpected decoded frames", result)
            exit(1)
        }
        print("Decoded \(result.count) complete H.264 frames with IOSurface output")
    }
}
