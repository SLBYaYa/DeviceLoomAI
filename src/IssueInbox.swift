import Cocoa
import ImageIO

final class IssueInbox: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    static let shared = IssueInbox()

    private enum Status: String, Decodable {
        case pending, inProgress = "in_progress", done

        var title: String {
            switch self {
            case .pending: return L("待处理")
            case .inProgress: return L("处理中")
            case .done: return L("已完成")
            }
        }
    }

    private struct Issue: Decodable, Equatable {
        let id, device, name, note, created_at: String
        let source: String?
        var status: Status { state ?? .pending }
        var state: Status?
        var screenshot: URL {
            IssueAnnotation.root.appendingPathComponent(id).appendingPathComponent("annotated.png")
        }
    }

    private struct State: Decodable {
        struct Entry: Decodable { let status: Status; let expires_at: Double? }
        let issues: [String: Entry]
    }

    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 580),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
    private let device = NSPopUpButton()
    private let status = NSPopUpButton()
    private let table = NSTableView()
    private let detail = NSImageView()
    private let largeImage = NSImageView()
    private lazy var previewWindow: NSPanel = {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 680),
                            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = L("标注截图")
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 260, height: 300)
        largeImage.imageScaling = .scaleProportionallyDown
        largeImage.setAccessibilityLabel(L("带气泡的标注原图"))
        panel.contentView = largeImage
        return panel
    }()
    private let note = NSTextField(wrappingLabelWithString: "")
    private let openImage = NSButton()
    private let deleteButton = NSButton()
    private let count = NSTextField(labelWithString: L("0 条问题"))
    private let thumbnails = NSCache<NSString, NSImage>()
    private let loader = DispatchQueue(label: "DeviceLoom.IssueInbox", qos: .utility)
    private var rows: [Issue] = []
    private var visible: [Issue] = []
    private var timer: Timer?
    private var loading = false
    private var deleting = false
    private var previewedIssueID: String?

    override init() {
        super.init()
        window.title = L("DeviceLoomAI · 问题清单")
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 700, height: 380)
        window.delegate = self
        window.center()
        thumbnails.countLimit = 100

        device.addItem(withTitle: L("全部设备"))
        device.setAccessibilityLabel(L("按设备筛选"))
        status.addItem(withTitle: L("全部状态"))
        status.setAccessibilityLabel(L("按状态筛选"))
        for state in [Status.pending, .inProgress, .done] {
            status.addItem(withTitle: state.title)
            status.lastItem?.representedObject = state.rawValue
        }
        for picker in [device, status] {
            picker.target = self
            picker.action = #selector(applyFilters)
        }
        count.textColor = .secondaryLabelColor
        let controls = NSStackView(views: [device, status, NSView(), count])
        controls.spacing = 8
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .lineBorder
        scroll.documentView = table
        table.autoresizingMask = [.width]
        table.style = .plain
        table.intercellSpacing = NSSize(width: 3, height: 2)
        table.rowHeight = 56
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for (id, title, width) in [("image", L("截图"), 56.0), ("name", L("设备"), 115.0),
                                   ("time", L("时间"), 108.0), ("state", L("状态"), 60.0),
                                   ("note", L("问题说明"), 150.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            if id == "image" { column.minWidth = 50 }
            if id == "note" { column.minWidth = 76 }
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        detail.imageScaling = .scaleProportionallyDown
        detail.setAccessibilityLabel(L("带气泡的截图"))
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        note.maximumNumberOfLines = 6
        note.setContentCompressionResistancePriority(.required, for: .vertical)
        openImage.title = L("打开原图")
        openImage.bezelStyle = .rounded
        openImage.target = self
        openImage.action = #selector(showOriginal)
        openImage.isEnabled = false
        deleteButton.title = L("删除…")
        deleteButton.bezelStyle = .rounded
        deleteButton.hasDestructiveAction = true
        deleteButton.target = self
        deleteButton.action = #selector(confirmDeletion)
        deleteButton.toolTip = L("将选中的问题和标注截图移到废纸篓")
        let inspector = NSView()
        let body = NSView()
        let content = NSView()
        window.contentView = content
        for (parent, children) in [(content, [controls, body]), (body, [scroll, inspector]),
                                    (inspector, [note, detail, openImage, deleteButton])] {
            for child in children {
                child.translatesAutoresizingMaskIntoConstraints = false
                parent.addSubview(child)
            }
        }
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            controls.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            controls.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            controls.heightAnchor.constraint(equalToConstant: 24),
            body.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            body.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 12),
            body.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            scroll.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: inspector.leadingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: body.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            inspector.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            inspector.topAnchor.constraint(equalTo: body.topAnchor),
            inspector.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            inspector.widthAnchor.constraint(equalTo: body.widthAnchor, multiplier: 0.32),
            note.leadingAnchor.constraint(equalTo: inspector.leadingAnchor),
            note.trailingAnchor.constraint(equalTo: inspector.trailingAnchor),
            note.topAnchor.constraint(equalTo: inspector.topAnchor),
            detail.leadingAnchor.constraint(equalTo: inspector.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: inspector.trailingAnchor),
            detail.topAnchor.constraint(equalTo: note.bottomAnchor, constant: 8),
            detail.bottomAnchor.constraint(equalTo: openImage.topAnchor, constant: -8),
            openImage.leadingAnchor.constraint(equalTo: inspector.leadingAnchor),
            openImage.bottomAnchor.constraint(equalTo: inspector.bottomAnchor),
            deleteButton.leadingAnchor.constraint(greaterThanOrEqualTo: openImage.trailingAnchor, constant: 8),
            deleteButton.trailingAnchor.constraint(equalTo: inspector.trailingAnchor),
            deleteButton.centerYAnchor.constraint(equalTo: openImage.centerYAnchor)
        ])
        updateDetail()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        refreshIfVisible()
        if timer == nil {
            let refresh = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refreshIfVisible() }
            RunLoop.main.add(refresh, forMode: .common)
            timer = refresh
        }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
    }

    func refreshIfVisible() {
        guard window.isVisible, !loading else { return }
        loading = true
        loader.async { [weak self] in
            let root = IssueAnnotation.root
            let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                         options: .skipsHiddenFiles)) ?? []
            let decoder = JSONDecoder()
            let state = (try? Data(contentsOf: root.appendingPathComponent("state.json")))
                .flatMap { try? decoder.decode(State.self, from: $0) }
            let now = Date().timeIntervalSince1970
            let issues = folders.compactMap { folder -> Issue? in
                let id = folder.lastPathComponent
                guard UUID(uuidString: id)?.uuidString.lowercased() == id,
                      let data = try? Data(contentsOf: folder.appendingPathComponent("issue.json")),
                      var issue = try? decoder.decode(Issue.self, from: data), issue.id == id,
                      FileManager.default.fileExists(atPath: issue.screenshot.path) else { return nil }
                if let entry = state?.issues[id], (entry.expires_at ?? .infinity) > now { issue.state = entry.status }
                return issue
            }.sorted { ($0.created_at, $0.id) > ($1.created_at, $1.id) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading = false
                guard self.rows != issues else { return }
                self.rows = issues
                self.updateDevices()
                self.applyFilters()
            }
        }
    }

    private func updateDevices() {
        let previous = device.selectedItem?.representedObject as? String
        var names: [String: String] = [:]
        for row in rows.reversed() { names[row.device] = row.name }
        let duplicateNames = Dictionary(grouping: names.keys, by: { names[$0] ?? "" })
        device.removeAllItems()
        device.addItem(withTitle: L("全部设备"))
        for (key, name) in names.sorted(by: { ($0.value, $0.key) < ($1.value, $1.key) }) {
            let title = (duplicateNames[name]?.count ?? 0) > 1 ? "\(name) · \(key.suffix(8))" : name
            device.menu?.addItem(withTitle: title, action: nil, keyEquivalent: "").representedObject = key
        }
        if let previous, let item = device.itemArray.first(where: { $0.representedObject as? String == previous }) {
            device.select(item)
        } else {
            device.selectItem(at: 0)
        }
    }

    @objc private func applyFilters() {
        let selected = selectedIssue?.id
        let target = device.selectedItem?.representedObject as? String
        let state = status.selectedItem?.representedObject as? String
        visible = rows.filter { (target == nil || $0.device == target) && (state == nil || $0.status.rawValue == state) }
        count.stringValue = L("\(visible.count) 条问题")
        table.deselectAll(nil)
        table.reloadData()
        if let selected, let index = visible.firstIndex(where: { $0.id == selected }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        updateDetail()
    }

    private var selectedIssue: Issue? {
        visible.indices.contains(table.selectedRow) ? visible[table.selectedRow] : nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row index: Int) -> NSView? {
        let issue = visible[index]
        let cell = NSTableCellView()
        if column?.identifier.rawValue == "image" {
            guard let image = thumbnail(for: issue) else { return cell }
            let button = NSButton(image: image, target: self, action: #selector(previewScreenshot(_:)))
            button.isBordered = false
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = L("点击查看大图")
            button.setAccessibilityLabel(L("预览标注截图"))
            button.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(button)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 44), button.heightAnchor.constraint(equalToConstant: 46),
                button.centerXAnchor.constraint(equalTo: cell.centerXAnchor), button.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }
        let value: String
        switch column?.identifier.rawValue {
        case "name": value = issue.source == "guest" ? L("共享 · \(issue.name)") : issue.name
        case "time":
            let date = ISO8601DateFormatter().date(from: issue.created_at)
            value = date.map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short) } ?? issue.created_at
        case "state": value = issue.status.title
        default: value = issue.note
        }
        let text = NSTextField(labelWithString: value)
        text.lineBreakMode = .byTruncatingTail
        text.toolTip = value
        if column?.identifier.rawValue == "state", issue.status == .done { text.textColor = .systemGreen }
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.textField = text
        cell.addSubview(text)
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func thumbnail(for issue: Issue) -> NSImage? {
        let id = issue.id as NSString
        if let thumbnail = thumbnails.object(forKey: id) { return thumbnail }
        let options = [kCGImageSourceThumbnailMaxPixelSize: 100, kCGImageSourceCreateThumbnailFromImageAlways: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(issue.screenshot as CFURL, nil),
              let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        let image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
        thumbnails.setObject(image, forKey: id)
        return image
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateDetail() }

    private func updateDetail() {
        let issue = selectedIssue
        note.stringValue = issue?.note ?? (rows.isEmpty ? L("暂无问题标注") : L("选择一条问题查看截图"))
        detail.image = issue.flatMap { NSImage(contentsOf: $0.screenshot) }
        openImage.isEnabled = detail.image != nil
        deleteButton.isEnabled = issue != nil && !deleting
    }

    @objc private func showOriginal() {
        if let selectedIssue { NSWorkspace.shared.open(selectedIssue.screenshot) }
    }

    @objc private func confirmDeletion() {
        guard let issue = selectedIssue, !deleting, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = L("删除这条问题？")
        alert.informativeText = L("\(issue.name)\n\(issue.note)\n\n问题和截图将移到废纸篓。")
        alert.addButton(withTitle: L("取消"))
        alert.addButton(withTitle: L("移到废纸篓")).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            self?.delete(issue)
        }
    }

    private func delete(_ issue: Issue) {
        deleting = true
        deleteButton.isEnabled = false
        loader.async { [weak self] in
            let result = Result { try IssueAnnotation.moveToTrash(issue.id) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.deleting = false
                switch result {
                case .success:
                    self.rows.removeAll { $0.id == issue.id }
                    self.thumbnails.removeObject(forKey: issue.id as NSString)
                    if self.previewedIssueID == issue.id {
                        self.previewWindow.orderOut(nil)
                        self.largeImage.image = nil
                        self.previewedIssueID = nil
                    }
                    self.updateDevices()
                    self.applyFilters()
                case .failure(let error):
                    self.updateDetail()
                    self.refreshIfVisible()
                    let alert = NSAlert(error: error)
                    alert.messageText = L("无法删除问题")
                    alert.informativeText = error.localizedDescription
                    alert.beginSheetModal(for: self.window)
                }
            }
        }
    }

    @objc private func previewScreenshot(_ sender: NSButton) {
        let row = table.row(for: sender)
        guard visible.indices.contains(row) else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        guard let image = detail.image else { return }
        previewedIssueID = visible[row].id
        largeImage.image = image
        if !previewWindow.isVisible {
            let screen = window.screen?.visibleFrame ?? window.frame
            let size = NSSize(width: min(580, screen.width), height: min(710, screen.height - 30))
            previewWindow.setFrame(NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                                          width: size.width, height: size.height), display: false)
        }
        previewWindow.makeKeyAndOrderFront(nil)
    }
}
