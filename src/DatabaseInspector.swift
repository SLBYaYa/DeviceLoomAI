import Cocoa

final class DatabaseInspector: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let work = DispatchQueue(label: "DeviceLoom.DatabaseInspector", qos: .userInitiated)
    private var generation = UUID()
    private var devices: [AppDatabase.Device] = []
    private var applications: [AppDatabase.Application] = []
    private var files: [AppDatabase.File] = []
    private var currentFile: AppDatabase.File?
    private var session: AppDatabase.Session?
    private var rows: [[String]] = []
    private var offset = 0
    private var hasMore = false
    private var filter = ""

    private let device = NSPopUpButton()
    private let application = NSPopUpButton()
    private let file = NSPopUpButton()
    private let table = NSPopUpButton()
    private let search = NSSearchField()
    private let grid = NSTableView()
    private let dataScroll = NSScrollView()
    private let status = NSTextField(wrappingLabelWithString: L("选择设备和应用，或打开本机数据库。"))
    private lazy var refresh = WorkbenchButton(symbol: "arrow.clockwise", label: L("刷新数据库"), target: self, action: #selector(reload))
    private lazy var unlock = WorkbenchButton(symbol: "lock", title: L("使用 SQLCipher 密钥"), label: L("使用 SQLCipher 密钥"),
                                             target: self, action: #selector(unlockDatabase))
    private lazy var previous = WorkbenchButton(symbol: "chevron.left", label: L("上一页"), target: self, action: #selector(previousPage))
    private lazy var next = WorkbenchButton(symbol: "chevron.right", label: L("下一页"), target: self, action: #selector(nextPage))
    private let pageLabel = NSTextField(labelWithString: "")
    var onClose: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let heading = NSTextField(labelWithString: L("数据库"))
        heading.font = .systemFont(ofSize: 18, weight: .semibold)
        let open = WorkbenchButton(symbol: "folder", title: L("打开文件"), label: L("打开本机数据库"), target: self, action: #selector(openLocal))
        let close = WorkbenchButton(symbol: "xmark", label: L("关闭数据库面板"), target: self, action: #selector(closePanel))
        let tools = WorkbenchChrome.group([open, refresh, close], height: 32)
        for button in [open, refresh, close] { button.heightAnchor.constraint(equalToConstant: 24).isActive = true }
        for button in [refresh, close] { button.widthAnchor.constraint(equalToConstant: 27).isActive = true }
        let header = NSStackView(views: [heading, NSView(), tools])
        header.alignment = .centerY
        header.spacing = 8

        let pickers = [(device, L("设备"), #selector(selectDevice)), (application, L("应用"), #selector(selectApplication)),
                       (file, L("数据库文件"), #selector(selectFile)), (table, L("数据表"), #selector(selectTable))]
        for (picker, label, action) in pickers {
            picker.target = self
            picker.action = action
            picker.setAccessibilityLabel(label)
            picker.controlSize = .regular
            picker.cell?.lineBreakMode = .byTruncatingMiddle
            picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        search.placeholderString = L("筛选当前表，按回车")
        search.setAccessibilityLabel(L("筛选当前表"))
        search.target = self
        search.action = #selector(applyFilter)
        let captions = pickers.map { NSTextField(labelWithString: $0.1) }
        let captionWidth = max(68, captions.map { $0.fittingSize.width }.max() ?? 0)
        let selectors = zip(pickers, captions).map { entry, caption -> NSView in
            let picker = entry.0
            caption.textColor = WorkbenchChrome.muted
            caption.widthAnchor.constraint(equalToConstant: captionWidth).isActive = true
            let row = NSStackView(views: [caption, picker])
            row.alignment = .centerY
            row.spacing = 6
            picker.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -(captionWidth + 6)).isActive = true
            return row
        }

        dataScroll.borderType = .noBorder
        dataScroll.drawsBackground = false
        dataScroll.wantsLayer = true
        dataScroll.layer?.cornerRadius = 8
        dataScroll.layer?.masksToBounds = true
        dataScroll.layer?.borderWidth = 0.6
        dataScroll.scrollerStyle = .overlay
        dataScroll.autohidesScrollers = true
        dataScroll.hasHorizontalScroller = true
        dataScroll.hasVerticalScroller = true
        dataScroll.verticalScroller = WorkbenchScroller(frame: NSRect(x: 0, y: 0, width: 12, height: 100))
        dataScroll.documentView = grid
        grid.headerView = NSTableHeaderView()
        grid.backgroundColor = .clear
        grid.rowHeight = 24
        grid.usesAlternatingRowBackgroundColors = false
        grid.columnAutoresizingStyle = .noColumnAutoresizing
        grid.allowsColumnResizing = true
        grid.gridStyleMask = [.solidVerticalGridLineMask]
        grid.dataSource = self
        grid.delegate = self
        grid.setAccessibilityLabel(L("数据库记录"))

        status.textColor = WorkbenchChrome.muted
        status.font = .systemFont(ofSize: 12)
        pageLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        pageLabel.textColor = WorkbenchChrome.muted
        let pager = WorkbenchChrome.group([previous, next], height: 28)
        for control in [previous, next] {
            control.heightAnchor.constraint(equalToConstant: 22).isActive = true
            control.widthAnchor.constraint(equalToConstant: 26).isActive = true
        }
        let footer = NSStackView(views: [pageLabel, NSView(), pager])
        footer.alignment = .centerY

        let content = NSStackView(views: [header] + selectors + [search, status, unlock, dataScroll, footer])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.detachesHiddenViews = true
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            dataScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
        ] + ([header] + selectors + [search, status, dataScroll, footer]).map { $0.widthAnchor.constraint(equalTo: content.widthAnchor) })
        populate(device, [], placeholder: L("选择设备"))
        populate(application, [], placeholder: L("选择应用"))
        resetFiles()
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dataScroll.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(opaque ? 1 : 0.45).cgColor
            dataScroll.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    func setDevices(_ list: [AppDatabase.Device], preferred: String? = nil) {
        let selected = selectedDevice?.id
        guard devices != list || (preferred != nil && selected != preferred) else { return }
        devices = list
        populate(device, list.map(\.name), placeholder: L("选择设备"))
        if let index = list.firstIndex(where: { $0.id == (preferred ?? selected) }) {
            device.selectItem(at: index + 1)
        }
        if selectedDevice?.id != selected { selectDevice() }
    }

    private var selectedDevice: AppDatabase.Device? {
        let index = device.indexOfSelectedItem - 1
        return devices.indices.contains(index) ? devices[index] : nil
    }

    private var selectedApplication: AppDatabase.Application? {
        let index = application.indexOfSelectedItem - 1
        return applications.indices.contains(index) ? applications[index] : nil
    }

    private func populate(_ picker: NSPopUpButton, _ titles: [String], placeholder: String) {
        picker.removeAllItems()
        picker.addItem(withTitle: placeholder)
        for (index, title) in titles.enumerated() {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.tag = index + 1
            picker.menu?.addItem(item)
        }
        picker.selectItem(at: 0)
        picker.isEnabled = !titles.isEmpty
    }

    private func resetFiles() {
        files = []
        populate(file, [], placeholder: L("选择文件"))
        resetDatabase()
    }

    private func resetDatabase() {
        currentFile = nil
        session = nil
        unlock.isHidden = true
        populate(table, [], placeholder: L("选择数据表"))
        search.isEnabled = false
        search.stringValue = ""
        filter = ""
        offset = 0
        clearRows()
    }

    private func clearRows() {
        rows.removeAll()
        hasMore = false
        grid.usesAlternatingRowBackgroundColors = false
        for column in grid.tableColumns { grid.removeTableColumn(column) }
        grid.reloadData()
        updatePagination()
    }

    private func perform<T>(_ task: @escaping () throws -> T, completion: @escaping (Result<T, Error>) -> Void) {
        let ticket = UUID()
        generation = ticket
        work.async { [weak self] in
            let result = Result(catching: task)
            DispatchQueue.main.async { [weak self] in
                guard self?.generation == ticket else { return }
                completion(result)
            }
        }
    }

    @objc private func closePanel() { onClose?() }

    @objc private func selectDevice() {
        generation = UUID()
        applications = []
        populate(application, [], placeholder: L("选择应用"))
        resetFiles()
        guard let selectedDevice else {
            status.stringValue = L("选择设备和应用，或打开本机数据库。")
            return
        }
        if selectedDevice.connection == .exportOnly {
            status.stringValue = L("可用「打开文件」查看从 iPhone 或 iPad 应用导出的 SQLite 数据库。")
            return
        }
        status.stringValue = L("正在读取应用列表…")
        perform({ try AppDatabase.applications(selectedDevice) }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let applications):
                self.applications = applications
                self.populate(self.application, applications.map(\.name), placeholder: L("选择应用"))
                self.status.stringValue = applications.isEmpty ? L("这台设备没有可列出的应用。") : L("选择要检查的应用。")
            case .failure(let error): self.status.stringValue = error.localizedDescription
            }
        }
    }

    @objc private func selectApplication() {
        generation = UUID()
        resetFiles()
        guard let selectedDevice, let selectedApplication else {
            status.stringValue = L("选择要检查的应用。")
            return
        }
        status.stringValue = L("正在查找数据库文件…")
        perform({ try AppDatabase.databases(selectedApplication, on: selectedDevice) }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let files):
                self.files = files
                self.populate(self.file, files.map(\.title), placeholder: L("选择文件"))
                self.status.stringValue = files.isEmpty ? L("应用目录中没有找到数据库。也可以打开本机导出的文件。") : L("选择要预览的数据库文件。")
            case .failure(let error): self.status.stringValue = error.localizedDescription
            }
        }
    }

    @objc private func selectFile() {
        generation = UUID()
        resetDatabase()
        let index = file.indexOfSelectedItem - 1
        guard files.indices.contains(index) else {
            status.stringValue = L("选择要预览的数据库文件。")
            return
        }
        open(files[index])
    }

    @objc private func openLocal() {
        let panel = NSOpenPanel()
        panel.message = L("打开 SQLite 或 SQLCipher 文件")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let self, let url = panel.url else { return }
            self.file.selectItem(at: 0)
            self.resetDatabase()
            self.open(.local(url, url.lastPathComponent))
        }
    }

    private func open(_ file: AppDatabase.File, key: String? = nil, compatibility: Int = 4) {
        let previousTable = table.indexOfSelectedItem > 0 ? table.titleOfSelectedItem : nil
        currentFile = file
        session = nil
        unlock.isHidden = true
        populate(table, [], placeholder: L("选择数据表"))
        search.isEnabled = false
        clearRows()
        status.stringValue = L("正在打开 \(file.title)…")
        perform({ try AppDatabase.Session(file: file, key: key, compatibility: compatibility) }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let session):
                self.session = session
                self.populate(self.table, session.tables, placeholder: L("选择数据表"))
                if let previousTable, let tableIndex = session.tables.firstIndex(of: previousTable) {
                    self.table.selectItem(at: tableIndex + 1)
                    self.selectTable()
                } else {
                    self.status.stringValue = session.tables.isEmpty ? L("数据库中没有可预览的数据表。") : L("\(file.title) · \(session.tables.count) 张表 · 只读")
                }
            case .failure(let error):
                self.status.stringValue = error.localizedDescription
                self.unlock.isHidden = (error as? AppDatabase.OpenError) == nil
            }
        }
    }

    @objc private func unlockDatabase() {
        guard let currentFile, let window else { return }
        let alert = NSAlert()
        alert.messageText = L("打开 SQLCipher 数据库")
        alert.informativeText = L("请输入应用提供的开发密钥。保留 32 字节明文文件头的库需要选择 SQLCipher 4，并输入包含盐值的完整 x'…' 密钥。密钥仅用于本次预览。")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 34, width: 290, height: 26))
        field.placeholderString = L("开发密钥")
        let version = NSPopUpButton(frame: NSRect(x: 0, y: 2, width: 290, height: 26))
        version.addItems(withTitles: ["SQLCipher 4", "SQLCipher 3"])
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: 62))
        form.addSubview(field)
        form.addSubview(version)
        alert.accessoryView = form
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: L("打开"))
        alert.addButton(withTitle: L("取消"))
        alert.beginSheetModal(for: window) { [weak self] result in
            guard result == .alertFirstButtonReturn else { return }
            self?.open(currentFile, key: field.stringValue, compatibility: version.indexOfSelectedItem == 0 ? 4 : 3)
            field.stringValue = ""
        }
    }

    @objc private func reload() {
        guard let currentFile else {
            if selectedApplication != nil { selectApplication() } else { selectDevice() }
            return
        }
        open(currentFile, key: session?.key, compatibility: session?.compatibility ?? 4)
    }

    @objc private func selectTable() {
        generation = UUID()
        filter = ""
        search.stringValue = ""
        search.isEnabled = table.indexOfSelectedItem > 0
        offset = 0
        clearRows()
        if search.isEnabled { loadPage() } else { status.stringValue = L("选择要查看的数据表。") }
    }

    @objc private func applyFilter() {
        filter = search.stringValue
        offset = 0
        loadPage()
    }

    @objc private func previousPage() {
        offset = max(0, offset - AppDatabase.pageSize)
        loadPage()
    }

    @objc private func nextPage() {
        offset += AppDatabase.pageSize
        loadPage()
    }

    private func loadPage() {
        guard let session, table.indexOfSelectedItem > 0, let name = table.titleOfSelectedItem else { return }
        let offset = offset
        let filter = filter
        status.stringValue = L("正在读取 \(name)…")
        previous.isEnabled = false
        next.isEnabled = false
        perform({ try session.page(table: name, offset: offset, filter: filter) }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let page):
                if self.grid.tableColumns.map(\.title) != page.columns {
                    for column in self.grid.tableColumns { self.grid.removeTableColumn(column) }
                    for (index, title) in page.columns.enumerated() {
                        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
                        column.title = title
                        column.width = max(104, min(200, CGFloat(title.count * 9 + 30)))
                        column.minWidth = 66
                        self.grid.addTableColumn(column)
                    }
                }
                self.rows = page.rows
                self.hasMore = page.hasMore
                self.grid.usesAlternatingRowBackgroundColors = !page.rows.isEmpty
                self.grid.reloadData()
                if !page.rows.isEmpty { self.grid.scrollRowToVisible(0) }
                self.status.stringValue = page.rows.isEmpty ? L("\(name) · 没有匹配的记录") : L("\(name) · 只读")
            case .failure(let error):
                self.clearRows()
                self.status.stringValue = error.localizedDescription
            }
            self.updatePagination()
        }
    }

    private func updatePagination() {
        previous.isEnabled = session != nil && offset > 0
        next.isEnabled = hasMore
        pageLabel.stringValue = rows.isEmpty ? "" : L("第 \(offset + 1)–\(offset + rows.count) 条")
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let id = tableColumn?.identifier.rawValue,
              let index = Int(id), rows[row].indices.contains(index) else { return nil }
        let reuse = NSUserInterfaceItemIdentifier("databaseValue")
        let cell = (tableView.makeView(withIdentifier: reuse, owner: self) as? NSTextField) ?? NSTextField(labelWithString: "")
        cell.identifier = reuse
        cell.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        cell.lineBreakMode = .byTruncatingTail
        cell.isSelectable = true
        cell.stringValue = rows[row][index]
        cell.toolTip = rows[row][index]
        return cell
    }
}
