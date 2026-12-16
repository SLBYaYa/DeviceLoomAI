import Cocoa

enum DeviceKeyboard {
    struct Key {
        let hid: Int
        let android: Int
    }

    enum Action {
        case text(String)
        case paste(String)
        case key(Key, NSEvent.ModifierFlags)

        func sendDirect(to channel: SGTouchChannel) -> Bool {
            switch self {
            case let .text(text) where text.utf8.count <= 64 && DeviceKeyboard.isASCII(text):
                for byte in text.utf8 {
                    let key = DeviceKeyboard.asciiKeys[byte]!
                    channel.pressKeyboard(usage: UInt(key.usage), modifiers: key.shift ? [NSNumber(value: 225)] : [])
                }
                return true
            case let .key(key, flags):
                channel.pressKeyboard(usage: UInt(key.hid),
                    modifiers: DeviceKeyboard.modifierKeys(flags).map { NSNumber(value: $0.hid) })
                return true
            default: return false
            }
        }

        var androidKeyCodes: [Int]? {
            switch self {
            case let .key(key, flags) where flags.intersection([.command, .control, .option, .shift]).isEmpty:
                return [key.android]
            case let .text(text):
                let codes = text.utf8.compactMap { byte -> Int? in
                    switch byte {
                    case 97...122: return Int(byte) - 97 + 29
                    case 48...57: return Int(byte) - 48 + 7
                    case 32: return 62
                    default: return nil
                    }
                }
                return !codes.isEmpty && codes.count == text.utf8.count ? codes : nil
            default: return nil
            }
        }

        var simulatorPasteText: String? {
            switch self {
            case let .paste(text): return text
            case let .text(text) where !DeviceKeyboard.isASCII(text): return text
            default: return nil
            }
        }

        func send(to simulator: String, android: AndroidDevice?) throws {
            if let android {
                try send(to: android)
                return
            }
            let target = ["--device", simulator]
            switch self {
            case let .text(text) where DeviceKeyboard.isASCII(text):
                _ = try DeviceTools.run("sim-use", ["type", "--stdin"] + target, input: Data(text.utf8))
            case let .text(text), let .paste(text):
                let state = try DeviceTools.run("sim-use", ["keyboard-state"] + target)
                if String(decoding: state, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "soft" {
                    throw DeviceTools.failure(L("请在 Simulator 的 I/O → Keyboard 中开启 Connect Hardware Keyboard 后重试。"))
                }
                _ = try DeviceTools.run("sim-use", ["paste", "--stdin"] + target, input: Data(text.utf8))
            case let .key(key, flags):
                let modifiers = DeviceKeyboard.modifierKeys(flags).map { String($0.hid) }
                let code = String(key.hid)
                let args = modifiers.isEmpty ? ["key", code] :
                    ["key-combo", "--modifiers", modifiers.joined(separator: ","), "--key", code]
                _ = try DeviceTools.run("sim-use", ["ios"] + args + target)
            }
        }

        private func send(to android: AndroidDevice) throws {
            switch self {
            case let .text(text) where DeviceKeyboard.isASCII(text),
                 let .paste(text) where DeviceKeyboard.isASCII(text):
                // The Android input utility treats the literal pair "%s" as a space.
                let parts = text.components(separatedBy: "%s")
                for (index, part) in parts.enumerated() {
                    let fragment = (index == 0 ? "" : "s") + part + (index + 1 == parts.count ? "" : "%")
                    if !fragment.isEmpty {
                        try android.keyboard(["text", fragment.replacingOccurrences(of: " ", with: "%s")])
                    }
                }
            case let .text(text), let .paste(text):
                _ = try DeviceTools.run("sim-use", ["type", "--stdin", "--device", android.serial], input: Data(text.utf8))
            case let .key(key, flags):
                let modifiers = DeviceKeyboard.modifierKeys(flags, android: true).map { String($0.android) }
                if modifiers.isEmpty {
                    try android.keyboard(["keyevent", String(key.android)])
                } else {
                    try android.keyboard(["keycombination"] + modifiers + [String(key.android)])
                }
            }
        }
    }

    static func isASCII(_ text: String) -> Bool {
        text.utf8.allSatisfy { (32...126).contains($0) }
    }

    private static let asciiKeys: [UInt8: (usage: Int, shift: Bool)] = {
        var keys: [UInt8: (Int, Bool)] = [32: (44, false)]
        func add(_ plain: String, _ shifted: String, codes: [Int]) {
            for (byte, code) in zip(plain.utf8, codes) {
                keys[byte] = (code, false)
            }
            for (byte, code) in zip(shifted.utf8, codes) {
                keys[byte] = (code, true)
            }
        }
        add("abcdefghijklmnopqrstuvwxyz", "ABCDEFGHIJKLMNOPQRSTUVWXYZ", codes: Array(4...29))
        add("1234567890", "!@#$%^&*()", codes: Array(30...39))
        add("-=[]\\;'\u{0060},./", "_+{}|:\"~<>?", codes: [45, 46, 47, 48, 49, 51, 52, 53, 54, 55, 56])
        return keys
    }()

    // NSEvent uses macOS virtual keycodes. Simulator HID and Android use different tables.
    static let editingKeys: [UInt16: Key] = [
        36: Key(hid: 40, android: 66), 76: Key(hid: 88, android: 160), // Return, keypad Enter
        51: Key(hid: 42, android: 67), 117: Key(hid: 76, android: 112), // Backspace, Delete
        48: Key(hid: 43, android: 61), 53: Key(hid: 41, android: 111), // Tab, Escape
        123: Key(hid: 80, android: 21), 124: Key(hid: 79, android: 22),
        125: Key(hid: 81, android: 20), 126: Key(hid: 82, android: 19),
        115: Key(hid: 74, android: 122), 119: Key(hid: 77, android: 123),
        116: Key(hid: 75, android: 92), 121: Key(hid: 78, android: 93)
    ]

    static let shortcuts: [String: Key] = [
        "a": Key(hid: 4, android: 29), "c": Key(hid: 6, android: 31),
        "x": Key(hid: 27, android: 52), "z": Key(hid: 29, android: 54)
    ]

    private static func modifierKeys(_ flags: NSEvent.ModifierFlags, android: Bool = false) -> [Key] {
        var keys: [Key] = []
        if flags.contains(.control) || (android && flags.contains(.command)) {
            keys.append(Key(hid: 224, android: 113))
        }
        if flags.contains(.shift) { keys.append(Key(hid: 225, android: 59)) }
        if flags.contains(.option) { keys.append(Key(hid: 226, android: 57)) }
        if flags.contains(.command) && !android { keys.append(Key(hid: 227, android: 117)) }
        return keys
    }
}

struct SimulatorClipboardBackup {
    private static var active: SimulatorClipboardBackup?
    static var isStaged: Bool { active != nil }
    private let clipboard: NSPasteboard
    private let items: [NSPasteboardItem]
    private let stagedChange: Int

    // Simulator may mirror the Mac clipboard back after pbcopy. Briefly stage
    // the same text on both sides and never overwrite a more recent Mac copy.
    init(text: String, clipboard: NSPasteboard = .general) throws {
        self.clipboard = clipboard
        let originalChange = clipboard.changeCount
        var total = 0
        items = try (clipboard.pasteboardItems ?? []).map { item in
            let saved = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type) else {
                    throw DeviceTools.failure(L("无法暂存 Mac 剪贴板，请先复制这段文字后再粘贴到模拟器。"))
                }
                total += data.count
                guard total <= 8 * 1024 * 1024, saved.setData(data, forType: type) else {
                    throw DeviceTools.failure(L("无法暂存 Mac 剪贴板，请先复制这段文字后再粘贴到模拟器。"))
                }
            }
            return saved
        }
        guard clipboard.changeCount == originalChange else {
            throw DeviceTools.failure(L("Mac 剪贴板刚刚更新，请重试模拟器输入。"))
        }
        clipboard.clearContents()
        guard clipboard.setString(text, forType: .string) else {
            if !items.isEmpty { clipboard.writeObjects(items) }
            throw DeviceTools.failure(L("无法写入模拟器粘贴所需的文字。"))
        }
        stagedChange = clipboard.changeCount
        Self.active = self
    }

    var isCurrent: Bool { clipboard.changeCount == stagedChange }

    func restore() {
        guard Self.active?.stagedChange == stagedChange else { return }
        defer { Self.active = nil }
        guard isCurrent else { return }
        clipboard.clearContents()
        if !items.isEmpty { clipboard.writeObjects(items) }
    }

    static func restoreIfStaged() { active?.restore() }

    static func copyToDevice(_ text: String, device: String, waitForMirror: Bool) throws -> Bool {
        let bytes = Data(text.utf8)
        _ = try DeviceTools.run("xcrun", ["simctl", "pbcopy", device], input: bytes)
        let deadline = ProcessInfo.processInfo.systemUptime + (waitForMirror ? 0.6 : 0)
        repeat {
            let copied = try DeviceTools.run("xcrun", ["simctl", "pbpaste", device])
            if copied == bytes || copied == Data((text + "\n").utf8) { return true }
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.035)
        } while true
    }
}

extension SimTile: NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        unmarkText()
        if let text = keyboardString(string), !text.isEmpty { queueKeyboard(.text(text)) }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        keyboardMarkedText = (string as? NSAttributedString) ??
            NSAttributedString(string: keyboardString(string) ?? "")
        keyboardSelection = selectedRange
    }

    func unmarkText() {
        keyboardMarkedText = NSAttributedString()
        keyboardSelection = NSRange(location: NSNotFound, length: 0)
    }

    func hasMarkedText() -> Bool { keyboardMarkedText.length > 0 }
    func markedRange() -> NSRange {
        NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: keyboardMarkedText.length)
    }
    func selectedRange() -> NSRange { keyboardSelection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard hasMarkedText(), range.location < keyboardMarkedText.length else { return nil }
        let clipped = NSIntersectionRange(markedRange(), range)
        actualRange?.pointee = clipped
        return keyboardMarkedText.attributedSubstring(from: clipped)
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = markedRange()
        let field = displayView.convert(NSRect(x: keyboardAnchor.x, y: keyboardAnchor.y,
                                               width: 2, height: 16), to: nil)
        return window?.convertToScreen(field) ?? .zero
    }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    private func keyboardString(_ value: Any) -> String? {
        (value as? String) ?? (value as? NSAttributedString)?.string
    }
}
