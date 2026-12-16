import AppKit

@main struct IssueInboxLayoutSmoke {
    @MainActor static func main() async throws {
        guard ProcessInfo.processInfo.environment["SIMGRID_TEST_ISSUE_DIRECTORY"] != nil else {
            throw failure("Supply an isolated issue directory")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let frame = CGContext(data: nil, width: 360, height: 780, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        frame.setFillColor(NSColor.white.cgColor)
        frame.fill(CGRect(x: 0, y: 0, width: 360, height: 780))
        let issue = IssueAnnotation(frame: frame.makeImage()!, point: CGPoint(x: 0.5, y: 0.6))
        var idsByNote: [String: String] = [:]
        for number in 1...3 {
            let note = "第 \(number) 条问题的说明"
            idsByNote[note] = try issue.save(note: note, device: "simulator-test", name: "iPhone 测试")
        }

        IssueInbox.shared.show()
        guard let window = app.windows.first(where: { $0.title == L("DeviceLoomAI · 问题清单") }),
              let content = window.contentView,
              let table = views(content).compactMap({ $0 as? NSTableView }).first,
              let scroll = table.enclosingScrollView else {
            throw failure("The issue list did not open")
        }
        defer { window.close() }
        for _ in 0..<60 where table.numberOfRows != 3 {
            try await Task.sleep(for: .milliseconds(40))
        }
        guard table.numberOfRows == 3 else { throw failure("The fixture issues were not loaded") }

        func verifyList() throws {
            content.layoutSubtreeIfNeeded()
            let viewport = content.convert(scroll.bounds, from: scroll)
            let rows = table.rows(in: scroll.documentVisibleRect)
            guard viewport.minX < 24, viewport.height >= content.bounds.height - 88,
                  content.bounds.contains(viewport), rows.length == 3 else {
                throw failure("Clipped issue list: viewport \(viewport), content \(content.bounds), rows \(rows)")
            }
            let noteColumn = table.rect(ofColumn: table.numberOfColumns - 1)
            guard noteColumn.minX < scroll.contentSize.width - 48, noteColumn.maxX <= scroll.contentSize.width + 2 else {
                throw failure("The issue description column has no visible space: \(noteColumn), viewport \(scroll.contentSize), widths \(table.tableColumns.map(\.width))")
            }
        }

        try verifyList()
        guard let deleteButton = views(content).compactMap({ $0 as? NSButton }).first(where: { $0.title == L("删除…") }),
              !deleteButton.isEnabled else { throw failure("Deletion must be disabled without a selection") }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        window.setContentSize(CGSize(width: 700, height: 380))
        try verifyList()
        guard let imageView = views(content).compactMap({ $0 as? NSImageView }).first(where: {
            $0.accessibilityLabel() == L("带气泡的截图") && $0.image != nil
        }) else { throw failure("The selected issue did not load its screenshot") }
        let preview = content.convert(imageView.bounds, from: imageView)
        guard preview.width >= 100, preview.height >= 180, content.bounds.contains(preview) else {
            throw failure("Clipped screenshot preview: \(preview)")
        }
        print("The issue list shows all three rows on opening and at minimum size; the selected screenshot fits.")

        guard deleteButton.isEnabled, content.bounds.contains(content.convert(deleteButton.bounds, from: deleteButton)),
              let note = (table.view(atColumn: 4, row: 0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue,
              let selectedID = idsByNote[note] else { throw failure("The selected issue has no visible delete action") }
        let selectedFolder = IssueAnnotation.root.appendingPathComponent(selectedID).path
        deleteButton.performClick(nil)
        guard let confirmation = window.attachedSheet else { throw failure("Deletion must ask for confirmation") }
        window.endSheet(confirmation, returnCode: .alertFirstButtonReturn)
        guard FileManager.default.fileExists(atPath: selectedFolder), table.numberOfRows == 3 else {
            throw failure("Cancelling removed an issue")
        }

        deleteButton.performClick(nil)
        guard let confirmed = window.attachedSheet else { throw failure("The confirmation did not reopen") }
        window.endSheet(confirmed, returnCode: .alertSecondButtonReturn)
        for _ in 0..<60 where table.numberOfRows != 2 {
            try await Task.sleep(for: .milliseconds(40))
        }
        guard table.numberOfRows == 2, !FileManager.default.fileExists(atPath: selectedFolder),
              idsByNote.values.filter({ $0 != selectedID }).allSatisfy({
                  FileManager.default.fileExists(atPath: IssueAnnotation.root.appendingPathComponent($0).path)
              }) else { throw failure("Confirming must remove only the selected issue and its screenshot") }
        print("Cancelling leaves the issue intact. Confirming moves only the selected issue to Trash.")
    }

    private static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "IssueInboxLayoutSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
