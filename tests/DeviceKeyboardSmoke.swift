import Cocoa

@main struct DeviceKeyboardSmoke {
    @MainActor static func main() throws {
        let simulator = SimTile(device: nil, name: "Keyboard fixture", udid: "00000000-0000-0000-0000-000000000012", index: 1)
        let android = SimTile(device: nil, name: "Android fixture", udid: "keyboard-fixture", index: 2,
                              android: AndroidDevice(serial: "keyboard-fixture", name: "Android fixture"))
        let phone = WiredIPhone(udid: "00008110-001C24580280401E", name: "USB iPhone")
        let wired = SimTile(device: nil, name: phone.name, udid: phone.udid, index: 3, wiredIPhone: phone)
        guard simulator.acceptsFirstResponder, android.acceptsFirstResponder,
              simulator as AnyObject is NSTextInputClient, android as AnyObject is NSTextInputClient,
              !wired.acceptsFirstResponder else {
            throw DeviceTools.failure("Interactive simulator cards did not accept Mac keyboard focus")
        }
        guard DeviceKeyboard.Action.text("az09 ").androidKeyCodes == [29, 54, 7, 16, 62],
              DeviceKeyboard.Action.text("A±").androidKeyCodes == nil,
              DeviceKeyboard.Action.key(.init(hid: 42, android: 67), []).androidKeyCodes == [67],
              DeviceKeyboard.Action.key(.init(hid: 42, android: 67), .command).androidKeyCodes == nil else {
            throw DeviceTools.failure("The fast Android keyboard path did not distinguish unmodified keys from text or shortcuts")
        }
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        clipboard.clearContents()
        clipboard.setString("Original", forType: .string)
        let staged = try SimulatorClipboardBackup(text: "测试", clipboard: clipboard)
        guard staged.isCurrent, clipboard.string(forType: .string) == "测试" else {
            throw DeviceTools.failure("Unicode text was not staged")
        }
        staged.restore()
        guard clipboard.string(forType: .string) == "Original" else {
            throw DeviceTools.failure("The prior clipboard could not be restored")
        }
        let superseded = try SimulatorClipboardBackup(text: "键盘", clipboard: clipboard)
        clipboard.clearContents()
        clipboard.setString("New user copy", forType: .string)
        superseded.restore()
        guard clipboard.string(forType: .string) == "New user copy" else {
            throw DeviceTools.failure("A newer copy was overwritten")
        }
        print("Each simulator card accepts text input; the screenshot-only iPhone card leaves keyboard focus elsewhere")
    }
}
