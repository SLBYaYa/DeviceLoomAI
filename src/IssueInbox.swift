import Cocoa
import ImageIO

private final class IssueTable: NSTableView {
    var onDelete: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 {
            if !event.isARepeat { onDelete?() }
            return
        }
        super.keyDown(with: event)
    }

    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
        // A checkbox or a status menu must work on the first click, even on an unselected row.
        if responder is NSButton { return true }
        return super.validateProposedFirstResponder(responder, for: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "a" {
            selectAll(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class IssueInbox: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    static let shared = IssueInbox()

    private enum Status: String, Decodable, CaseIterable {
        case pending, reproduced, inProgress = "in_progress", pendingRegression = "pending_regression", done, deferred

        var title: String {
            switch self {
            case .pending: return L("待修复")
            case .reproduced: return L("已复现")
            case .inProgress: return L("修复中")
            case .pendingRegression: return L("待回归")
            case .done: return L("已完成")
            case .deferred: return L("暂不处理")
            }
        }

        var color: NSColor {
            switch self {
            case .pending: return .systemOrange
            case .reproduced: return .systemIndigo
            case .inProgress: return .systemBlue
            case .pendingRegression: return .systemPurple
            case .done: return .systemGreen
            case .deferred: return .systemGray
            }
        }

        var marker: NSImage? {
            NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 7, weight: .medium))?
                .withSymbolConfiguration(.init(paletteColors: [color]))
        }
    }

    private struct Issue: Decodable, Equatable {
        let id, device, name, note, created_at: String
        let source: String?
        let app, expected, actual: String?
        let steps: [String]?
        var number: Int?
        var reference: String { number.map { "#\($0)" } ?? "" }
        var status: Status { state ?? .pending }
        var state: Status?
        var claimed: Bool?
        var screenshot: URL {
            IssueAnnotation.root.appendingPathComponent(id).appendingPathComponent("annotated.png")
        }
    }

    private struct State {
        private let url = IssueAnnotation.root.appendingPathComponent("state.json")
        private var document: [String: Any]
        private var issues: [String: [String: Any]]

        init() throws {
            do {
                let data = try Data(contentsOf: url)
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let entries = json["issues"] as? [String: [String: Any]], json["batches"] is [String: Any] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                document = json
                issues = entries
            } catch CocoaError.fileReadNoSuchFile {
                document = ["batches": [:]]
                issues = [:]
            }
        }

        func progress(_ id: String, now: Double) -> (status: Status, claimed: Bool) {
            guard let info = issues[id] else { return (.pending, false) }
            let hasClaim = info["batch_id"] != nil
            let expired = hasClaim && (info["expires_at"] as? Double ?? 0) <= now
            let key = expired ? "resume_status" : "status"
            return (Status(rawValue: info[key] as? String ?? "") ?? .pending, hasClaim && !expired)
        }

        func validate(_ selection: [Issue]) throws {
            let now = Date().timeIntervalSince1970
            for issue in selection {
                let current = progress(issue.id, now: now)
                guard !current.claimed, current.status == issue.status,
                      FileManager.default.fileExists(atPath: issue.screenshot.path) else {
                    throw CocoaError(.fileWriteFileExists, userInfo: [
                        NSLocalizedDescriptionKey: L("标注已变更或正在由 Agent 处理，请刷新后重试。")
                    ])
                }
            }
        }

        mutating func save(_ status: Status, for selection: [Issue]) throws {
            try validate(selection)
            for issue in selection {
                issues[issue.id] = ["status": status.rawValue]
            }
            document["issues"] = issues
            try JSONSerialization.data(withJSONObject: document).write(to: url, options: .atomic)
        }
    }

    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 580),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
    private let device = NSPopUpButton()
    private let status = NSPopUpButton()
    private let search = NSSearchField()
    private let progressPicker = NSPopUpButton()
    private let progressLabel = NSTextField(labelWithString: L("状态"))
    private let table = IssueTable()
    private let selectAll = NSButton(checkboxWithTitle: L("全选"), target: nil, action: nil)
    private let batchStatus = NSPopUpButton(frame: .zero, pullsDown: true)
    private let batchDelete = NSButton(title: L("删除所选…"), target: nil, action: nil)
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
    private let report = NSTextView.scrollableTextView()
    private lazy var note = report.documentView as! NSTextView
    private lazy var reportHeight = report.heightAnchor.constraint(equalToConstant: 20)
    private let inspector = NSView()
    private lazy var previewLimit = report.heightAnchor.constraint(lessThanOrEqualTo: inspector.heightAnchor,
                                                                   multiplier: 0.4, constant: -72)
    private let openImage = NSButton()
    private let deleteButton = NSButton()
    private let count = NSTextField(labelWithString: L("0 条问题"))
    private let thumbnails = NSCache<NSString, NSImage>()
    private let loader = DispatchQueue(label: "DeviceLoom.IssueInbox", qos: .utility)
    private var rows: [Issue] = []
    private var visible: [Issue] = []
    private var timer: Timer?
    private var loading = false
    private var busy = false
    private var reloading = false
    private var previewedIssueID: String?

    override init() {
        super.init()
        window.title = L("DeviceLoomAI · 问题清单")
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 700, height: 380)
        window.delegate = self
        window.center()
        thumbnails.countLimit = 100

        selectAll.identifier = .init("issueSelectAll")
        selectAll.target = self
        selectAll.action = #selector(toggleAll)
        selectAll.allowsMixedState = true
        selectAll.toolTip = L("全选或取消选择当前筛选结果")
        batchStatus.identifier = .init("issueBatchStatus")
        batchStatus.addItem(withTitle: L("修改状态"))
        batchStatus.setAccessibilityLabel(L("修改所选问题的状态"))
        batchDelete.identifier = .init("issueBatchDelete")
        batchDelete.bezelStyle = .rounded
        batchDelete.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        batchDelete.imagePosition = .imageLeading
        batchDelete.hasDestructiveAction = true
        batchDelete.target = self
        batchDelete.action = #selector(confirmDeletion)
        batchDelete.toolTip = L("将选中的问题和标注截图移到废纸篓")
        device.addItem(withTitle: L("全部设备"))
        device.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        device.widthAnchor.constraint(lessThanOrEqualToConstant: 200).isActive = true
        device.widthAnchor.constraint(greaterThanOrEqualToConstant: 82).isActive = true
        device.setAccessibilityLabel(L("按设备筛选"))
        status.addItem(withTitle: L("全部状态"))
        status.setAccessibilityLabel(L("按状态筛选"))
        for state in Status.allCases {
            let item = NSMenuItem(title: state.title, action: #selector(changeBatchStatus(_:)), keyEquivalent: "")
            item.target = self
            item.image = state.marker
            item.representedObject = state.rawValue
            batchStatus.menu?.addItem(item)
            for picker in [status, progressPicker] {
                picker.addItem(withTitle: state.title)
                picker.lastItem?.representedObject = state.rawValue
            }
        }
        progressPicker.identifier = .init("issueDetailStatus")
        progressPicker.setAccessibilityLabel(L("修改标注状态"))
        progressPicker.target = self
        progressPicker.action = #selector(changeProgress(_:))
        progressLabel.textColor = .secondaryLabelColor
        progressLabel.font = .systemFont(ofSize: 11, weight: .medium)
        let progress = NSStackView(views: [progressLabel, NSView(), progressPicker])
        progress.spacing = 6
        for picker in [device, status] {
            picker.target = self
            picker.action = #selector(applyFilters)
        }
        count.textColor = .secondaryLabelColor
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        count.setContentCompressionResistancePriority(.init(240), for: .horizontal)
        count.lineBreakMode = .byTruncatingTail
        search.placeholderString = L("编号")
        search.setAccessibilityLabel(L("按编号搜索"))
        search.toolTip = L("输入编号，如 #12 或 12")
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(applyFilters)
        search.widthAnchor.constraint(equalToConstant: 96).isActive = true
        let controls = NSStackView(views: [device, status, search, NSView(), count, selectAll, batchStatus, batchDelete])
        controls.spacing = 8
        controls.detachesHiddenViews = false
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
        table.allowsMultipleSelection = true
        table.onDelete = { [weak self] in self?.confirmDeletion() }
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for (id, title, width) in [("image", L("截图"), 76.0), ("number", L("编号"), 64.0), ("name", L("设备"), 106.0),
                                   ("time", L("时间"), 114.0), ("state", L("状态"), 114.0),
                                   ("note", L("问题说明"), 150.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            if id == "image" { column.minWidth = 74 }
            if id == "number" { column.minWidth = 56 }
            if id == "state" { column.minWidth = 110 }
            if id == "note" { column.minWidth = 76 }
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        detail.imageScaling = .scaleProportionallyDown
        detail.setAccessibilityLabel(L("带气泡的截图"))
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        report.drawsBackground = false
        report.autohidesScrollers = true
        report.hasVerticalScroller = true
        // Prefer the text's natural height over the image's, but scroll the
        // report before AppKit grows the window and moves the table rows.
        reportHeight.priority = .init(NSLayoutConstraint.Priority.defaultLow.rawValue + 1)
        note.drawsBackground = false
        note.isEditable = false
        note.isSelectable = true
        note.textContainer?.lineFragmentPadding = 0
        note.setAccessibilityLabel(L("问题说明"))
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
        let body = NSView()
        let content = NSView()
        window.contentView = content
        for (parent, children) in [(content, [controls, body]), (body, [scroll, inspector]),
                                    (inspector, [progress, report, detail, openImage, deleteButton])] {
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
            report.leadingAnchor.constraint(equalTo: inspector.leadingAnchor),
            report.trailingAnchor.constraint(equalTo: inspector.trailingAnchor),
            progress.topAnchor.constraint(equalTo: inspector.topAnchor),
            progress.heightAnchor.constraint(equalToConstant: 24),
            progress.leadingAnchor.constraint(equalTo: inspector.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: inspector.trailingAnchor),
            report.topAnchor.constraint(equalTo: progress.bottomAnchor, constant: 8),
            reportHeight,
            previewLimit,
            detail.leadingAnchor.constraint(equalTo: inspector.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: inspector.trailingAnchor),
            detail.topAnchor.constraint(equalTo: report.bottomAnchor, constant: 8),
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
        fitColumns()
        refreshIfVisible()
        if timer == nil {
            let refresh = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refreshIfVisible() }
            RunLoop.main.add(refresh, forMode: .common)
            timer = refresh
        }
    }

    func windowDidResize(_ notification: Notification) { fitColumns() }

    private func fitColumns() {
        guard let width = table.enclosingScrollView?.contentSize.width, width > 0 else { return }
        let compact = width < 550
        batchDelete.title = compact ? L("删除…") : L("删除所选…")
        table.tableColumn(withIdentifier: .init("time"))?.isHidden = compact
        table.tableColumn(withIdentifier: .init("name"))?.width = compact ? 72 : min(168, width * 0.21)
        table.tableColumn(withIdentifier: .init("time"))?.width = compact ? 76 : 88
        table.sizeLastColumnToFit()
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
    }

    func refreshIfVisible() {
        guard window.isVisible, !loading, !busy, window.attachedSheet == nil else { return }
        loading = true
        loader.async { [weak self] in
            let root = IssueAnnotation.root
            let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                         options: .skipsHiddenFiles)) ?? []
            let decoder = JSONDecoder()
            let numbers = folders.isEmpty ? [:] : (try? IssueAnnotation.withStateLock {
                try IssueAnnotation.numbersLocked(folders: folders)
            }) ?? [:]
            let state = try? State()
            let now = Date().timeIntervalSince1970
            let issues = folders.compactMap { folder -> Issue? in
                let id = folder.lastPathComponent
                guard UUID(uuidString: id)?.uuidString.lowercased() == id,
                      let data = try? Data(contentsOf: folder.appendingPathComponent("issue.json")),
                      var issue = try? decoder.decode(Issue.self, from: data), issue.id == id,
                      FileManager.default.fileExists(atPath: issue.screenshot.path) else { return nil }
                let progress = state?.progress(id, now: now)
                issue.number = numbers[id]
                issue.state = progress?.status
                issue.claimed = progress?.claimed
                return issue
            }.sorted { ($0.created_at, $0.number ?? 0) > ($1.created_at, $1.number ?? 0) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading = false
                guard !self.busy, self.window.attachedSheet == nil, self.rows != issues else { return }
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
        let selected = Set(selection.map(\.id))
        let target = device.selectedItem?.representedObject as? String
        let state = status.selectedItem?.representedObject as? String
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = Int(query.hasPrefix("#") ? String(query.dropFirst()) : query)
        reloading = true
        table.deselectAll(nil)
        visible = rows.filter {
            (target == nil || $0.device == target) && (state == nil || $0.status.rawValue == state) &&
                (query.isEmpty || (number != nil && $0.number == number))
        }
        table.reloadData()
        let indexes = IndexSet(visible.indices.filter { selected.contains(visible[$0].id) })
        table.selectRowIndexes(indexes, byExtendingSelection: false)
        reloading = false
        updateDetail()
    }

    private var selection: [Issue] {
        table.selectedRowIndexes.compactMap { visible.indices.contains($0) ? visible[$0] : nil }
    }

    private var selectedIssue: Issue? {
        table.numberOfSelectedRows == 1 && visible.indices.contains(table.selectedRow) ? visible[table.selectedRow] : nil
    }

    @objc private func toggleAll() {
        if table.numberOfSelectedRows == visible.count { table.deselectAll(nil) }
        else { table.selectAll(nil) }
        window.makeFirstResponder(table)
    }

    @objc private func toggleRow(_ sender: NSButton) {
        let row = table.row(for: sender)
        guard visible.indices.contains(row) else { return }
        if sender.state == .on { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: true) }
        else { table.deselectRow(row) }
        window.makeFirstResponder(table)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }

    @objc private func copyNumber(_ sender: NSButton) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(sender.title, forType: .string)
        sender.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: L("已复制"))
        sender.imagePosition = .imageOnly
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak sender] in
            sender?.imagePosition = .noImage
        }
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row index: Int) -> NSView? {
        let issue = visible[index]
        let cell = NSTableCellView()
        if column?.identifier.rawValue == "number" {
            let button = NSButton(title: issue.number == nil ? "—" : issue.reference, target: self, action: #selector(copyNumber(_:)))
            button.isEnabled = issue.number != nil
            button.isBordered = false
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            button.alignment = .left
            button.toolTip = L("点击复制问题编号") + " " + issue.reference
            button.setAccessibilityLabel(button.toolTip)
            button.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(button)
            NSLayoutConstraint.activate([
                button.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                button.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                button.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }
        if column?.identifier.rawValue == "image" {
            let checkbox = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleRow(_:)))
            checkbox.identifier = .init("issueCheckbox")
            checkbox.setAccessibilityLabel(L("选择问题 \(issue.note)"))
            checkbox.state = table.isRowSelected(index) ? .on : .off
            checkbox.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(checkbox)
            NSLayoutConstraint.activate([
                checkbox.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                checkbox.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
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
                button.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -3),
                button.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }
        if column?.identifier.rawValue == "state" {
            let picker = NSPopUpButton()
            picker.identifier = .init("issueRowStatus")
            picker.controlSize = .small
            picker.font = .systemFont(ofSize: 11, weight: .medium)
            picker.isBordered = false
            for state in Status.allCases {
                picker.addItem(withTitle: state.title)
                picker.lastItem?.representedObject = state.rawValue
                picker.lastItem?.image = state.marker
            }
            picker.selectItem(withTitle: issue.status.title)
            picker.target = self
            picker.action = #selector(changeProgress(_:))
            picker.isEnabled = !busy && issue.claimed != true
            if issue.claimed == true {
                picker.selectedItem?.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: L("Agent 已领取"))
            }
            picker.toolTip = issue.claimed == true ? L("Agent 释放任务后可手动修改状态") : L("修改标注状态")
            picker.setAccessibilityLabel(L("修改标注状态"))
            picker.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(picker)
            NSLayoutConstraint.activate([
                picker.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                picker.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                picker.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }
        let value: String
        switch column?.identifier.rawValue {
        case "name":
            switch issue.source {
            case "guest": value = L("共享 · \(issue.name)")
            case "agent": value = "AI · \(issue.name)"
            default: value = issue.name
            }
        case "time":
            let date = ISO8601DateFormatter().date(from: issue.created_at)
            value = date.map {
                DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .none) + "\n" +
                    DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short)
            } ?? issue.created_at
        default: value = issue.note
        }
        let text = NSTextField(labelWithString: value)
        if column?.identifier.rawValue == "time" {
            text.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            text.maximumNumberOfLines = 2
            text.usesSingleLineMode = false
        }
        text.lineBreakMode = .byTruncatingTail
        text.toolTip = column?.identifier.rawValue == "name" ? value + "\n" + issue.created_at : value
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

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !reloading { updateDetail() }
    }

    private func showReport(_ issue: Issue?) {
        let title = issue.map { "\($0.reference)  \($0.note)" } ?? (rows.isEmpty ? L("暂无问题标注") : L("选择一条问题查看截图"))
        let text = NSMutableAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: issue?.source == "agent" ? .semibold : .regular),
            .foregroundColor: NSColor.labelColor
        ])
        if let issue, issue.source == "agent" {
            func section(_ heading: String, _ value: String?) {
                guard let value, !value.isEmpty else { return }
                text.append(NSAttributedString(string: "\n\n" + heading + "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor
                ]))
                text.append(NSAttributedString(string: value, attributes: [
                    .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor
                ]))
            }
            section(L("Agent 自测"), issue.app ?? issue.name)
            section(L("复现步骤"), issue.steps?.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
            section(L("预期结果"), issue.expected)
            section(L("实际结果"), issue.actual)
        }
        note.textStorage?.setAttributedString(text)
        let size = NSSize(width: max(190, report.contentSize.width - 16), height: .greatestFiniteMagnitude)
        reportHeight.constant = ceil(text.boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + 4
        note.scrollToBeginningOfDocument(nil)
    }

    private func updateDetail() {
        let selected = selection
        let issue = selectedIssue
        let multiple = selected.count > 1
        let locked = selected.filter { $0.claimed == true }.count
        let canEdit = !busy && selected.count > locked
        count.stringValue = selected.isEmpty ? L("\(visible.count) 条问题") : L("已选 \(selected.count) / \(visible.count)")
        selectAll.isEnabled = !visible.isEmpty && !busy
        selectAll.state = selected.isEmpty ? .off : selected.count == visible.count ? .on : .mixed
        batchStatus.isEnabled = canEdit
        batchDelete.isEnabled = canEdit
        let imageColumn = table.column(withIdentifier: .init("image"))
        let stateColumn = table.column(withIdentifier: .init("state"))
        table.enumerateAvailableRowViews { [self] view, index in
            if let cell = view.view(atColumn: imageColumn) as? NSTableCellView,
               let check = cell.subviews.first(where: { $0.identifier?.rawValue == "issueCheckbox" }) as? NSButton {
                check.state = table.isRowSelected(index) ? .on : .off
            }
            if visible.indices.contains(index), let cell = view.view(atColumn: stateColumn) as? NSTableCellView,
               let picker = cell.subviews.first as? NSPopUpButton {
                picker.isEnabled = !busy && visible[index].claimed != true
            }
        }
        progressLabel.stringValue = multiple ? L("已选中 \(selected.count) 条问题") :
            issue?.claimed == true ? L("Agent 已领取") : L("状态")
        progressLabel.font = .systemFont(ofSize: multiple ? 13 : 11, weight: multiple ? .semibold : .medium)
        progressLabel.textColor = multiple ? .labelColor : .secondaryLabelColor
        progressPicker.isHidden = multiple
        openImage.isHidden = multiple
        deleteButton.isHidden = multiple
        previewLimit.isActive = !multiple
        if multiple {
            var summary = [L("使用顶部工具栏修改状态或删除所选问题。")]
            if locked > 0 { summary.append(L("将跳过 Agent 正在处理的 \(locked) 条问题。")) }
            let groups = Dictionary(grouping: selected, by: \.status)
            for state in Status.allCases {
                if let group = groups[state] { summary.append("\(state.title)    \(group.count)") }
            }
            note.string = summary.joined(separator: "\n\n")
            note.font = .systemFont(ofSize: 12)
            note.textColor = .labelColor
            reportHeight.constant = 240
            note.scrollToBeginningOfDocument(nil)
        } else {
            showReport(issue)
        }
        detail.image = issue.flatMap { NSImage(contentsOf: $0.screenshot) }
        openImage.isEnabled = detail.image != nil
        deleteButton.isEnabled = canEdit && !multiple
        progressPicker.selectItem(withTitle: issue?.status.title ?? "")
        if issue == nil { progressPicker.select(nil) }
        progressPicker.isEnabled = canEdit && !multiple
        progressPicker.toolTip = issue?.claimed == true ? L("Agent 释放任务后可手动修改状态") : L("修改标注状态")
    }

    @objc private func changeProgress(_ sender: NSPopUpButton) {
        guard sender.isEnabled, let key = sender.selectedItem?.representedObject as? String,
              let next = Status(rawValue: key) else { return }
        if sender === progressPicker {
            if let issue = selectedIssue { save(next, for: [issue]) }
        } else {
            let row = table.row(for: sender)
            if visible.indices.contains(row) { save(next, for: [visible[row]]) }
        }
    }

    @objc private func changeBatchStatus(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, let next = Status(rawValue: key) else { return }
        save(next, for: selection)
    }

    private func save(_ next: Status, for selection: [Issue]) {
        let targets = selection.filter { $0.claimed != true && $0.status != next }
        guard !busy, !targets.isEmpty else { return }
        let ids = Set(targets.map(\.id))
        busy = true
        updateDetail()
        loader.async { [weak self] in
            let result = Result {
                try IssueAnnotation.withStateLock {
                    var state = try State()
                    try state.save(next, for: targets)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                switch result {
                case .success:
                    for index in self.rows.indices where ids.contains(self.rows[index].id) {
                        self.rows[index].state = next
                    }
                    self.applyFilters()
                case .failure(let error): self.showError(error, title: L("无法更新标注状态"))
                }
            }
        }
    }

    private func showError(_ error: Error, title: String) {
        applyFilters()
        let alert = NSAlert(error: error)
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.beginSheetModal(for: window) { [weak self] _ in self?.refreshIfVisible() }
    }

    @objc private func showOriginal() {
        if let selectedIssue { NSWorkspace.shared.open(selectedIssue.screenshot) }
    }

    @objc private func confirmDeletion() {
        let selected = selection
        let targets = selected.filter { $0.claimed != true }
        guard !busy, let first = targets.first, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        if selected.count == 1 {
            alert.messageText = L("删除这条问题？")
            alert.informativeText = first.reference + "  " + L("\(first.name)\n\(first.note)\n\n问题和截图将移到废纸篓。")
        } else {
            alert.messageText = L("删除选中的 \(targets.count) 条问题？")
            alert.informativeText = L("所选问题及其截图将移到废纸篓。")
            let skipped = selected.count - targets.count
            if skipped > 0 { alert.informativeText += "\n" + L("将跳过 Agent 正在处理的 \(skipped) 条问题。") }
        }
        alert.addButton(withTitle: L("取消"))
        alert.addButton(withTitle: L("移到废纸篓")).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            self?.delete(targets)
        }
    }

    private func delete(_ targets: [Issue]) {
        busy = true
        updateDetail()
        let ids = targets.map(\.id)
        loader.async { [weak self] in
            let result = Result {
                try IssueAnnotation.moveToTrash(ids) { try State().validate(targets) }
            }
            // A filesystem error may occur after some of the folders have already moved.
            let removed = Set(targets.filter { !FileManager.default.fileExists(atPath: $0.screenshot.path) }.map(\.id))
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                self.rows.removeAll { removed.contains($0.id) }
                for id in removed { self.thumbnails.removeObject(forKey: id as NSString) }
                if let preview = self.previewedIssueID, removed.contains(preview) {
                    self.previewWindow.orderOut(nil)
                    self.largeImage.image = nil
                    self.previewedIssueID = nil
                }
                self.updateDevices()
                switch result {
                case .success: self.applyFilters()
                case .failure(let error): self.showError(error, title: L("无法删除问题"))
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
        previewWindow.title = visible[row].reference + "  " + L("标注截图")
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
