import Cocoa

struct IssueAnnotation {
    static let root: URL = {
#if SIMGRID_TESTING
        if let isolated = ProcessInfo.processInfo.environment["SIMGRID_TEST_ISSUE_DIRECTORY"] {
            return URL(fileURLWithPath: isolated, isDirectory: true)
        }
#endif
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SimGrid/issue-annotations")
    }()
    static let maximumLength = 120
    static let markerColor = NSColor(srgbRed: 0.13, green: 0.31, blue: 0.88, alpha: 1)
    let frame: CGImage
    let point: CGPoint  // Normalized with a top-left origin.

    // Serialize desktop edits and deletions with the Agent's claim and progress writes.
    static func withStateLock<T>(_ action: () throws -> T) throws -> T {
        let lock = open(root.appendingPathComponent(".state.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return try action()
    }

    // Shared with agent/issue_annotations.py. Position + 1 is the permanent number.
    // Never remove a UUID here, even when its issue is moved to the Trash.
    static func numbersLocked(adding newID: String? = nil, folders: [URL]? = nil) throws -> [String: Int] {
        let index = root.appendingPathComponent("numbers.json")
        var ids: [String]
        do {
            ids = try JSONDecoder().decode([String].self, from: Data(contentsOf: index))
        } catch CocoaError.fileReadNoSuchFile {
            ids = []
        }
        let known = Set(ids)
        guard known.count == ids.count, ids.allSatisfy({ UUID(uuidString: $0)?.uuidString.lowercased() == $0 }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Older versions did not reserve a number. Match the agent's backfill order.
        var missing: [(String, String)] = []
        let candidates = try folders ?? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                                                options: .skipsHiddenFiles)
        for folder in candidates {
            let key = folder.lastPathComponent
            guard !known.contains(key), UUID(uuidString: key)?.uuidString.lowercased() == key else { continue }
            let metadata = folder.appendingPathComponent("issue.json")
            let screenshot = folder.appendingPathComponent("annotated.png")
            guard [folder, metadata, screenshot].allSatisfy({
                (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
            }), (try? screenshot.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: metadata),
                  let item = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  item["id"] as? String == key else { continue }
            missing.append((item["created_at"] as? String ?? "", key))
        }
        ids.append(contentsOf: missing.sorted(by: <).map { $0.1 })
        if let newID {
            guard !ids.contains(newID) else { throw CocoaError(.fileWriteFileExists) }
            ids.append(newID)
        }
        if ids.count != known.count {
            try JSONEncoder().encode(ids).write(to: index, options: .atomic)
        }
        return Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset + 1) })
    }

    static func moveToTrash(_ ids: [String], validate: () throws -> Void) throws {
        guard ids.allSatisfy({ UUID(uuidString: $0)?.uuidString.lowercased() == $0 }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try withStateLock {
            try validate()
            for id in ids {
                try FileManager.default.trashItem(at: root.appendingPathComponent(id, isDirectory: true), resultingItemURL: nil)
            }
        }
    }

    func save(note: String, device: String, name: String, root: URL = Self.root,
              source: String? = nil) throws -> (id: String, number: Int?) {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= Self.maximumLength else {
            throw CocoaError(.validationStringTooLong)
        }
        let id = UUID().uuidString.lowercased()
        let files = FileManager.default
        let draft = root.appendingPathComponent(".draft-" + id, isDirectory: true)
        let destination = root.appendingPathComponent(id, isDirectory: true)
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: attributes)
        try files.createDirectory(at: draft, withIntermediateDirectories: false, attributes: attributes)
        defer { try? files.removeItem(at: draft) }
        var metadata: [String: Any] = [
            "id": id, "device": device, "name": name, "note": text,
            "created_at": ISO8601DateFormatter().string(from: Date()), "x": point.x, "y": point.y
        ]
        if let source { metadata["source"] = source }
        try JSONSerialization.data(withJSONObject: metadata).write(to: draft.appendingPathComponent("issue.json"))
        try render(note: text).write(to: draft.appendingPathComponent("annotated.png"))
        if root == Self.root {
            return try Self.withStateLock {
                let number = try Self.numbersLocked(adding: id)[id]
                try files.moveItem(at: draft, to: destination)
                return (id, number)
            }
        }
        // The dashboard helper renders in a staging directory. Python reserves
        // the real number only after confirming the session or de-duplicating.
        try files.moveItem(at: draft, to: destination)
        return (id, nil)
    }

    private func render(note: String) throws -> Data {
        let width = CGFloat(frame.width), height = CGFloat(frame.height)
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        guard let context = CGContext(data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CocoaError(.fileWriteUnknown)
        }
        context.draw(frame, in: canvas)
        let anchor = CGPoint(x: point.x * width, y: (1 - point.y) * height)
        let scale = max(0.5, min(width, height) / 400)
        let inset = 8 * scale
        let textWidth = min(width - 4 * inset, 235 * scale)
        let markerRadius = 7 * scale
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        let caption = NSAttributedString(string: note, attributes: [
            .font: NSFont.systemFont(ofSize: 13 * scale, weight: .semibold),
            .foregroundColor: NSColor.white, .paragraphStyle: paragraph
        ])
        if textWidth > 0, height > 4 * inset {
            let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
            let measured = caption.boundingRect(with: CGSize(width: textWidth, height: height), options: options)
            let size = CGSize(width: min(textWidth, ceil(measured.width)) + 2 * inset,
                              height: min(height - 4 * inset, ceil(measured.height)) + 2 * inset)
            let above = anchor.y + size.height + 3 * inset < height
            let box = CGRect(x: min(width - size.width - inset, max(inset, anchor.x - size.width / 2)),
                             y: max(inset, above ? anchor.y + 2 * inset : anchor.y - size.height - 2 * inset),
                             width: size.width, height: size.height)
            context.setStrokeColor(Self.markerColor.cgColor)
            context.setLineWidth(2 * scale)
            context.move(to: anchor)
            context.addLine(to: CGPoint(x: min(box.maxX - inset, max(box.minX + inset, anchor.x)),
                                       y: above ? box.minY : box.maxY))
            context.strokePath()
            context.setFillColor(Self.markerColor.cgColor)
            context.addPath(CGPath(roundedRect: box, cornerWidth: inset, cornerHeight: inset, transform: nil))
            context.fillPath()
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            caption.draw(with: box.insetBy(dx: inset, dy: inset), options: options)
            NSGraphicsContext.restoreGraphicsState()
        }
        let marker = CGRect(x: anchor.x - markerRadius, y: anchor.y - markerRadius,
                            width: 2 * markerRadius, height: 2 * markerRadius)
        context.setFillColor(Self.markerColor.cgColor)
        context.fillEllipse(in: marker)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.5 * scale)
        context.strokeEllipse(in: marker)
        guard let rendered = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return png
    }
}
