import AppKit

@main struct IssueInboxLayoutSmoke {
    @MainActor static func main() throws {
        guard ProcessInfo.processInfo.environment["SIMGRID_TEST_ISSUE_DIRECTORY"] != nil else {
            throw failure("Supply an isolated issue directory")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        var outcome: Result<Void, Error>?
        Task { @MainActor in
            do {
                try await exerciseInbox()
                outcome = .success(())
            } catch { outcome = .failure(error) }
            app.stop(nil)
            if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                app.postEvent(event, atStart: true)
            }
        }
        app.run()
        guard let outcome else { throw failure("AppKit stopped before the bulk tests finished") }
        try outcome.get()
    }

    @MainActor private static func exerciseInbox() async throws {
        let app = NSApplication.shared
        let frame = CGContext(data: nil, width: 360, height: 780, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        frame.setFillColor(NSColor.white.cgColor)
        frame.fill(CGRect(x: 0, y: 0, width: 360, height: 780))
        let issue = IssueAnnotation(frame: frame.makeImage()!, point: CGPoint(x: 0.5, y: 0.6))
        var idsByNote: [String: String] = [:]
        for number in 1...3 {
            let note = "第 \(number) 条问题的说明"
            idsByNote[note] = try issue.save(note: note, device: "simulator-test", name: "iPhone 测试").id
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
        func column(_ id: String) -> Int { table.column(withIdentifier: .init(id)) }
        guard column("number") >= 0,
              let search = views(content).compactMap({ $0 as? NSSearchField }).first else {
            throw failure("Missing permanent issue numbers or number search")
        }
        func searchFor(_ query: String) {
            search.stringValue = query
            search.sendAction(search.action, to: search.target)
        }
        searchFor("#2")
        guard table.numberOfRows == 1,
              let cell = table.view(atColumn: column("number"), row: 0, makeIfNecessary: true),
              let number = cell.subviews.compactMap({ $0 as? NSButton }).first, number.title == "#2",
              (table.view(atColumn: column("note"), row: 0, makeIfNecessary: true) as? NSTableCellView)?
                .textField?.stringValue == "第 2 条问题的说明" else { throw failure("Incorrect issue number lookup") }
        searchFor("")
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
              let note = (table.view(atColumn: column("note"), row: 0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue,
              let selectedID = idsByNote[note] else { throw failure("The selected issue has no visible delete action") }
        let selectedFolder = IssueAnnotation.root.appendingPathComponent(selectedID).path
        let pickers = views(content).compactMap { $0 as? NSPopUpButton }
        let titles = [L("待修复"), L("已复现"), L("修复中"), L("待回归"), L("已完成"), L("暂不处理")]
        guard let filter = pickers.first(where: { $0.itemTitles == [L("全部状态")] + titles }),
              let editor = pickers.first(where: { $0.identifier?.rawValue == "issueDetailStatus" && $0.itemTitles == titles }),
              editor.title == titles[0], editor.isEnabled else {
            throw failure("All six issue statuses must be available for editing and filtering")
        }
        let stateFile = IssueAnnotation.root.appendingPathComponent("state.json")
        for (index, key) in ["pending", "reproduced", "in_progress", "pending_regression", "done", "deferred"].enumerated().dropFirst() {
            editor.selectItem(at: index)
            editor.sendAction(editor.action, to: editor.target)
            for _ in 0..<80 where !editor.isEnabled { try await Task.sleep(for: .milliseconds(30)) }
            let data = try JSONSerialization.jsonObject(with: Data(contentsOf: stateFile)) as? [String: Any]
            let entries = data?["issues"] as? [String: [String: Any]]
            guard entries?[selectedID]?["status"] as? String == key, editor.title == titles[index] else {
                throw failure("Status edit was not persisted for the selected issue")
            }
            filter.selectItem(at: index+1)
            filter.sendAction(filter.action, to: filter.target)
            guard table.numberOfRows == 1 else { throw failure("Status filter did not isolate the changed issue") }
            filter.selectItem(at: 0)
            filter.sendAction(filter.action, to: filter.target)
        }
        print("All six issue statuses can be selected, saved and filtered.")
        // Have a separate agent process read the desktop edit and update the same record.
        func agent(_ action: String, id: String? = nil) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.currentDirectoryURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("agent")
            process.arguments = ["python3", "-B", "-c", """
            import issue_annotations as issues
            from pathlib import Path
            import sys
            issues.ROOT = Path(sys.argv[1])
            key = sys.argv[2]
            if sys.argv[3] == 'claim':
                assert issues.get(key)[0]['status'] == 'pending'
                number = issues.get(key)[0]['issue_number']
                assert issues.get(f'#{number}')[0]['id'] == key
                batch = issues.claim([number])
                issues.update_status(batch['batch_id'], f'#{number}', 'pending_regression')
            elif sys.argv[3] == 'reserve':
                issues.claim([key])
            else:
                issues.release(issues._state()['issues'][key]['batch_id'])
            """, IssueAnnotation.root.path, id ?? selectedID, action]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw failure("Agent handoff failed") }
        }
        editor.selectItem(at: 0)
        editor.sendAction(editor.action, to: editor.target)
        for _ in 0..<80 where !editor.isEnabled { try await Task.sleep(for: .milliseconds(30)) }
        try agent("claim")
        for _ in 0..<100 where editor.isEnabled { try await Task.sleep(for: .milliseconds(40)) }
        guard !editor.isEnabled, !deleteButton.isEnabled, editor.title == titles[3] else {
            throw failure("The live Agent status did not reach the selected row")
        }
        try agent("release")
        for _ in 0..<100 where !editor.isEnabled { try await Task.sleep(for: .milliseconds(40)) }
        guard editor.isEnabled, editor.title == titles[3] else {
            throw failure("The last recorded stage should survive handoff")
        }
        print("Agent progress refreshed automatically and became editable after release.")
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

        let agentID = try issue.save(note: "Button clipped", device: "android:emulator-5554",
                                     name: "Fold", source: "agent").id
        let file = IssueAnnotation.root.appendingPathComponent(agentID).appendingPathComponent("issue.json")
        var report = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        report["app"] = "org.example.demo"
        report["steps"] = ["Open the profile", "Unfold the device"]
        report["expected"] = "Save stays visible"
        report["actual"] = "Save disappears"
        try JSONSerialization.data(withJSONObject: report).write(to: file, options: .atomic)
        IssueInbox.shared.refreshIfVisible()
        for _ in 0..<90 where table.numberOfRows != 3 { try await Task.sleep(for: .milliseconds(40)) }
        guard let row = (0..<table.numberOfRows).first(where: {
            (table.view(atColumn: column("name"), row: $0, makeIfNecessary: true) as? NSTableCellView)?
                .textField?.stringValue == "AI · Fold"
        }) else { throw failure("Missing Agent source in issue list") }
        let beforeSelection = content.bounds.size
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        try await Task.sleep(for: .milliseconds(180))
        content.layoutSubtreeIfNeeded()
        guard content.bounds.size == beforeSelection else { throw failure("Long reports must not resize the window") }
        guard let text = views(content).compactMap({ $0 as? NSTextView }).first(where: {
            $0.string.contains("#4") && $0.string.contains("Button clipped") && $0.string.contains("org.example.demo") &&
            $0.string.contains("Unfold the device") && $0.string.contains("Save stays visible") &&
            $0.string.contains("Save disappears")
        }), text.isSelectable, !text.isEditable, text.enclosingScrollView?.hasVerticalScroller == true,
            imageView.image != nil, imageView.bounds.height >= 170 else {
            throw failure("The Agent report must be readable alongside its screenshot")
        }
        print("Agent source, steps, expected and actual results appear with the screenshot.")

        guard table.allowsMultipleSelection,
              let all = views(content).first(where: { $0.identifier?.rawValue == "issueSelectAll" }) as? NSButton,
              let batch = views(content).first(where: { $0.identifier?.rawValue == "issueBatchStatus" }) as? NSPopUpButton,
              let trash = views(content).first(where: { $0.identifier?.rawValue == "issueBatchDelete" }) as? NSButton
        else { throw failure("Missing bulk issue controls") }
        for control in [all, batch, trash] {
            let rect = content.convert(control.bounds, from: control)
            guard rect.width > 32, content.bounds.contains(rect) else { throw failure("Clipped bulk control \(rect)") }
        }
        func checkbox(_ row: Int) throws -> NSButton {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true),
                  let button = views(cell).first(where: { $0.identifier?.rawValue == "issueCheckbox" }) as? NSButton
            else { throw failure("Missing issue checkbox") }
            return button
        }
        let others = (0..<3).filter { $0 != row }
        table.deselectAll(nil)
        guard !batch.isEnabled, !trash.isEnabled else { throw failure("Empty selection enabled edits") }
        try checkbox(others[0]).performClick(nil)
        try checkbox(others[1]).performClick(nil)
        guard table.selectedRowIndexes == IndexSet(others), all.state == .mixed, trash.isEnabled,
              let cell = table.view(atColumn: column("state"), row: row, makeIfNecessary: true),
              let inline = views(cell).compactMap({ $0 as? NSPopUpButton }).first else {
            throw failure("Checkbox selection or inline status is missing")
        }
        inline.selectItem(at: 1)
        inline.sendAction(inline.action, to: inline.target)
        for _ in 0..<80 where !batch.isEnabled { try await Task.sleep(for: .milliseconds(30)) }
        func saved(_ id: String) throws -> String? {
            let state = try JSONSerialization.jsonObject(with: Data(contentsOf: stateFile)) as? [String: Any]
            return (state?["issues"] as? [String: [String: Any]])?[id]?["status"] as? String
        }
        guard try saved(agentID) == "reproduced", table.selectedRowIndexes == IndexSet(others) else {
            throw failure("Inline edits must only change the clicked row and preserve selection")
        }
        batch.menu?.performActionForItem(at: 4)
        for _ in 0..<80 where !batch.isEnabled { try await Task.sleep(for: .milliseconds(30)) }
        let edited = idsByNote.values.filter { $0 != selectedID }
        guard try saved(agentID) == "reproduced",
              try edited.allSatisfy({ try saved($0) == "pending_regression" }) else {
            throw failure("Bulk status affected the wrong issues")
        }
        // An agent can acquire a lease after the user opens the confirmation sheet.
        trash.performClick(nil)
        guard let pending = window.attachedSheet else { throw failure("Missing confirmation before claim") }
        try agent("reserve", id: edited[0])
        window.endSheet(pending, returnCode: .alertSecondButtonReturn)
        for _ in 0..<80 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(40)) }
        guard let conflict = window.attachedSheet, table.numberOfRows == 3,
              edited.allSatisfy({ FileManager.default.fileExists(atPath: IssueAnnotation.root.appendingPathComponent($0).path) })
        else { throw failure("A new claim must prevent partial batch deletion") }
        window.endSheet(conflict, returnCode: .alertFirstButtonReturn)
        let skipped = L("将跳过 Agent 正在处理的 \(1) 条问题。")
        for _ in 0..<100 where !text.string.contains(skipped) { try await Task.sleep(for: .milliseconds(40)) }
        guard text.string.contains(skipped), table.numberOfSelectedRows == 2, trash.isEnabled else {
            throw failure("A refresh must keep the selection and disclose the locked issue")
        }
        trash.performClick(nil)
        guard let partial = window.attachedSheet, let sheet = partial.contentView,
              views(sheet).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue.contains(skipped) }) else {
            throw failure("Deletion must show how many selected issues are protected")
        }
        window.endSheet(partial, returnCode: .alertFirstButtonReturn)
        try agent("release", id: edited[0])
        IssueInbox.shared.refreshIfVisible()
        for _ in 0..<100 where text.string.contains(skipped) {
            try await Task.sleep(for: .milliseconds(40))
        }
        guard !text.string.contains(skipped) else { throw failure("Released issue did not unlock") }
        print("An agent claim during confirmation protected the whole batch.")
        filter.selectItem(at: 4)
        filter.sendAction(filter.action, to: filter.target)
        guard table.numberOfRows == 2, all.state == .on else { throw failure("Filtered selection was lost") }
        all.performClick(nil)
        guard table.numberOfSelectedRows == 0, !trash.isEnabled else { throw failure("Deselect all failed") }
        all.performClick(nil)
        guard table.numberOfSelectedRows == 2 else { throw failure("Select all must respect the filter") }
        guard let deleteKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                 timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{7f}",
                 charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51) else {
            throw failure("Cannot simulate Delete")
        }
        table.keyDown(with: deleteKey)
        guard let cancel = window.attachedSheet else { throw failure("Batch delete must ask first") }
        window.endSheet(cancel, returnCode: .alertFirstButtonReturn)
        guard table.numberOfSelectedRows == 2, table.numberOfRows == 2 else { throw failure("Cancel lost selection") }
        trash.performClick(nil)
        guard let confirm = window.attachedSheet else { throw failure("Batch confirmation was lost") }
        window.endSheet(confirm, returnCode: .alertSecondButtonReturn)
        for _ in 0..<80 where table.numberOfRows != 0 { try await Task.sleep(for: .milliseconds(40)) }
        guard table.numberOfRows == 0, FileManager.default.fileExists(atPath: file.path),
              edited.allSatisfy({ !FileManager.default.fileExists(atPath: IssueAnnotation.root.appendingPathComponent($0).path) })
        else { throw failure("Bulk deletion must preserve hidden issues") }
        print("Inline status, checkboxes, filtered select all, bulk status, cancel and batch deletion passed.")
    }

    private static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "IssueInboxLayoutSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
