import Cocoa
import WebKit

final class AgentPanel: NSObject, WKNavigationDelegate {
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 980, height: 730),
        styleMask: [.titled, .closable, .resizable, .miniaturizable],
        backing: .buffered, defer: false
    )
    private let browser: WKWebView
    private var loading = false
    private var servicePort: Int?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        browser = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        window.title = L("DeviceLoomAI · 开发 Agent")
        window.contentView = browser
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 540, height: 500)
        window.center()
        browser.navigationDelegate = self
    }

    func show(from parent: NSWindow?) {
        guard !loading else { return }
        let project = DeviceTools.projectRoot()
        let script = project.appendingPathComponent("scripts/dashboard.sh")
        let proc = Process()
        let output = Pipe()
        proc.executableURL = script
        proc.arguments = ["url"]
        proc.standardOutput = output
        proc.currentDirectoryURL = project
        proc.terminationHandler = { [weak self] completed in
            let data = output.fileHandleForReading.readDataToEndOfFile()
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading = false
                guard completed.terminationStatus == 0,
                      let text = String(data: data, encoding: .utf8),
                      var parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
                      parts.scheme == "http", parts.host == "127.0.0.1",
                      let port = parts.port, parts.fragment?.isEmpty == false else {
                    self.showError(from: parent)
                    return
                }
                let sameService = self.servicePort == port && self.browser.url != nil
                self.servicePort = port
                if !sameService {
                    parts.queryItems = [URLQueryItem(name: "panel", value: "agent"),
                                        URLQueryItem(name: "lang", value: AppLanguage.current.rawValue)]
                    if let url = parts.url { self.browser.load(URLRequest(url: url)) }
                }
                self.window.makeKeyAndOrderFront(nil)
            }
        }
        loading = true
        do { try proc.run() }
        catch { loading = false; showError(from: parent) }
    }

    private func showError(from parent: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = L("无法打开开发 Agent")
        alert.informativeText = L("请在 DeviceLoomAI 项目中运行 ./scripts/setup.sh 后重试。")
        if let parent { alert.beginSheetModal(for: parent) }
        else { alert.runModal() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        let local = url?.scheme == "http" && url?.host == "127.0.0.1" && url?.port == servicePort
        decisionHandler(local ? .allow : .cancel)
    }
}
