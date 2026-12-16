import AppKit

struct RepositoryUpdate {
    enum Notice: Equatable {
        case release(String)
        case source(String)

        var title: String {
            switch self {
            case .release(let tag): return L("新版已发布 · \(tag)")
            case .source: return L("GitHub 有新提交")
            }
        }

        var detail: String {
            switch self {
            case .release: return L("在 GitHub 发布页查看更新内容和下载项。")
            case .source(let sha): return L("main 已更新到 \(sha.prefix(7))，可下载该提交的源码。")
            }
        }

        var actionTitle: String {
            switch self {
            case .release: return L("查看发布")
            case .source: return L("下载源码")
            }
        }

        var url: URL {
            switch self {
            case .release(let tag): return repository.appendingPathComponent("releases/tag/\(tag)")
            case .source(let sha): return repository.appendingPathComponent("archive/\(sha).zip")
            }
        }
    }

    private static let repository = URL(string: "https://github.com/SLBYaYa/DeviceLoomAI")!
    private static let api = URL(string: "https://api.github.com/repos/SLBYaYa/DeviceLoomAI")!
    private let commit: String?
    private let release: String?
    private let session: URLSession

    init(bundle: Bundle = .main, session: URLSession = .shared) {
        commit = bundle.object(forInfoDictionaryKey: "DeviceLoomSourceCommit") as? String
        release = bundle.object(forInfoDictionaryKey: "DeviceLoomReleaseTag") as? String
        self.session = session
    }

    func check() async throws -> Notice? {
        if let release, let installed = Self.version(release) {
            let latest = Self.repository.appendingPathComponent("releases/latest")
            if let (_, response) = try? await get(latest, method: "HEAD"),
               let url = response.url, url.host == Self.repository.host,
               url.deletingLastPathComponent().path == Self.repository.appendingPathComponent("releases/tag").path,
               let published = Self.version(url.lastPathComponent), installed.lexicographicallyPrecedes(published) {
                return .release(url.lastPathComponent)
            }
        }
        guard let commit, Self.isCommit(commit) else { return nil }
        let (feed, _) = try await get(Self.repository.appendingPathComponent("commits/main.atom"))
        let document = try XMLDocument(data: feed, options: [.nodeLoadExternalEntitiesNever])
        let history = try document.nodes(forXPath: "//*[local-name()='entry']/*[local-name()='id']")
            .compactMap { $0.stringValue?.split(separator: "/").last.map(String.init) }.filter(Self.isCommit)
        guard let newest = history.first, newest != commit else { return nil }
        if history.contains(commit) { return .source(newest) }

        // The feed contains only recent commits. Verify older builds against GitHub's comparison API.
        var comparison = URLComponents(url: Self.api.appendingPathComponent("compare/\(commit)...\(newest)"), resolvingAgainstBaseURL: false)!
        comparison.queryItems = [URLQueryItem(name: "per_page", value: "1")]
        let (data, _) = try await get(comparison.url!)
        struct Direction: Decodable { let status: String; let ahead_by: Int }
        let direction = try JSONDecoder().decode(Direction.self, from: data)
        return direction.status == "ahead" && direction.ahead_by > 0 ? .source(newest) : nil
    }

    private func get(_ url: URL, method: String = "GET") async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = method
        request.setValue("DeviceLoomAI", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    private static func isCommit(_ sha: String) -> Bool {
        sha.range(of: #"^[0-9a-f]{40}$"#, options: .regularExpression) != nil
    }

    private static func version(_ tag: String) -> [Int]? {
        guard tag.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        let parts = tag.dropFirst().split(separator: ".").compactMap { Int($0) }
        return parts.count == 3 ? parts : nil
    }
}

final class UpdateBadge: NSView {
    private let client = RepositoryUpdate()
    private let glass = WorkbenchGlass(radius: 21)
    private lazy var button = WorkbenchButton(symbol: "arrow.down.to.line", label: L("有更新"),
                                              target: self, action: #selector(showUpdate))
    private let popover = NSPopover()
    private var notice: RepositoryUpdate.Notice?
    private var timer: Timer?
    private var checking = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        glass.autoresizingMask = [.width, .height]
        button.autoresizingMask = [.width, .height]
        button.isAccent = true
        addSubview(glass)
        addSubview(button)
        popover.behavior = .transient
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { timer?.invalidate() }

    override func layout() {
        super.layout()
        glass.frame = bounds
        button.frame = bounds.insetBy(dx: 4, dy: 4)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        guard window != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
        check()
    }

    private func check() {
        guard !checking else { return }
        checking = true
        Task { [weak self, client] in
            do {
                let notice = try await client.check()
                self?.notice = notice
                self?.isHidden = notice == nil
                self?.button.toolTip = notice?.title
            } catch {
                // A failed request should leave the last known update visible.
            }
            guard let self else { return }
            self.checking = false
        }
    }

    @objc private func showUpdate() {
        guard let notice else { return }
        let title = NSTextField(labelWithString: notice.title)
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: notice.detail)
        detail.textColor = .secondaryLabelColor
        let action = NSButton(title: notice.actionTitle, target: self, action: #selector(openUpdate))
        let box = NSStackView(views: [title, detail, action])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 8
        box.edgeInsets = NSEdgeInsets(top: 13, left: 13, bottom: 13, right: 13)
        box.frame = NSRect(x: 0, y: 0, width: 275, height: 110)
        detail.widthAnchor.constraint(lessThanOrEqualToConstant: 249).isActive = true
        let content = NSViewController()
        content.view = box
        popover.contentViewController = content
        popover.contentSize = box.frame.size
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    @objc private func openUpdate() {
        guard let notice else { return }
        popover.performClose(nil)
        NSWorkspace.shared.open(notice.url)
    }
}
