import Cocoa

final class IssueAnnotationEditor: NSObject, NSTextFieldDelegate, NSPopoverDelegate {
    private let popover = NSPopover()
    private let note = NSTextField(string: "")
    private let confirm = NSButton()
    private let status = NSTextField(labelWithString: "")
    var onSave: ((String) -> Void)?
    var onClose: (() -> Void)?

    override init() {
        super.init()
        let title = NSTextField(labelWithString: "标注问题")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        note.placeholderString = "描述这里的问题…"
        note.setAccessibilityLabel("问题说明")
        note.delegate = self
        note.target = self
        note.action = #selector(save)
        confirm.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "确认标注")
        confirm.toolTip = "确认标注"
        confirm.bezelStyle = .rounded
        confirm.target = self
        confirm.action = #selector(save)
        confirm.isEnabled = false
        let cancel = NSButton(title: "取消", target: self, action: #selector(close))
        cancel.keyEquivalent = "\u{1b}"
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        let input = NSStackView(views: [note, confirm, cancel])
        input.spacing = 6
        let stack = NSStackView(views: [title, input, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 338, height: 100))
        controller.view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -12),
            input.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        popover.contentViewController = controller
        popover.contentSize = controller.view.frame.size
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.delegate = self
    }

    func show(at location: CGPoint, in view: NSView) {
        popover.show(relativeTo: CGRect(x: location.x - 6, y: location.y - 6, width: 12, height: 12),
                     of: view, preferredEdge: location.y >= view.bounds.midY ? .minY : .maxY)
        note.window?.makeFirstResponder(note)
    }

    func controlTextDidChange(_ notification: Notification) { updateConfirmation() }

    private func updateConfirmation() {
        let count = note.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).count
        confirm.isEnabled = (1...IssueAnnotation.maximumLength).contains(count)
        status.stringValue = count > IssueAnnotation.maximumLength ? "请缩短到 \(IssueAnnotation.maximumLength) 字以内。" : ""
    }

    func saving() {
        note.isEnabled = false
        confirm.isEnabled = false
        status.stringValue = "正在保存…"
    }

    func failed() {
        note.isEnabled = true
        updateConfirmation()
        status.stringValue = "保存失败，请重试。"
    }

    @objc func close() {
        popover.close()
        finish()
    }

    @objc private func save() {
        guard confirm.isEnabled else { return }
        onSave?(note.stringValue)
    }

    func popoverDidClose(_ notification: Notification) { finish() }

    private func finish() {
        let completion = onClose
        onClose = nil
        completion?()
    }
}
