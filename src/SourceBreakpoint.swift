import Cocoa

enum SourceBreakpoint {
    static func debugger(device: String, bundle: String, source: URL, line: Int) throws -> Process {
        guard line > 0 && line <= Int(UInt32.max) else { throw DeviceTools.failure(L("请输入有效的源码行号")) }
        let info = try DeviceTools.run("xcrun", ["simctl", "appinfo", device, bundle])
        guard let app = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any],
              app["ApplicationType"] as? String == "User",
              let folder = app["Bundle"] as? String, let url = URL(string: folder), url.isFileURL,
              let binary = app["CFBundleExecutable"] as? String else {
            throw DeviceTools.failure(L("请选择安装到该模拟器的开发 App"))
        }
        let result = try DeviceTools.run("xcrun", ["simctl", "launch", device, bundle])
        let reply = String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = bundle + ": "
        var path = [CChar](repeating: 0, count: 4096)
        guard reply.hasPrefix(prefix), let pid = Int32(reply.dropFirst(prefix.count)), pid > 0,
              proc_pidpath(pid, &path, UInt32(path.count)) > 0,
              URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath().path ==
                url.appendingPathComponent(binary).resolvingSymlinksInPath().path else {
            throw DeviceTools.failure(L("无法确定这个 App 在指定模拟器上的调试进程"))
        }
        // Pass the source path as encoded data, never as LLDB command syntax.
        let encoded = Data(source.path.utf8).base64EncodedString()
        let set = "script import base64; bp = lldb.target.BreakpointCreateByLocation(base64.b64decode('" +
            encoded + "').decode(), " + String(line) + "); print(bp)"
        let resume = L("script lldb.debugger.HandleCommand('continue') if bp.GetNumLocations() else print('断点无法解析，请使用与源码匹配的 Debug 构建和调试符号。')")
        let backtrace = "script lldb.debugger.HandleCommand('thread backtrace') if bp.GetNumLocations() and lldb.process.GetState()==lldb.eStateStopped else None"
        return try DeviceTools.process("xcrun", ["lldb", "--no-lldbinit", "--batch", "--attach-pid", String(pid),
            "-o", set, "-o", resume, "-o", backtrace, "-o", "process detach"])
    }
}
