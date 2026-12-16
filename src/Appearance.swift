import AppKit
import Darwin

enum AppearanceMode: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: return L("跟随系统")
        case .light: return L("浅色")
        case .dark: return L("深色")
        }
    }

    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// The authenticated dashboard and the desktop app share this setting, including atomic file replacements.
final class AppAppearance: NSObject, NSMenuDelegate {
    static let shared = AppAppearance()
    private let file: URL
    private var source: DispatchSourceFileSystemObject?
    private(set) var mode: AppearanceMode = .system

    override init() {
        let root = ProcessInfo.processInfo.environment["SIMGRID_HOME"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SimGrid")
        file = root.appendingPathComponent("appearance")
        super.init()
    }

    func start() {
        guard source == nil else { return }
        let directory = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(directory.path, O_EVTONLY)
        if descriptor >= 0 {
            let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
            watcher.setEventHandler { [weak self] in self?.refresh() }
            watcher.setCancelHandler { close(descriptor) }
            source = watcher
            watcher.resume()
        }
        refresh()
    }

    deinit { source?.cancel() }

    private func refresh() {
        let stored = try? String(contentsOf: file, encoding: .utf8)
        let value = AppearanceMode(rawValue: stored?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? .system
        apply(value)
    }

    private func apply(_ value: AppearanceMode) {
        mode = value
        if NSApp.appearance?.name != value.appearance?.name {
            NSApp.appearance = value.appearance
        }
    }

    func set(_ value: AppearanceMode) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (value.rawValue + "\n").write(to: file, atomically: true, encoding: .utf8)
        apply(value)
    }

    private func addChoices(to menu: NSMenu) {
        for value in AppearanceMode.allCases {
            let item = NSMenuItem(title: value.title, action: #selector(selectMode(_:)), keyEquivalent: "")
            item.representedObject = value.rawValue
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: L("语言"), action: nil, keyEquivalent: "")
        for language in AppLanguage.allCases {
            let item = menu.addItem(withTitle: language.title, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = language
            item.state = language == AppLanguage.current ? .on : .off
            item.toolTip = L("语言（切换后重新打开）")
        }
        menu.delegate = self
        menuNeedsUpdate(menu)
    }

    func addSubmenu(to menu: NSMenu) {
        let parent = menu.addItem(withTitle: L("DeviceLoomAI 外观"), action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: L("DeviceLoomAI 外观"))
        addChoices(to: submenu)
        parent.submenu = submenu
    }

    func toolbarButton() -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        WorkbenchChrome.styleMenu(button)
        button.addItem(withTitle: "")
        button.item(at: 0)?.image = WorkbenchChrome.icon("circle.lefthalf.filled")
        button.setAccessibilityLabel(L("DeviceLoomAI 外观"))
        button.toolTip = L("DeviceLoomAI 外观")
        if let menu = button.menu { addChoices(to: menu) }
        return button
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items {
            if let raw = item.representedObject as? String {
                item.state = raw == mode.rawValue ? .on : .off
            }
        }
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let value = AppearanceMode(rawValue: raw) else { return }
        do { try set(value) } catch { NSApp.presentError(error) }
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? AppLanguage,
              value != AppLanguage.current, let delegate = NSApp.delegate as? Delegate else { return }
        delegate.changeLanguage(to: value)
    }
}
