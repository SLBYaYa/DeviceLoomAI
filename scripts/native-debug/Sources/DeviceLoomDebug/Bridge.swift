import UIKit
import CryptoKit
import InjectionLite
import Darwin
import ObjectiveC

private func publish(_ stage: String, fields: [String: Any] = [:]) {
    guard let token = ProcessInfo.processInfo.environment["DEVICELOOM_NATIVE_DEBUG"],
          let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
    let url = folder.appendingPathComponent("DeviceLoomNativeDebug.json")
    let values: [String: Any] = fields.merging(["session": token, "pid": getpid(), "stage": stage, "protocol": 3]) { _, value in value }
    if let json = try? JSONSerialization.data(withJSONObject: values) { try? json.write(to: url, options: .atomic) }
}

@MainActor
private func refreshLayoutMethods(
    _ controller: UIViewController, replacements: [String: AnyClass], affected: inout [UIViewController]
) {
    let currentClass: AnyClass = type(of: controller)
    if let replacement = replacements[String(reflecting: currentClass)],
       currentClass !== replacement, let superclass = class_getSuperclass(replacement) {
        affected.append(controller)
        let selectors = [#selector(UIViewController.viewWillLayoutSubviews), #selector(UIViewController.viewDidLayoutSubviews)]
        // InjectionLite limits method replacement for controllers that inherit from Swift generic classes.
        // Look up these layout selectors individually rather than enumerating the generic method table.
        for selector in selectors {
            guard let newMethod = class_getInstanceMethod(replacement, selector),
                  let currentMethod = class_getInstanceMethod(currentClass, selector),
                  let inheritedMethod = class_getInstanceMethod(superclass, selector),
                  newMethod != inheritedMethod,
                  let encoding = method_getTypeEncoding(newMethod),
                  let currentEncoding = method_getTypeEncoding(currentMethod),
                  strcmp(encoding, currentEncoding) == 0 else { continue }
            class_replaceMethod(currentClass, selector, method_getImplementation(newMethod), encoding)
        }
    }
    for child in controller.children {
        refreshLayoutMethods(child, replacements: replacements, affected: &affected)
    }
    if let presented = controller.presentedViewController {
        refreshLayoutMethods(presented, replacements: replacements, affected: &affected)
    }
}

@MainActor
private struct ViewProperties {
    let view: UIView
    let isHidden: Bool
    let isEnabled: Bool?
    let alpha: CGFloat
    let transform: CGAffineTransform
    let backgroundColor: UIColor?

    init(_ view: UIView) {
        self.view = view
        isHidden = view.isHidden
        isEnabled = (view as? UIControl)?.isEnabled
        alpha = view.alpha
        transform = view.transform
        backgroundColor = view.backgroundColor
    }

    func changes(into updates: inout [() -> Void]) {
        func restore<View: UIView, Value: Equatable>(
            _ target: View, _ property: ReferenceWritableKeyPath<View, Value>, _ before: Value
        ) {
            let after = target[keyPath: property]
            guard after != before else { return }
            updates.append { [weak target] in
                // Preserve values the app or user changed after the patch.
                if let target, target[keyPath: property] == after {
                    target[keyPath: property] = before
                }
            }
        }
        restore(view, \.isHidden, isHidden)
        restore(view, \.alpha, alpha)
        restore(view, \.transform, transform)
        restore(view, \.backgroundColor, backgroundColor)
        if let control = view as? UIControl, let isEnabled { restore(control, \.isEnabled, isEnabled) }
    }
}

@MainActor
private final class ViewChanges {
    static let history = NSMapTable<UIView, ViewChanges>.weakToStrongObjects()
    var restore = [() -> Void]()
}

@MainActor
private struct CollectionAnchor {
    let view: UICollectionView
    let indexPath: IndexPath?
    let distance: CGPoint

    init(_ view: UICollectionView) {
        self.view = view
        let edge = CGPoint(x: view.contentOffset.x + view.adjustedContentInset.left,
                           y: view.contentOffset.y + view.adjustedContentInset.top)
        let cell = view.indexPathsForVisibleItems.compactMap {
            view.layoutAttributesForItem(at: $0)
        }.min {
            abs($0.frame.minY - edge.y) + abs($0.frame.minX - edge.x) <
            abs($1.frame.minY - edge.y) + abs($1.frame.minX - edge.x)
        }
        indexPath = cell?.indexPath
        distance = CGPoint(x: (cell?.frame.minX ?? 0) - view.contentOffset.x,
                           y: (cell?.frame.minY ?? 0) - view.contentOffset.y)
    }

    func invalidate() {
        let layout = view.collectionViewLayout
        if layout is UICollectionViewFlowLayout {
            let context = layout.invalidationContext(forBoundsChange: view.bounds)
            if let flow = context as? UICollectionViewFlowLayoutInvalidationContext {
                flow.invalidateFlowLayoutDelegateMetrics = true
                flow.invalidateFlowLayoutAttributes = true
                layout.invalidateLayout(with: flow)
                return
            }
        }
        layout.invalidateLayout()
    }

    func restore() {
        guard let indexPath, indexPath.section < view.numberOfSections,
              indexPath.item < view.numberOfItems(inSection: indexPath.section),
              let update = view.layoutAttributesForItem(at: indexPath) else { return }
        let inset = view.adjustedContentInset
        let offset = CGPoint(
            x: min(max(-inset.left, view.contentSize.width - view.bounds.width + inset.right),
                   max(-inset.left, update.frame.minX - distance.x)),
            y: min(max(-inset.top, view.contentSize.height - view.bounds.height + inset.bottom),
                   max(-inset.top, update.frame.minY - distance.y))
        )
        if view.contentOffset != offset { view.setContentOffset(offset, animated: false) }
    }
}

@MainActor
private func refreshWindows(replacements: [String: AnyClass] = [:], patched: Bool = false) {
    func visit(_ view: UIView, body: (UIView) -> Void) {
        body(view)
        for child in view.subviews { visit(child, body: body) }
    }
    for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
        for window in scene.windows where !window.isHidden {
            var affected = [UIViewController]()
            if !replacements.isEmpty, let root = window.rootViewController {
                refreshLayoutMethods(root, replacements: replacements, affected: &affected)
            }
            var targets = Set(affected.compactMap { $0.viewIfLoaded }.filter { $0.window === window })
            if !replacements.isEmpty {
                visit(window) { view in
                    if replacements[String(reflecting: type(of: view))] != nil { targets.insert(view) }
                }
            }
            for view in targets {
                ViewChanges.history.object(forKey: view)?.restore.forEach { $0() }
            }
            let baselines = targets.map { view in
                var baseline = [ViewProperties]()
                visit(view) { baseline.append(ViewProperties($0)) }
                return (view, baseline)
            }
            var anchors = [CollectionAnchor]()
            visit(window) { view in
                view.setNeedsLayout()
                if patched, let list = view as? UICollectionView, !list.isHidden,
                   !list.isTracking, !list.isDecelerating, !list.hasUncommittedUpdates,
                   !list.indexPathsForVisibleItems.isEmpty {
                    anchors.append(CollectionAnchor(list))
                }
            }
            UIView.performWithoutAnimation {
                anchors.forEach { $0.invalidate() }
                window.layoutIfNeeded()
                anchors.forEach { $0.restore() }
            }
            for (view, baseline) in baselines {
                let changes = ViewChanges()
                baseline.forEach { $0.changes(into: &changes.restore) }
                ViewChanges.history.setObject(changes, forKey: view)
            }
        }
    }
}

@MainActor
private final class NativeRefresh {
    static let shared = NativeRefresh()

    private struct Request: Decodable {
        let session: String
        let id: String
        let files: [String: String]
        let invalidate: String?
    }

    private var events = [String: [String: String]]()
    private var pending = [(String, String)]()
    private var request: Request?
    private var completedRequest: String?
    private var watcher: DispatchSourceFileSystemObject?
    private var folder: URL?
    private var sourceRoot = ""
    private var token = ""

    func start() {
        guard let token = getenv("DEVICELOOM_NATIVE_DEBUG"),
              let root = getenv("INJECTION_DIRECTORIES"),
              let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        self.token = String(cString: token)
        sourceRoot = URL(fileURLWithPath: String(cString: root)).resolvingSymlinksInPath().path + "/"
        self.folder = folder
        InjectionLite.beginInjection = { [weak self] source in
            MainActor.assumeIsolated {
                guard let self, self.accepts(source), let hash = self.digest(source),
                      self.events[source]?["digest"] != hash else { return nil }
                self.record(source, hash: hash, state: "compiling")
                return hash
            }
        }
        InjectionLite.canApplyInjection = { [weak self] source, hash in
            MainActor.assumeIsolated {
                self?.events[source]?["digest"] == hash && self?.digest(source) == hash
            }
        }
        InjectionLite.injectionFinished = { [weak self] source, hash, success in
            MainActor.assumeIsolated {
                guard let self, self.events[source]?["digest"] == hash else { return }
                if success {
                    self.record(source, hash: hash, state: "rendering")
                    self.pending.append((source, hash))
                } else {
                    let state = self.digest(source) == hash ? "needs_build" : "superseded"
                    self.record(source, hash: hash, state: state)
                }
            }
        }
        _ = NotificationCenter.default.addObserver(forName: Notification.Name("INJECTION_BUNDLE_NOTIFICATION"),
                                                  object: nil, queue: .main) { [weak self] notification in
            MainActor.assumeIsolated {
                var replacements = [String: AnyClass]()
                for replacement in notification.object as? [AnyClass] ?? [] {
                    replacements[String(reflecting: replacement)] = replacement
                }
                refreshWindows(replacements: replacements, patched: true)
                if let self, !self.pending.isEmpty {
                    let (source, hash) = self.pending.removeFirst()
                    if self.events[source]?["digest"] == hash {
                        self.record(source, hash: hash, state: "applied")
                    }
                }
                publish("applied")
            }
        }
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
        watcher.setCancelHandler { close(descriptor) }
        watcher.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.receive() }
        }
        self.watcher = watcher
        watcher.resume()
        publish("ready")
    }

    private func accepts(_ path: String) -> Bool {
        path.hasPrefix(sourceRoot) && ["swift", "m", "mm"].contains(URL(fileURLWithPath: path).pathExtension)
    }

    private func digest(_ path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func record(_ source: String, hash: String, state: String) {
        events[source] = ["digest": hash, "state": state]
        replyIfComplete()
    }

    private func receive() {
        guard let folder, let data = try? Data(contentsOf: folder.appendingPathComponent("DeviceLoomRefreshRequest.json")),
              let incoming = try? JSONDecoder().decode(Request.self, from: data),
              incoming.session == token, incoming.id != request?.id,
              incoming.files.count <= 12 else { return }
        request = incoming
        if incoming.files.isEmpty { refreshWindows() }
        for (path, hash) in incoming.files {
            guard accepts(path), let injector = InjectionLite.active else {
                record(path, hash: hash, state: "needs_build")
                continue
            }
            if digest(path) == hash, events[path]?["digest"] != hash {
                injector.injectSavedFile(path)
            }
        }
        replyIfComplete()
    }

    private func replyIfComplete() {
        guard let request, request.id != completedRequest, let folder else { return }
        var states = [String: String]()
        for (path, hash) in request.files {
            if accepts(path), digest(path) != hash {
                states[path] = "superseded"
                continue
            }
            guard let event = events[path], event["digest"] == hash, let stage = event["state"],
                  stage != "compiling", stage != "rendering" else { return }
            states[path] = stage
        }
        if let invalidate = request.invalidate, states.values.allSatisfy({ $0 == "applied" }) {
            NotificationCenter.default.post(name: Notification.Name(invalidate), object: nil)
        }
        let result: [String: Any] = ["id": request.id, "session": token, "pid": getpid(), "files": states]
        if let data = try? JSONSerialization.data(withJSONObject: result) {
            let response = folder.appendingPathComponent("DeviceLoomRefreshReply.json")
            // The directory is also watched for requests. Publish a completed request only once.
            do {
                try data.write(to: response, options: .atomic)
                completedRequest = request.id
            } catch {
                return
            }
        }
    }
}

@_cdecl("deviceLoomStart")
public func deviceLoomStart() {
    setbuf(stdout, nil)
    _ = InjectionLite.self
    DispatchQueue.main.async { NativeRefresh.shared.start() }
}
