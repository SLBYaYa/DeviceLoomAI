import Foundation

struct CaptureRuntime {
    private let files = FileManager.default
    let scripts: URL
    private let bundledPython: URL?
    let projectPython: URL
    let storage: URL

    init(bundle: Bundle = .main, storage: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/SimGrid/capture-runtime", isDirectory: true)) {
        let project = DeviceTools.projectRoot(for: bundle)
        let bundled = bundle.resourceURL?.appendingPathComponent("CaptureEngine", isDirectory: true)
        scripts = bundled.flatMap {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("capture_service.py").path) ? $0 : nil
        } ?? project.appendingPathComponent("agent", isDirectory: true)
        bundledPython = bundle.resourceURL?.appendingPathComponent("Runtime/build/agent-venv/bin/python")
        projectPython = project.appendingPathComponent("build/capture-venv/bin/python")
        self.storage = storage
    }

    private var venv: URL { storage.appendingPathComponent("venv", isDirectory: true) }
    private var python: URL { venv.appendingPathComponent("bin/python") }
    private var ready: URL { storage.appendingPathComponent("mitmproxy-12.ready") }

    var installedPython: URL? {
        if let bundledPython, files.isExecutableFile(atPath: bundledPython.path) { return bundledPython }
        if files.fileExists(atPath: ready.path), files.isExecutableFile(atPath: python.path) { return python }
        return files.isExecutableFile(atPath: projectPython.path) ? projectPython : nil
    }

    func script(_ name: String) throws -> URL {
        let url = scripts.appendingPathComponent(name)
        guard files.fileExists(atPath: url.path) else { throw DeviceTools.failure(L("当前工作台安装包缺少抓包组件，请更新 DeviceLoomAI。")) }
        return url
    }

    func prepare() throws -> URL {
        _ = try script("capture_service.py")
        let validation = ["-B", "-c", "from mitmproxy.tools.dump import DumpMaster"]
        if let installedPython, (try? DeviceTools.run(installedPython.path, validation)) != nil { return installedPython }
        let lease = try DeviceTools.Lease("install", directory: storage, wait: true)
        return try withExtendedLifetime(lease) {
            if let installedPython, (try? DeviceTools.run(installedPython.path, validation)) != nil { return installedPython }
            let candidates = [ProcessInfo.processInfo.environment["PYTHON"], "python3.13", "python3.12", "python3.14", "python3"].compactMap { $0 }
            let version = ["-B", "-c", "import sys; sys.exit(sys.version_info < (3, 12))"]
            guard let base = candidates.first(where: { (try? DeviceTools.run($0, version)) != nil }) else {
                throw DeviceTools.failure(L("网络抓包需要 Python 3.12 或更新版本。安装后再点击开始，工作台会自动准备抓包。"))
            }
            _ = try DeviceTools.run(base, ["-m", "venv", venv.path])
            _ = try DeviceTools.run(python.path, ["-m", "pip", "--disable-pip-version-check", "--no-input", "--timeout", "20",
                                                 "--no-cache-dir", "install", "mitmproxy>=12.3,<13"])
            _ = try DeviceTools.run(python.path, validation)
            try Data().write(to: ready, options: .atomic)
            return python
        }
    }
}
