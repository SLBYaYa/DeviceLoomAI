import SwiftUI

#if DEBUG && targetEnvironment(simulator)
import Darwin
import UIKit

// Developer opt-in for a single component. Each mounted slot has its own mailbox.
@MainActor
private final class SimGridViewLoader: ObservableObject {
    typealias Factory = @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer
    @Published private(set) var factory: Factory?
    private var watcher: DispatchSourceFileSystemObject?
    private var directory: URL?
    private var nonce = ""
    private var seen = ""

    func start(slot: String) {
        guard watcher == nil,
              slot.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}$"#, options: .regularExpression) != nil,
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let bundle = Bundle.main.bundleIdentifier else { return }
        let folder = caches.appendingPathComponent("SimGridLiveView").appendingPathComponent(slot)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let descriptor = open(folder.path, O_EVTONLY)
            guard descriptor >= 0 else { return }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
            source.setEventHandler { [weak self] in self?.consume() }
            source.setCancelHandler { close(descriptor) }
            directory = folder
            nonce = UUID().uuidString
            seen = ""
            watcher = source
            source.resume()
            #if arch(arm64)
            let arch = "arm64"
            #elseif arch(x86_64)
            let arch = "x86_64"
            #else
            let arch = "unknown"
            #endif
            try write(["protocol":1, "session":nonce, "bundle":bundle, "slot":slot, "pid":getpid(),
                       "arch":arch, "os":UIDevice.current.systemVersion], as: "host.json")
        } catch {
            stop()
            NSLog("SimGridLiveView: %@", error.localizedDescription)
        }
    }

    func stop() {
        watcher?.cancel()
        watcher = nil
        if let directory, let host = try? dictionary(at: directory.appendingPathComponent("host.json")),
           host["session"] as? String == nonce {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("host.json"))
        }
        directory = nil
    }

    private func dictionary(at url: URL) throws -> [String:Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String:Any] ?? [:]
    }

    private func write(_ values: [String:Any], as filename: String) throws {
        guard let directory else { return }
        let data = try JSONSerialization.data(withJSONObject: values)
        try data.write(to: directory.appendingPathComponent(filename), options: .atomic)
    }

    private func consume() {
        guard let directory, let request = try? dictionary(at: directory.appendingPathComponent("request.json")),
              request["session"] as? String == nonce, let id = request["id"] as? String,
              UUID(uuidString:id)?.uuidString == id, seen != id else { return }
        seen = id
        var reply: [String:Any] = ["id":id, "session":nonce, "pid":getpid(), "ok":false]
        switch request["action"] as? String {
        case "reset":
            factory = nil
            reply["ok"] = true
        case "reload":
            let path = directory.appendingPathComponent(id + ".dylib").path
            if let library = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                if let symbol = dlsym(library, "simgrid_make_view") {
                    // SwiftUI may retain old view metadata. Keep loaded images mapped until process exit.
                    factory = unsafeBitCast(symbol, to: Factory.self)
                    reply["ok"] = true
                } else {
                    reply["error"] = "Missing view factory"
                }
            } else {
                reply["error"] = dlerror().map { String(cString:$0) } ?? "Component load failed"
            }
        default:
            reply["error"] = "Unknown component request"
        }
        try? write(reply, as: "reply.json")
    }
}
#endif

/// A named debug-only render slot. Host-owned Bindings remain alive when the render implementation changes.
public struct SimGridLiveView<Content: View>: View {
    private let slot: String
    private let bindings: [String:Any]
    private let content: Content
    #if DEBUG && targetEnvironment(simulator)
    @StateObject private var loader = SimGridViewLoader()
    #endif

    public init(_ slot: String, bindings: [String:Any] = [:], @ViewBuilder content: () -> Content) {
        self.slot = slot
        self.bindings = bindings
        self.content = content()
    }

    public var body: some View {
        #if DEBUG && targetEnvironment(simulator)
        Group {
            if let factory = loader.factory {
                let state = bindings as NSDictionary
                let pointer = withExtendedLifetime(state) {
                    factory(Unmanaged.passUnretained(state).toOpaque())
                }
                let box = Unmanaged<AnyObject>.fromOpaque(pointer).takeRetainedValue()
                if let view = box as? AnyView {
                    view
                } else {
                    Text("Invalid SimGrid view factory")
                }
            } else {
                content
            }
        }
        .onAppear { loader.start(slot:slot) }
        .onDisappear { loader.stop() }
        #else
        content
        #endif
    }
}
