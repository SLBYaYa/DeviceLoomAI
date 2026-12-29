import UniformTypeIdentifiers
import Cocoa
import CoreVideo
import IOSurface
import ObjectiveC

@_silgen_name("SGLoadFrameworks") func SGLoadFrameworks() -> Bool
@_silgen_name("SGFetchBooted") func SGFetchBooted() -> NSArray?
@_silgen_name("SGFrameForSize") func SGFrameForSize(_ dev: AnyObject, _ width: Int32, _ height: Int32) -> AnyObject?

// MARK: - Device preview

final class SimTile: NSView {
    let displayView = NSView(frame: .zero)
    let bezel = BezelView()
    private let rotatedScreen = CALayer()
    private let motion = DeviceMotion()
    private var pendingPose: String?
    private var nextPose: String?
    private var wheelLocation: CGPoint?
    private var pendingScroll = CGVector.zero
    private var lastScrollTime: TimeInterval = 0
    private var wheelEnd: DispatchWorkItem?
    private let previewBlackout = CALayer()
    private let contact = CALayer()
    private let resources = WorkbenchButton(symbol: "ellipsis.circle", label: L("设备操作"))
    private let resourcesMenu = NSMenu()
    var device: AnyObject?
    var deviceName = "?"
    var curSurface: AnyObject?
    let android: AndroidDevice?
    let wiredIPhone: WiredIPhone?
    private lazy var wiredStatus = NSTextField(wrappingLabelWithString: L("正在读取 USB 真机屏幕…"))
    private let wiredPreview: WiredIPhonePreview?
    private var wiredFrame: CVPixelBuffer?
    private var lastWiredVideoFrame: TimeInterval = 0
    private var lastWiredScreenshotTurns = 0
    private let androidPreview: AndroidPreview?
    private let androidTouch: AndroidTouchStream?
    private var androidFrame: AndroidPreview.Frame?
    private var androidSnapshotSize = CGSize.zero
    private var androidViewport: AndroidDevice.Viewport?
    private var androidCornersKnown = false
    private let androidFoldable: Bool
    private var lastAndroidVideoFrame: TimeInterval = 0
    private var lastAndroidInteraction: TimeInterval = 0
    private var lastAndroidProbe: TimeInterval = 0
    private var offscreenSince: TimeInterval?
    private var resourcesSuspended = false
    private var lastLayoutTurns: Int?
    private var lastLayoutAspect: CGFloat?
    private var delayedSurface: IOSurface?
    private var nextAndroidGeometryCheck: TimeInterval = 0
    let workflowCapture = WorkflowCapture()
    let workflowCaptureQueue = DispatchQueue(label: "DeviceLoom.WorkflowCapture", qos: .utility)
    var pendingWorkflowSnapshot: DispatchWorkItem?
    private lazy var deviceMenu = DeviceMenu(tile: self)
    private lazy var shortcuts = DeviceShortcuts(owner: self, resources: resources)
    private var issueEditor: IssueAnnotationEditor?
    private let issuePin = CALayer()
    private var issuePoint: CGPoint?
    private(set) var isAnnotatingIssue = false
    weak var debuggerLease: DeviceTools.Lease?
    private var gestureLease: DeviceTools.Lease?
    var hasLocalInput: Bool { gestureLease != nil || debuggerLease != nil || geometryAction || DeviceRecording.isRecording(udid) }
    private let digitizer: SGTouchChannel?
    var readyForTouch: Bool { digitizer?.readyForTouch == true && (!foldable || digitizer?.displayUUID != nil) }
    private var directContact = false
    private var androidContact = false
    private var pendingAndroidTouches = 0
    private var pendingFallbackGestures = 0
    private var lastLocation = CGPoint.zero
    private var nextFrame: TimeInterval = 0
    private var displayGeneration = 0
    private var fastFramesUntil: TimeInterval = 0
    private let input: DeviceTools.Input
    private var header: NSStackView!
    private let deviceTitle = NSTextField(labelWithString: "")
    var onLabInput: ((LabInput) -> Void)?
    var labTurns: Int { presentedTurns }
    var labDigitizer: SGTouchChannel? { digitizer }
    func changeLabGeometry(_ key: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            deviceMenu.geometry(key) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }
    private var foldControl: FoldPostureBar?
    private let performanceLabel = NSTextField(labelWithString: "")
    private lazy var controlBadge = WorkbenchButton(target: self, action: #selector(interruptControl))
    private var controlState: DeviceControl?
    private var controlHint: NSPopover?
    var onInterrupt: ((DeviceControl) -> Void)?
    var onCheckOwner: (() -> Void)?

    func showControl(_ state: DeviceControl?) {
        guard controlState != state else { return }
        controlState = state
        controlHint?.close()
        controlBadge.isHidden = state == nil
        needsLayout = true
        guard let state else { return }
        controlBadge.image = WorkbenchChrome.icon(state.symbol)
        controlBadge.title = state.title
        controlBadge.imagePosition = .imageLeading
        controlBadge.toolTip = state.help
        controlBadge.setAccessibilityLabel(state.help)
        controlBadge.statusTintColor = state.color
        controlBadge.showsAccentBackground = true
    }

    @objc private func interruptControl() {
        if let controlState { onInterrupt?(controlState) }
    }

    func showControlHint(_ text: String) {
        guard !controlBadge.isHidden, !header.isHidden, window != nil else { return }
        controlHint?.close()
        let hint = NSPopover(), controller = NSViewController()
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 12)
        label.frame = NSRect(x: 12, y: 10, width: 226, height: 40)
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 250, height: 60))
        controller.view.addSubview(label)
        hint.behavior = .transient
        hint.contentViewController = controller
        hint.show(relativeTo: controlBadge.bounds, of: controlBadge, preferredEdge: .minY)
        controlHint = hint
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak hint] in hint?.close() }
    }

    @discardableResult override func presentError(_ error: Error) -> Bool {
        if DeviceTools.Lease.isBusy(error) || error.localizedDescription.contains("held by another session"), onCheckOwner != nil, !header.isHidden {
            if controlState == nil { showControl(.external) }
            onCheckOwner?()
            if let controlState { showControlHint(controlState.help) }
            return false
        }
        return super.presentError(error)
    }

    func showPerformance(_ summary: String?) {
        performanceLabel.stringValue = summary ?? ""
        performanceLabel.isHidden = summary == nil || !hasSpaceForPerformance
    }

    private var hasSpaceForPerformance: Bool {
        bounds.width >= (supportsFolding ? 458 : 258) + (controlState == nil ? 0 : 90)
    }
    private let dragGrip = NSImageView()
    private var dragOrigin: CGPoint?
    let indexLabel = NSTextField(labelWithString: "")
    private(set) var isPreviewHidden = false
    var onPreviewVisibilityChange: ((Bool) -> Void)?
    var allowsReordering = false {
        didSet {
            guard allowsReordering != oldValue else { return }
            dragGrip.isHidden = !allowsReordering
            window?.invalidateCursorRects(for: self)
        }
    }
    var onDisplayResize: (() -> Void)?
    var previewAspect: CGFloat {
        let sideways = presentedTurns % 2 != 0
        guard surfH > 0, surfW > 0 else { return sideways ? 1 / cardAspect : cardAspect }
        return sideways ? surfH / surfW : surfW / surfH
    }
    private(set) var cardAspect: CGFloat = 0.46
    private var hasFixedCardAspect = false
    var cardPreview: DeviceCanvasLayout.Preview {
        DeviceCanvasLayout.Preview(aspect: previewAspect, style: bezel.deviceStyle, turns: hardwareTurns)
    }
    private var hardwareTurns: Int {
        if android != nil { return androidViewport?.rotation ?? (previewAspect > 1 && !androidNaturallyLandscape ? 1 : 0) }
        if wiredIPhone != nil, surfW > surfH {
            // A pre-rotated USB video frame has no left/right tag. Keep the case
            // buttons on the same side as the last landscape still.
            let landscape = lastWiredScreenshotTurns == 3 ? 3 : 1
            return (landscape + presentedTurns) % 4
        }
        return presentedTurns
    }
    var canShutDown: Bool { wiredIPhone == nil && (android?.supportsResourceTuning ?? true) }
    var onFocus: (() -> Void)?
    var onPerformanceInput: (() -> Void)?
    var onDatabase: (() -> Void)?
    var isFocused = false
    var onMini: (() -> Void)?
    var onRefresh: (() -> Void)?
    var isMini = false {
        didSet {
            header.isHidden = isMini
            needsLayout = true
        }
    }
    private let inputQueue = DispatchQueue(label: "SimGrid.device")
    private var press: (point: CGPoint, time: TimeInterval, windowPoint: CGPoint, bottomEdge: Bool)?
    private var edgeLastMoveAt: TimeInterval = 0
    private var pendingHomePresses = 0
    private var dragged = false
    private var casePress: BezelView.Control?
    var keyboardMarkedText = NSAttributedString()
    var keyboardSelection = NSRange(location: NSNotFound, length: 0)
    var keyboardAnchor = CGPoint.zero
    private var keyboardQueue: [DeviceKeyboard.Action] = []
    private var keyboardInFlight = false
    private var hardwareKeyboardRelease: DispatchWorkItem?
    let foldable: Bool
    private(set) var activeDisplayID: Int?
    private var panelTurns = 0
    private var manualTurns = 0
    var hasPreviewRotation: Bool { manualTurns != 0 }
    private var panelSize: (Int32, Int32) = (0, 0)
    private var panelIdentity: String?
    private var panelIsCover = true
    private var awaitingPanelFrame = false
    private(set) var geometryAction = false
    struct AndroidTransition {
        let turns: Int?
        let cover: Bool?
        let started: TimeInterval
        var deadline: TimeInterval { started + 2 }

        func accepts(_ viewport: AndroidDevice.Viewport?) -> Bool {
            if let cover, viewport?.isCover != cover { return false }
            if let turns, viewport?.rotation != turns { return false }
            return true
        }
    }
    private var androidTransition: AndroidTransition?
    private var nextPanelCheck: TimeInterval = 0
    private var fastPanelChecksUntil: TimeInterval = 0
    private var panelPending = false
    private var panelMonitor: SimulatorPanelMonitor?
    private var panelMonitorRetryAt: TimeInterval = 0
    private var ignorePanelsBefore: TimeInterval = 0
    private var previewTurns: Int { (panelTurns + manualTurns) % 4 }
    private var presentedTurns: Int { awaitingPanelFrame ? displayedFrameTurns : previewTurns }
    var androidNaturallyLandscape: Bool {
        if let landscape = androidViewport?.naturallyLandscape { return landscape }
        return android.flatMap { ManagedAndroid.Profile.matching($0.name) } == .tablet
    }
    var isDeviceLandscape: Bool {
        if let desired = androidTransition?.turns { return androidNaturallyLandscape != (desired % 2 != 0) }
        return device == nil ? previewAspect > 1 : presentedTurns % 2 != 0
    }
    var supportsFolding: Bool { foldable || androidFoldable }
    private(set) var foldPose: String?
    private(set) var hingeAngle: Double?

    typealias Panel = SimulatorPanel

    var surfW: CGFloat = 0
    var surfH: CGFloat = 0
    private lazy var ciCtx = CIContext()
    private let frames = DispatchQueue(label: "SimGrid.frames", qos: .userInitiated)
    private lazy var simulatorFramebuffer = SimulatorFramebuffer(queue: frames)
    private var simulatorVisible = false
    private var preferFullRate = false
    private var lastPushedFrame: TimeInterval = 0
    private var lastSimulatorPresentation: TimeInterval = 0
    private var framePending = false
    private var displayedFrameTurns = 0
    var displayedScreenContents: Any? { rotatedScreen.contents ?? displayView.layer?.contents }

    let udid: String
    var inventoryKey: String {
        if wiredIPhone != nil { return "iphone:" + udid }
        return android == nil ? udid : "android:" + udid
    }

    init(device: AnyObject?, name: String, udid: String, index: Int, android: AndroidDevice? = nil,
         wiredIPhone: WiredIPhone? = nil, foldable: Bool = false, isPad: Bool = false) {
        self.udid = udid
        self.foldable = foldable
        input = DeviceTools.Input(device: udid)
        self.android = android
        let profile = android.flatMap { ManagedAndroid.Profile.matching($0.name) }
        androidFoldable = profile == .fold || android?.supportsFolding == true
        if profile == .tablet { cardAspect = 1.6 }
        if profile == .fold { cardAspect = 2076.0 / 2152 }
        self.wiredIPhone = wiredIPhone
        if isPad { cardAspect = 0.70 }
        if foldable { cardAspect = 0.69 }
        wiredPreview = wiredIPhone.map(WiredIPhonePreview.init)
        androidPreview = android.map(AndroidPreview.init)
        androidTouch = android.map { AndroidTouchStream(serial: $0.serial) }
        digitizer = device.map { SGTouchChannel(device: $0) }
        deviceName = name
        self.device = device
        super.init(frame: .zero)
        wantsLayer = true

        // The title row also serves as the drag handle in the device grid.
        let idx = indexLabel
        idx.stringValue = String(index)
        idx.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        idx.textColor = WorkbenchChrome.muted
        idx.setContentCompressionResistancePriority(.required, for: .horizontal)
        let tl = deviceTitle
        tl.stringValue = name
        tl.setAccessibilityIdentifier("deviceCardTitle")
        tl.font = .systemFont(ofSize: 13, weight: .semibold)
        tl.toolTip = name
        tl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tl.lineBreakMode = .byTruncatingTail
        resources.target = self
        resources.action = #selector(openDeviceResources)
        resources.setAccessibilityRole(.menuButton)
        resources.setAccessibilityIdentifier("deviceCardActions")
        deviceMenu.populate(resourcesMenu)
        let contextMenu = NSMenu()
        deviceMenu.populate(contextMenu)
        self.menu = contextMenu
        if wiredIPhone == nil {
            recordingChanged(DeviceRecording.isRecording(udid))
        }
        dragGrip.image = WorkbenchChrome.icon("grip")
        dragGrip.imageScaling = .scaleNone
        dragGrip.setAccessibilityLabel(L("拖动排序"))
        dragGrip.setAccessibilityIdentifier("deviceReorderHandle")
        dragGrip.contentTintColor = WorkbenchChrome.muted
        dragGrip.toolTip = L("拖动卡片调整顺序")
        dragGrip.isHidden = true
        dragGrip.widthAnchor.constraint(equalToConstant: 18).isActive = true
        performanceLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        performanceLabel.textColor = WorkbenchChrome.muted
        performanceLabel.isHidden = true
        performanceLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        controlBadge.isHidden = true
        controlBadge.font = .systemFont(ofSize: 11, weight: .semibold)
        controlBadge.setAccessibilityIdentifier("deviceController")
        controlBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        controlBadge.heightAnchor.constraint(equalToConstant: 23).isActive = true
        header = NSStackView(views: [dragGrip, idx, tl, NSView(), performanceLabel, controlBadge])
        if supportsFolding {
            let control = FoldPostureBar()
            control.onSelect = { [weak self] pose in
                guard let self else { return }
                if self.pendingPose != nil {
                    self.nextPose = pose
                    self.foldControl?.show(self.foldPose, pending: pose, busy: true)
                    self.motion.begin(pose)
                } else { self.invokeDeviceShortcut(pose) }
            }
            header.addArrangedSubview(control)
            foldControl = control
        }
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 4
        header.translatesAutoresizingMaskIntoConstraints = false

        displayView.wantsLayer = true
        displayView.layerContentsPlacement = android == nil && wiredIPhone == nil ? .scaleAxesIndependently : .scaleProportionallyToFit
        displayView.setAccessibilityElement(true)
        displayView.setAccessibilityRole(.image)
        displayView.setAccessibilityLabel(name + (wiredIPhone == nil ? L(" 模拟器屏幕") : L(" USB 真机屏幕")))
        if wiredIPhone != nil {
            wiredStatus.alignment = .center
            wiredStatus.textColor = .white
            wiredStatus.translatesAutoresizingMaskIntoConstraints = false
            displayView.layer?.backgroundColor = NSColor.black.cgColor
            displayView.addSubview(wiredStatus)
            NSLayoutConstraint.activate([
                wiredStatus.centerYAnchor.constraint(equalTo: displayView.centerYAnchor),
                wiredStatus.leadingAnchor.constraint(equalTo: displayView.leadingAnchor, constant: 10),
                wiredStatus.trailingAnchor.constraint(equalTo: displayView.trailingAnchor, constant: -10),
            ])
        }
        bezel.addSubview(displayView)
        addSubview(header)
        addSubview(bezel)
        addSubview(shortcuts)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: supportsFolding ? 2 : 4),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            header.heightAnchor.constraint(equalToConstant: supportsFolding ? 28 : 24)
        ])
        displayView.layer?.masksToBounds = true
        displayView.layer?.addSublayer(rotatedScreen)
        contact.name = "contact"
        contact.bounds = CGRect(x: 0, y: 0, width: 18, height: 18)
        contact.cornerRadius = 9
        contact.borderWidth = 1.5
        contact.borderColor = NSColor.white.cgColor
        contact.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.65).cgColor
        contact.isHidden = true
        displayView.layer?.addSublayer(contact)
        issuePin.bounds = CGRect(x: 0, y: 0, width: 14, height: 14)
        issuePin.cornerRadius = 7
        issuePin.borderWidth = 2
        issuePin.borderColor = NSColor.white.cgColor
        issuePin.backgroundColor = IssueAnnotation.markerColor.cgColor
        issuePin.isHidden = true
        displayView.layer?.addSublayer(issuePin)
        previewBlackout.name = "previewBlackout"
        previewBlackout.backgroundColor = NSColor.black.cgColor
        previewBlackout.zPosition = 1
        previewBlackout.isHidden = true
        displayView.layer?.addSublayer(previewBlackout)
        motion.install(on: displayView.layer)

        androidPreview?.onFrameAvailable = { [weak self] in
            guard let self, let preview = self.androidPreview, self.window != nil,
                  self.offscreenSince == nil, !self.resourcesSuspended, !self.isPreviewHidden,
                  self.issueEditor == nil else { return }
            self.presentAndroidVideo(preview, now: ProcessInfo.processInfo.systemUptime)
        }
        digitizer?.prepare()
        if device != nil {
            simulatorFramebuffer.onFrame = { [weak self] surface in self?.presentPushedSimulatorFrame(surface) }
        }
        bezel.wantsLayer = true
        if android != nil { bezel.deviceStyle = .android }
        else if foldable { bezel.deviceStyle = .duoCover }
        else if isPad { bezel.deviceStyle = .ipad }
    }
    required init?(coder: NSCoder) { fatalError() }

    func invokeDeviceShortcut(_ key: String) { deviceMenu.invokeShortcut(key) }
    func showShuttingDown(_ pending: Bool) { shortcuts.showShuttingDown(pending) }

    @discardableResult
    func pressSimulatorHome(count: UInt = 1, recordAsRecents: Bool = false, replacesHome: Bool = false) -> Bool {
        guard let digitizer, digitizer.readyForKeyboard,
              press == nil, pendingFallbackGestures == 0, !keyboardInFlight else { return false }
        do {
            if gestureLease == nil { gestureLease = try debuggerLease ?? DeviceTools.Lease(inventoryKey) }
        } catch {
            presentError(error)
            return true
        }
        guard digitizer.pressHome(count: count, completion: { [weak self] in
            guard let self else { return }
            pendingHomePresses -= 1
            refreshWorkflowSnapshot()
            releaseGestureLeaseWhenIdle()
        }) else {
            releaseGestureLeaseWhenIdle()
            return false
        }
        pendingHomePresses += 1
        onLabInput?(.navigation(recordAsRecents || count == 2 ? "recents" : "home"))
        workflowCapture.button(recordAsRecents || count == 2 ? "recents" : "home", replacesHome: replacesHome)
        extendInteractivePreview()
        nextFrame = 0
        return true
    }

    func togglePreviewVisibility() {
        setPreviewHidden(!isPreviewHidden)
        onPreviewVisibilityChange?(isPreviewHidden)
    }

    func setPreviewHidden(_ hidden: Bool) {
        guard isPreviewHidden != hidden else { return }
        isPreviewHidden = hidden
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewBlackout.isHidden = !hidden
        CATransaction.commit()
        issueEditor?.isHidden = hidden
        shortcuts.showPreviewHidden(hidden)
        refreshDisplay()
        if hidden {
            hasFixedCardAspect = true
            cancelContact()
            if window?.firstResponder === self { window?.makeFirstResponder(nil) }
            let now = ProcessInfo.processInfo.systemUptime
            pausePreviews(now: now, immediately: true)
        }
        window?.invalidateCursorRects(for: self)
    }

    func recordingChanged(_ active: Bool) {
        resources.statusTintColor = active ? WorkbenchChrome.danger : nil
        resources.setAccessibilityValue(active ? L("正在录屏") : nil)
        let menus: [NSMenu?] = [resourcesMenu, menu]
        for menu in menus {
            menu?.items.first { $0.representedObject as? String == "record" }?.title = active ? L("停止录屏") : L("开始录屏…")
        }
    }

    @objc private func openDeviceResources() {
        let y = resources.isFlipped ? resources.bounds.maxY + 2 : resources.bounds.minY - 2
        resources.showsAccentBackground = true
        defer { resources.showsAccentBackground = false }
        resourcesMenu.popUp(positioning: nil, at: NSPoint(x: resources.bounds.minX, y: y), in: resources)
    }

    func measureMemory() { resourceAction(nil) }
    func slimDevice() { resourceAction("on") }
    func restoreDevice() { resourceAction("off") }

    private func resourceAction(_ mode: String?) {
        if let mode {
            let prompt = NSAlert()
            prompt.messageText = deviceName
            prompt.informativeText = mode == "on" ? L("精简会停用部分后台服务，可能影响推送、搜索和照片。")
                                                  : L("恢复所有托管服务将重新启动这台模拟器。")
            prompt.addButton(withTitle: mode == "on" ? L("精简服务") : L("恢复并重启"))
            prompt.addButton(withTitle: L("取消"))
            guard prompt.runModal() == .alertFirstButtonReturn else { return }
        }
        resources.isEnabled = false
        resources.image = WorkbenchChrome.icon("hourglass")
        resources.setAccessibilityValue(L("正在读取或更新设备资源"))
        inputQueue.async {
            defer {
                DispatchQueue.main.async {
                    self.resources.isEnabled = true
                    self.recordingChanged(DeviceRecording.isRecording(self.udid))
                }
            }
            do {
                if let mode {
                    try DeviceTools.changeServices(device: self.udid, mode: mode)
                }
                let memory = try DeviceTools.run("simslim", ["measure", self.udid, "--json"])
                let status = try DeviceTools.run("simslim", ["status", self.udid, "--json"])
                struct Memory: Decodable { let bytes: Int64; let processes: Int }
                struct Services: Decodable { let managedDisabled, managedTotal: Int }
                let usage = try JSONDecoder().decode(Memory.self, from: memory)
                let services = try JSONDecoder().decode(Services.self, from: status)
                let size = ByteCountFormatter.string(fromByteCount: usage.bytes, countStyle: .memory)
                DispatchQueue.main.async {
                    let info = NSAlert()
                    info.messageText = self.deviceName
                    info.informativeText = L("内存占用 \(size) · \(usage.processes) 个进程\n已禁用 \(services.managedDisabled) / \(services.managedTotal) 项托管服务")
                    if let window = self.window { info.beginSheetModal(for: window) }
                }
            } catch { DispatchQueue.main.async { self.presentError(error) } }
        }
    }

    func togglePreviewRotation() {
        showDeviceOrientation(turns: (manualTurns + 1) % 4)
    }

    func showDeviceOrientation(turns: Int) {
        guard turns != manualTurns else { return }
        cancelContact()
        manualTurns = turns
        if let contents = displayedScreenContents { applyScreenContents(contents as AnyObject, turns: previewTurns) }
        refreshDisplay()
        if isMini || cardPreview.span == 2 { onDisplayResize?() }
    }

    func beginGeometryAction(posture: String? = nil) -> Bool {
        guard !geometryAction else { return false }
        geometryAction = true
        pendingPose = posture
        motion.begin(posture)
        foldControl?.show(foldPose, pending: posture, busy: true)
        cancelContact()
        prioritizeGeometry()
        shortcuts.showGeometryPending(true)
        return true
    }

    func endGeometryAction(success: Bool) {
        geometryAction = false
        let next = nextPose, folding = pendingPose != nil
        pendingPose = nil
        nextPose = nil
        if success, let next, next != foldPose {
            invokeDeviceShortcut(next)
            return
        }
        motion.finish(folding ? foldPose : nil, angle: folding ? hingeAngle : nil, success: success)
        foldControl?.show(foldPose)
        shortcuts.showGeometryPending(false)
    }

    private func prioritizeGeometry() {
        let now = ProcessInfo.processInfo.systemUptime
        fastPanelChecksUntil = now + 1.4
        fastFramesUntil = now + 1.4
        nextPanelCheck = 0
        nextFrame = 0
    }

    func receivedPosture(_ pose: String, angle: Double?) {
        guard !geometryAction, supportsFolding, LabHinge.keys.contains(pose) else { return }
        updateFoldPose(pose, angle: angle)
        prioritizeGeometry()
        if android != nil { refreshAndroidOrientation(posture: pose) }
        motion.finish(pose, angle: angle, success: true)
    }

    func updateFoldPose(_ pose: String?, angle: Double?) {
        foldPose = pose
        hingeAngle = angle
        motion.setPose(pose)
        if !geometryAction { foldControl?.show(pose) }
    }

    func showPanel(_ panel: Panel, clearPreviewRotation: Bool = false) {
        guard let screen = panel.screen(foldable: foldable) else { return }
        let turns = screen.turns
        let size = (screen.nativeSize[0], screen.nativeSize[1])
        let changedPanel = screen.uniqueId != panelIdentity || panel.displayId != activeDisplayID || size != panelSize
        let previousTurns = previewTurns
        // A successful orientation command only confirms the simulated sensor.
        // The app can stay locked, rotate later, or choose the opposite landscape.
        // Only the lit panel describes the pixels and their touch coordinate space.
        guard changedPanel || turns != panelTurns || (clearPreviewRotation && hasPreviewRotation) else { return }
        cancelContact()
        activeDisplayID = panel.displayId
        panelIdentity = screen.uniqueId
        if foldable, changedPanel {
            digitizer?.displayUUID = screen.uniqueId
            digitizer?.prepare()
            awaitingPanelFrame = true
            panelIsCover = panel.primary ?? panelIsCover
            if panelIsCover { updateFoldPose("closed", angle: nil) }
            else if foldPose == nil || foldPose == "closed" { updateFoldPose("open", angle: nil) }
        }
        panelSize = size
        panelTurns = turns
        manualTurns = 0
        if !awaitingPanelFrame, previewTurns != previousTurns, let contents = displayedScreenContents {
            applyScreenContents(contents as AnyObject, turns: previewTurns)
            animateCaseChange()
            if isMini || cardPreview.span == 2 { onDisplayResize?() }
        }
        refreshDisplay()
    }

    func refreshSimulatorOrientation(_ panel: Panel?) {
        ignorePanelsBefore = ProcessInfo.processInfo.systemUptime
        if let panel { showPanel(panel, clearPreviewRotation: true) }
        else { showDeviceOrientation(turns: 0) }
        prioritizeGeometry()
    }

    nonisolated static func readSimulatorPanel(_ id: String, foldable: Bool, pose: String? = nil) throws -> Panel? {
        guard let helper = Bundle.main.url(forResource: "simgrid-fold", withExtension: nil) else { return nil }
        let data = try DeviceTools.run("xcrun", ["simctl", "spawn", id, helper.path, "panels"])
        return try activePanel(in: data, foldable: foldable, pose: pose)
    }

    nonisolated static func activePanel(in data: Data, foldable: Bool, pose: String? = nil) throws -> Panel? {
        try SimulatorPanel.active(in: data, foldable: foldable, pose: pose)
    }

    private func updateSimulatorPanel(_ now: TimeInterval) {
        guard device != nil, !geometryAction, !panelPending, now >= nextPanelCheck else { return }
        if panelMonitor == nil, now >= panelMonitorRetryAt,
           let helper = Bundle.main.url(forResource: "simgrid-fold", withExtension: nil) {
            panelMonitor = SimulatorPanelMonitor(id: udid, helper: helper, foldable: foldable)
        }
        if let monitor = panelMonitor {
            let sample = monitor.sample(now: now, since: ignorePanelsBefore)
            if sample.healthy {
                nextPanelCheck = now + 0.05
                if let panel = sample.panel { showPanel(panel) }
                return
            }
            panelMonitor = nil
            panelMonitorRetryAt = now + 30
        }
        nextPanelCheck = now + (now < fastPanelChecksUntil ? 0.16 : (foldable ? 0.85 : 3))
        panelPending = true
        let generation = displayGeneration
        DispatchQueue.global(qos: .utility).async {
            let panel = try? Self.readSimulatorPanel(self.udid, foldable: self.foldable)
            DispatchQueue.main.async {
                self.panelPending = false
                guard self.displayGeneration == generation, now >= self.ignorePanelsBefore,
                      !self.geometryAction, self.issueEditor == nil else { return }
                if let panel { self.showPanel(panel) }
            }
        }
    }

    private func animateCaseChange() {
        guard window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let transition = CATransition()
        transition.type = .fade
        transition.duration = 0.16
        bezel.layer?.add(transition, forKey: "deviceGeometry")
    }

    private func refreshDisplay() {
        displayGeneration += 1
        delayedSurface = nil
        curSurface = nil
        needsLayout = true
        nextFrame = 0
        lastPushedFrame = 0
    }

    func tick(preferFullRate: Bool = false, displayInterval: TimeInterval = 0) {
        guard !isPreviewHidden, issueEditor == nil else { return }
        offscreenSince = nil
        if resourcesSuspended {
            resourcesSuspended = false
            nextFrame = 0
            nextPanelCheck = 0
            nextAndroidGeometryCheck = 0
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let wiredIPhone {
            updateWiredPreview(wiredIPhone, now: now)
            return
        }
        updateSimulatorPanel(now)
        if let android, let androidPreview {
            if let transition = androidTransition, now >= transition.deadline {
                androidTransition = nil
                nextAndroidGeometryCheck = 0
            }
            androidTouch?.prepare()
            self.preferFullRate = preferFullRate
            let interacting = press != nil || pendingAndroidTouches > 0 || now < fastFramesUntil
            let previewSize = androidSnapshotSize == .zero ? (androidViewport?.size ?? .zero) : androidSnapshotSize
            androidPreview.update(now: now, nativeSize: previewSize,
                                  displayedShortEdge: min(displayView.bounds.width, displayView.bounds.height)
                                      * (window?.backingScaleFactor ?? 2))
            presentAndroidVideo(androidPreview, now: now)
            guard now >= nextFrame, !framePending else { return }
            let live = androidPreview.isLive && androidFrame != nil
            let previousSnapshot = androidSnapshotSize
            // A long press on a static screen can go indefinitely without a
            // video frame. Probe once per input, not every 80 ms while held.
            let videoDelayed = interacting && (androidPreview.deliversCompleteFrames
                ? now - lastAndroidInteraction > 0.20 && max(lastAndroidVideoFrame, lastAndroidProbe) < lastAndroidInteraction
                : now - lastAndroidVideoFrame > 0.12)
            let checkGeometry = now >= nextAndroidGeometryCheck
            if live, !videoDelayed, !checkGeometry { return }
            if !live, !interacting, !checkGeometry, androidTransition == nil,
               displayedScreenContents != nil, androidPreview.awaitingFirstFrame { return }
            if videoDelayed { lastAndroidProbe = now }
            if checkGeometry {
                let idle = !preferFullRate && !interacting && controlState == nil
                nextAndroidGeometryCheck = now + (androidTransition == nil ? (idle ? 3 : 1.25) : 0.06)
            }
            nextFrame = now + (androidTransition != nil ? 0.06 : interacting ? 0.08 : 0.25)
            framePending = true
            let generation = displayGeneration
            let transition = androidTransition
            let readCorners = checkGeometry && !androidCornersKnown && transition == nil
            // Publish the viewport immediately so video can win the race with the PNG fallback.
            let preferVideo = live && androidPreview.deliversCompleteFrames &&
                transition.map { now - $0.started < 0.45 } == true
            let foldableDisplay = androidFoldable
            let lastDisplayID = androidViewport?.displayID
            frames.async { [weak self] in
                let viewport = checkGeometry ? (try? android.viewport()) : nil
                let size = viewport?.size ?? previousSnapshot
                let waitingForOrientation = transition?.accepts(viewport) == false
                // Start the encoder on the next tick, in parallel with corner
                // detection and the initial PNG. Keep the snapshot as fallback.
                if previousSnapshot == .zero, let viewport, viewport.matchesPhysicalDisplay, !waitingForOrientation {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.displayGeneration == generation, !self.resourcesSuspended,
                              self.androidSnapshotSize == .zero else { return }
                        self.updateAndroidViewport(viewport)
                    }
                }
                let shortSide = min(size.width, size.height)
                let corner = readCorners && shortSide > 0 ? (try? android.displayCornerFraction(shortSide: shortSide)) : nil
                if waitingForOrientation || (preferVideo && viewport?.matchesPhysicalDisplay == true) ||
                    (live && !videoDelayed && transition == nil && (viewport == nil || size == previousSnapshot)) {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.framePending = false
                        guard self.displayGeneration == generation else { return }
                        self.updateAndroidCorners(corner)
                        if !waitingForOrientation { self.updateAndroidViewport(viewport) }
                    }
                    return
                }
                let displayID = foldableDisplay ? (viewport?.displayID ?? lastDisplayID) : nil
                let result = Result { try android.capture(displayID: displayID) }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.framePending = false
                    guard self.issueEditor == nil, self.displayGeneration == generation else { return }
                    // A late snapshot must never replace a newer frame from the new panel.
                    if transition != nil, self.androidTransition == nil, self.lastAndroidVideoFrame >= now { return }
                    self.updateAndroidCorners(corner)
                    self.updateAndroidViewport(viewport)
                    switch result {
                    case let .success(image):
                        let size = CGSize(width: image.width, height: image.height)
                        if let transition = self.androidTransition, let viewport = self.androidViewport {
                            guard transition.accepts(viewport) else { return }
                            if viewport.matchesPhysicalDisplay,
                               !self.matchesAndroidAspect(image.width, image.height, viewport.size) { return }
                            self.androidTransition = nil
                        }
                        let geometryChanged = size != self.androidSnapshotSize
                        self.applyAndroidDimensions(size)
                        if geometryChanged, let old = self.androidFrame, !self.matchesAndroidAspect(old.width, old.height, size) {
                            if !androidPreview.deliversCompleteFrames { androidPreview.reconfigure(now: ProcessInfo.processInfo.systemUptime) }
                            self.androidFrame = nil
                        }
                        if !androidPreview.isLive || self.androidFrame == nil ||
                            (videoDelayed && self.lastAndroidVideoFrame <= now) { self.applyScreenContents(image) }
                    case let .failure(error):
                        if let change = self.androidTransition, change.deadline > ProcessInfo.processInfo.systemUptime {
                            // screencap may briefly fail while Android moves display 0.
                            // Keep polling the switch instead of applying the idle 2 s backoff.
                            self.nextFrame = ProcessInfo.processInfo.systemUptime + 0.08
                            self.nextAndroidGeometryCheck = 0
                        } else if !androidPreview.isLive {
                            self.displayView.toolTip = error.localizedDescription
                            self.nextFrame = ProcessInfo.processInfo.systemUptime + 2
                        }
                    }
                }
            }
            return
        }
        simulatorVisible = true
        self.preferFullRate = preferFullRate
        if digitizer?.readyForTouch == false { digitizer?.prepare() }
        // Always paint the tail of a burst, even if it was inside the background frame cap.
        if let delayedSurface, now - lastSimulatorPresentation >= 0.030 || preferFullRate {
            self.delayedSurface = nil
            lastSimulatorPresentation = now
            presentSimulatorSurface(delayedSurface, turns: previewTurns, refresh: true)
        }
        if !awaitingPanelFrame, now - lastPushedFrame < 0.5 { return }
        let fullRate = preferFullRate || press != nil || now < fastFramesUntil
        let tolerance = max(0.002, displayInterval / 2)
        guard !framePending, fullRate || now + tolerance >= nextFrame, let device else { return }
        nextFrame = now + 1.0 / 30
        framePending = true
        let generation = displayGeneration
        let turns = previewTurns
        let size = foldable ? panelSize : (0, 0)
        if foldable && (size.0 <= 0 || size.1 <= 0) { framePending = false; return }
        let reader = simulatorFramebuffer
        frames.async { [weak self] in
            guard let self else { return }
            autoreleasepool {
                let surface = reader.read(device: device, size: size, now: now)
                DispatchQueue.main.async {
                    self.framePending = false
                    guard self.issueEditor == nil, generation == self.displayGeneration, self.simulatorVisible,
                          self.lastPushedFrame <= now, let surface, surface !== self.curSurface, self.window != nil else { return }
                    self.presentSimulatorSurface(surface, turns: turns)
                }
            }
        }
    }

    private func presentAndroidVideo(_ androidPreview: AndroidPreview, now: TimeInterval) {
        // The hinge can commit while display 0 still points to the old panel.
        // Keep the newest frame until we know its destination.
        guard androidTransition?.accepts(androidViewport) != false else { return }
        let interactive = preferFullRate || press != nil || pendingAndroidTouches > 0 ||
            now < fastFramesUntil || androidTransition != nil || controlState != nil
        // Deliver interactions immediately after decoding. Other tiles sample
        // the mailbox at 30 Hz, including the last frame of a short burst.
        guard interactive || now - lastAndroidVideoFrame >= 0.030,
              let video = androidPreview.takeFrame(interactive: interactive) else { return }
        // Some encoders keep their original output dimensions on rotation.
        // For a framing-aware stream, the first frame matching the guest's new
        // viewport can be displayed while the snapshot request is still in flight.
        if androidPreview.deliversCompleteFrames, let viewport = androidViewport,
           viewport.matchesPhysicalDisplay, androidTransition != nil || androidSnapshotSize == .zero,
           matchesAndroidAspect(video.width, video.height, viewport.size) {
            applyAndroidDimensions(viewport.size)
            androidTransition = nil
        }
        if matchesAndroidAspect(video.width, video.height, androidSnapshotSize) {
            androidFrame = video
            lastAndroidVideoFrame = now
            applyScreenContents(video.surface)
        } else if androidTransition == nil, !framePending {
            // A remote rotation or fold can reach the decoder before the next ADB poll.
            nextAndroidGeometryCheck = 0
            nextFrame = 0
        }
    }

    private func presentPushedSimulatorFrame(_ surface: IOSurface) {
        guard simulatorVisible, !isPreviewHidden, window != nil, issueEditor == nil else { return }
        guard !foldable || (IOSurfaceGetWidth(surface) == Int(panelSize.0) &&
                            IOSurfaceGetHeight(surface) == Int(panelSize.1)) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lastPushedFrame = now
        let foreground = awaitingPanelFrame || preferFullRate || press != nil || now < fastFramesUntil
        guard foreground || now - lastSimulatorPresentation >= 0.030 else {
            delayedSurface = surface
            return
        }
        delayedSurface = nil
        lastSimulatorPresentation = now
        presentSimulatorSurface(surface, turns: previewTurns, refresh: true)
    }

    private func presentSimulatorSurface(_ surface: AnyObject, turns: Int, refresh: Bool = false) {
        if awaitingPanelFrame {
            animateCaseChange()
            awaitingPanelFrame = false
            bezel.deviceStyle = panelIsCover ? .duoCover : .duoInner
            needsLayout = true
        }
        curSurface = surface
        applyScreenContents(surface, turns: turns, refresh: refresh)
        setSurfaceAspect(surface)
    }

    private func updateAndroidViewport(_ viewport: AndroidDevice.Viewport?) {
        guard let viewport else { return }
        if androidViewport != viewport {
            cancelContact()
            if androidViewport != nil { animateCaseChange() }
            if androidViewport?.displayID != viewport.displayID { androidCornersKnown = false }
            needsLayout = true
        }
        if androidFoldable, androidViewport?.displayID != viewport.displayID || foldPose == nil {
            if viewport.isCover { updateFoldPose("closed", angle: nil) }
            else if foldPose != "half-open" { updateFoldPose("open", angle: nil) }
        }
        androidViewport = viewport
    }

    private func updateAndroidCorners(_ corner: CGFloat?) {
        guard let corner else { return }
        androidCornersKnown = true
        bezel.androidCornerFraction = corner
        needsLayout = true
    }

    private func matchesAndroidAspect(_ width: Int, _ height: Int, _ size: CGSize) -> Bool {
        guard width > 0, height > 0, size.width > 0, size.height > 0 else { return false }
        return abs(CGFloat(width) * size.height / (CGFloat(height) * size.width) - 1) < 0.025
    }

    private func applyAndroidDimensions(_ size: CGSize) {
        androidSnapshotSize = size
        setDimensions(width: Int(size.width), height: Int(size.height))
    }

    func refreshAndroidOrientation(expect turns: Int? = nil, posture: String? = nil) {
        cancelContact()
        let managedFold = android.flatMap { ManagedAndroid.Profile.matching($0.name) } == .fold
        // Half-open and open use the same inner screen. Keep live input uninterrupted.
        if managedFold, turns == nil, let posture, androidTransition == nil,
           let viewport = androidViewport, viewport.size == androidSnapshotSize,
           viewport.isCover == (posture == "closed") {
            nextAndroidGeometryCheck = 0
            prioritizeGeometry()
            return
        }
        androidTransition = AndroidTransition(turns: turns, cover: managedFold ? posture.map { $0 == "closed" } : nil,
                                              started: ProcessInfo.processInfo.systemUptime)
        nextAndroidGeometryCheck = 0
        prioritizeGeometry()
        refreshDisplay()
    }

    func pausePreviews(now: TimeInterval, immediately: Bool = false) {
        guard !resourcesSuspended else { return }
        if offscreenSince == nil { offscreenSince = now }
        // Keep transports warm during a short scroll past a tile. The shared preview
        // is a separate consumer and stays live even if the Mac window is minimized.
        guard immediately || now - (offscreenSince ?? now) >= 0.8 else { return }
        resourcesSuspended = true
        simulatorVisible = false
        panelMonitor = nil
        lastLayoutTurns = nil
        androidPreview?.hide(now: now, immediately: true)
        wiredPreview?.hide(now: now, immediately: true)
        if device != nil {
            let reader = simulatorFramebuffer
            frames.async { reader.suspend() }
        }
        if press == nil && !keyboardInFlight { androidTouch?.suspend() }
        // A frozen annotation owns its source image until the editor is dismissed.
        guard issueEditor == nil else { return }
        refreshDisplay()
        androidFrame = nil
        wiredFrame = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rotatedScreen.contents = nil
        displayView.layer?.contents = nil
        CATransaction.commit()
    }

    private func presentWiredFrame(_ contents: AnyObject, width: Int, height: Int, turns: Int) {
        let changedSize = surfW != CGFloat(width) || surfH != CGFloat(height)
        if turns != panelTurns || changedSize {
            // Switching between video and a raw screenshot must preserve the user's preview offset.
            panelTurns = turns
            needsLayout = true
            if !changedSize { onDisplayResize?() }
        }
        wiredStatus.isHidden = true
        setDimensions(width: width, height: height)
        applyScreenContents(contents, turns: previewTurns)
    }

    private func updateWiredPreview(_ phone: WiredIPhone, now: TimeInterval) {
        if let video = wiredPreview?.update(now: now) {
            if let frame = video.frame, let surface = CVPixelBufferGetIOSurface(frame.pixels)?.takeUnretainedValue() {
                lastWiredVideoFrame = now
                presentWiredFrame(surface, width: CVPixelBufferGetWidth(frame.pixels),
                                  height: CVPixelBufferGetHeight(frame.pixels), turns: frame.turns)
                wiredFrame = frame.pixels
            }
            if video.live { return }
        }
        guard now >= nextFrame, !framePending else { return }
        nextFrame = now + 1
        framePending = true
        let generation = displayGeneration
        let previousTurns = lastWiredScreenshotTurns
        frames.async { [weak self] in
            let result = Result { try phone.capture(previousTurns: previousTurns) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.framePending = false
                guard self.issueEditor == nil, self.displayGeneration == generation, self.lastWiredVideoFrame <= now else { return }
                switch result {
                case let .success(frame):
                    self.lastWiredScreenshotTurns = frame.turns
                    self.presentWiredFrame(frame.image, width: frame.image.width, height: frame.image.height, turns: frame.turns)
                case let .failure(error) where WiredIPhone.captureBusy(error):
                    // Keep the last good surface (including its backing buffer) until the next tick.
                    return
                case let .failure(error):
                    self.nextFrame = ProcessInfo.processInfo.systemUptime + 3
                    self.rotatedScreen.contents = nil
                    self.displayView.layer?.contents = nil
                    self.wiredStatus.stringValue = L("请解锁手机，检查信任与开发者模式。")
                    self.wiredStatus.isHidden = false
                    self.displayView.toolTip = error.localizedDescription
                }
                self.wiredFrame = nil
            }
        }
    }

    private func applyScreenContents(_ contents: AnyObject, turns: Int = 0, refresh: Bool = false) {
        guard issueEditor == nil else { return }
        if displayView.toolTip != nil { displayView.toolTip = nil }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayedFrameTurns = turns
        if turns != 0 {
            if displayView.layer?.contents != nil { displayView.layer?.contents = nil }
            setContents(contents, on: rotatedScreen, refresh: refresh)
        } else {
            if rotatedScreen.contents != nil { rotatedScreen.contents = nil }
            if let layer = displayView.layer { setContents(contents, on: layer, refresh: refresh) }
        }
        CATransaction.commit()
    }

    private func setContents(_ contents: AnyObject, on layer: CALayer, refresh: Bool) {
        // CoreSimulator updates a shared surface in place. Mark the layer dirty even when the surface identity stays the same.
        if refresh && layer.contents as AnyObject? === contents { SGRefreshFramebufferLayer(layer) }
        else { layer.contents = contents }
    }

    func setSurfaceAspect(_ s: AnyObject) {
        let surf = s as! IOSurface
        setDimensions(width: IOSurfaceGetWidth(surf), height: IOSurfaceGetHeight(surf))
    }

    private func setDimensions(width w: Int, height h: Int) {
        guard w > 0, h > 0, CGFloat(w) != surfW || CGFloat(h) != surfH else { return }
        if android != nil { cancelContact() }
        surfW = CGFloat(w); surfH = CGFloat(h)
        if !hasFixedCardAspect || supportsFolding {
            hasFixedCardAspect = true
            cardAspect = min(surfW, surfH) / max(surfW, surfH)
            // USB previews and older simulator runtimes can lack a device type.
            if bezel.deviceStyle == .iphone, DeviceCanvasLayout.Preview.isWideDisplay(cardAspect) {
                bezel.deviceStyle = .ipad
            }
            onDisplayResize?()
        } else if isMini || cardPreview.span == 2 { onDisplayResize?() }
        needsLayout = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if allowsReordering, hit === dragGrip || hit === indexLabel || hit === deviceTitle { return self }
        if hit === bezel, wiredIPhone == nil,
           bezel.control(at: bezel.convert(point, from: superview)) != nil ||
           isBottomEdge(displayView.convert(point, from: superview)) { return self }
        return hit === displayView ? self : hit
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { wiredIPhone == nil && !isPreviewHidden }

    override func keyDown(with event: NSEvent) {
        guard wiredIPhone == nil, !isAnnotatingIssue else { super.keyDown(with: event); return }
        if !hasMarkedText(), let key = DeviceKeyboard.editingKeys[event.keyCode] {
            queueKeyboard(.key(key, event.modifierFlags))
        } else {
            interpretKeyEvents([event])
        }
    }

    override func doCommand(by selector: Selector) {
        // Unhandled text services commands should not fall back to host editing.
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, wiredIPhone == nil, !isAnnotatingIssue,
              !hasMarkedText(), event.modifierFlags.contains(.command),
              !event.modifierFlags.contains(.option), !event.modifierFlags.contains(.control),
              let character = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        if character == "v", let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
            queueKeyboard(.paste(text))
            return true
        }
        if let key = DeviceKeyboard.shortcuts[character] {
            queueKeyboard(.key(key, event.modifierFlags))
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func queueKeyboard(_ action: DeviceKeyboard.Action) {
        onPerformanceInput?()
        guard wiredIPhone == nil, !isAnnotatingIssue else { return }
        do {
            if gestureLease == nil { gestureLease = try debuggerLease ?? DeviceTools.Lease(inventoryKey) }
        } catch {
            NSSound.beep()
            return
        }
        onLabInput?(.keyboard(action))
        if case let .text(text) = action, case let .text(previous)? = keyboardQueue.last,
           previous.utf8.count + text.utf8.count <= 1024 {
            keyboardQueue[keyboardQueue.count - 1] = .text(previous + text)
        } else {
            keyboardQueue.append(action)
        }
        deliverKeyboard()
    }

    private func deliverKeyboard() {
        guard !keyboardInFlight, !keyboardQueue.isEmpty, press == nil, pendingAndroidTouches == 0,
              pendingHomePresses == 0 else { return }
        if pendingFallbackGestures == 0, let digitizer, digitizer.readyForKeyboard {
            var delivered = false
            while let action = keyboardQueue.first, action.sendDirect(to: digitizer) {
                keyboardQueue.removeFirst()
                delivered = true
            }
            if delivered {
                nextFrame = 0
                fastFramesUntil = ProcessInfo.processInfo.systemUptime + 0.35
                refreshWorkflowSnapshot()
            }
        }
        guard !keyboardQueue.isEmpty else { return }
        let action = keyboardQueue.removeFirst()
        keyboardInFlight = true
        if let text = action.simulatorPasteText, let digitizer, digitizer.readyForKeyboard {
            prepareSimulatorPaste(text, action: action, channel: digitizer)
            return
        }
        if pendingFallbackGestures == 0, let keys = action.androidKeyCodes,
           androidTouch?.sendKeys(keys, completion: { [weak self] outcome in
               switch outcome {
               case .delivered: self?.finishedKeyboard(.success(()))
               case .unavailable: self?.sendKeyboardFallback(action)
               case .uncertain: self?.finishedKeyboard(.failure(DeviceTools.failure(L("Android 键盘连接中断，请重试。"))))
               }
           }) == true { return }
        sendKeyboardFallback(action)
    }

    private func prepareSimulatorPaste(_ text: String, action: DeviceKeyboard.Action, channel: SGTouchChannel) {
        hardwareKeyboardRelease?.cancel()
        channel.prepareHardwareKeyboard()
        sendSimulatorPaste(text, action: action, channel: channel, until: ProcessInfo.processInfo.systemUptime + 1.85)
    }

    private func sendSimulatorPaste(_ text: String, action: DeviceKeyboard.Action, channel: SGTouchChannel,
                                    until deadline: TimeInterval) {
        if channel.hasHardwareKeyboard {
            copySimulatorText(text, channel: channel)
        } else if window?.firstResponder === self, ProcessInfo.processInfo.systemUptime < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak self] in
                self?.sendSimulatorPaste(text, action: action, channel: channel, until: deadline)
            }
        } else {
            sendKeyboardFallback(action)
        }
    }

    private func copySimulatorText(_ text: String, channel: SGTouchChannel, backup: SimulatorClipboardBackup? = nil) {
        let target = udid
        inputQueue.async { [weak self] in
            let copied = Result { try SimulatorClipboardBackup.copyToDevice(text, device: target, waitForMirror: backup != nil) }
            DispatchQueue.main.async {
                guard let self else { backup?.restore(); return }
                switch copied {
                case .success(true) where channel.hasHardwareKeyboard && (backup?.isCurrent ?? true):
                    channel.pasteWithHardwareKeyboard()
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180)) { [weak self] in
                        backup?.restore()
                        self?.finishedKeyboard(.success(()))
                    }
                case .success(false) where backup == nil && channel.hasHardwareKeyboard:
                    self.stageSimulatorClipboard(text, channel: channel)
                case .success:
                    backup?.restore()
                    self.finishedKeyboard(.failure(DeviceTools.failure(L("模拟器剪贴板暂未同步，请重试。"))))
                case .failure(let error):
                    backup?.restore()
                    self.finishedKeyboard(.failure(error))
                }
            }
        }
    }

    private func stageSimulatorClipboard(_ text: String, channel: SGTouchChannel) {
        if SimulatorClipboardBackup.isStaged {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                self?.stageSimulatorClipboard(text, channel: channel)
            }
            return
        }
        do {
            let backup = try SimulatorClipboardBackup(text: text)
            copySimulatorText(text, channel: channel, backup: backup)
        } catch {
            finishedKeyboard(.failure(error))
        }
    }

    private func sendKeyboardFallback(_ action: DeviceKeyboard.Action) {
        let device = udid
        let android = self.android
        inputQueue.async { [weak self, android] in
            let result = Result { try action.send(to: device, android: android) }
            DispatchQueue.main.async { self?.finishedKeyboard(result) }
        }
    }

    private func finishedKeyboard(_ result: Result<Void, Error>) {
        keyboardInFlight = false
        nextFrame = 0
        extendInteractivePreview()
        if let digitizer, digitizer.hasHardwareKeyboard {
            hardwareKeyboardRelease?.cancel()
            let release = DispatchWorkItem { [weak digitizer] in digitizer?.detachHardwareKeyboard() }
            hardwareKeyboardRelease = release
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2), execute: release)
        }
        if case let .failure(error) = result {
            keyboardQueue.removeAll()
            presentError(error)
        } else {
            refreshWorkflowSnapshot()
        }
        releaseGestureLeaseWhenIdle()
    }

    override func resignFirstResponder() -> Bool {
        inputContext?.discardMarkedText()
        unmarkText()
        hardwareKeyboardRelease?.cancel()
        digitizer?.detachHardwareKeyboard()
        return super.resignFirstResponder()
    }

    private func fraction(_ event: NSEvent) -> CGPoint? {
        fraction(at: displayView.convert(event.locationInWindow, from: nil))
    }

    private func fraction(at p: CGPoint) -> CGPoint? {
        let bounds = displayView.bounds
        guard surfW > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let x = min(1, max(0, p.x / bounds.width))
        let y = min(1, max(0, 1 - p.y / bounds.height))
        return LabGesture.rotate(CGPoint(x: x, y: y), by: -previewTurns)
    }

    private func isBottomEdge(_ point: CGPoint) -> Bool {
        guard android == nil, wiredIPhone == nil, !isPreviewHidden, !isAnnotatingIssue else { return false }
        let bounds = displayView.bounds
        let edgeHeight = min(10, bounds.height * 0.03)
        return bounds.width > 0 && bounds.height > 0 &&
            abs(point.x - bounds.midX) <= bounds.width * 0.33 &&
            point.y >= bounds.minY - displayView.frame.minY &&
            point.y <= bounds.minY + edgeHeight
    }

    override func layout() {
        super.layout()
        indexLabel.isHidden = bounds.width < 188
        performanceLabel.isHidden = performanceLabel.stringValue.isEmpty || !hasSpaceForPerformance
        let iconOnly = bounds.width < (supportsFolding ? 296 : 200)
        if controlState != nil && (controlBadge.imagePosition == .imageOnly) != iconOnly {
            controlBadge.imagePosition = iconOnly ? .imageOnly : .imageLeading
        }
        foldControl?.compact = bounds.width < 224
        let dockWidth = min(shortcuts.preferredWidth, max(1, bounds.width - 10))
        let bottomSpace = isMini ? 4 : DeviceCanvasLayout.dockBottomInset
        shortcuts.frame = NSRect(x: (bounds.width - dockWidth) / 2, y: bottomSpace,
                                 width: dockWidth, height: DeviceShortcuts.height)
        let ratio = previewAspect
        let turns = presentedTurns
        let inset = isMini ? 0 : DeviceCanvasLayout.sideInset
        let topSpace = isMini ? 4 : DeviceCanvasLayout.previewTopInset
        let deviceHeight = max(1, bounds.height - topSpace - bottomSpace - DeviceShortcuts.reservedHeight)
        let available = CGSize(width: max(1, bounds.width - 2 * inset), height: deviceHeight)
        let shell = bezel.fittedSize(in: available, aspect: ratio, turns: hardwareTurns)
        let verticalSpace = max(0, deviceHeight - shell.height)
        let oldSize = bezel.bounds.size
        let oldTurns = lastLayoutTurns
        let oldAspect = lastLayoutAspect
        bezel.frame = NSRect(x: (bounds.width - shell.width) / 2,
                             y: bottomSpace + DeviceShortcuts.reservedHeight + verticalSpace / 2,
                             width: shell.width, height: shell.height)
        bezel.layoutGlass(displayView, aspect: ratio, turns: hardwareTurns)
        // Android reports the viewport and the first rotated frame separately.
        // Animate only once the new shape is on screen. Never rotate the hit map twice.
        if !resourcesSuspended, displayedScreenContents != nil {
            if let oldTurns, let oldAspect, (oldAspect > 1) != (ratio > 1),
               abs(oldAspect * ratio - 1) < 0.04 {
                motion.rotate(bezel.layer, from: oldSize, to: shell,
                              turns: (hardwareTurns - oldTurns) * (android == nil ? 1 : -1))
            }
            if androidTransition == nil || oldAspect != ratio {
                lastLayoutTurns = hardwareTurns
                lastLayoutAspect = ratio
            }
        }
        let screen = displayView.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewBlackout.frame = displayView.bounds
        motion.layout(in: screen, scale: window?.backingScaleFactor ?? 2)
        if device != nil || wiredIPhone != nil {
            rotatedScreen.position = CGPoint(x: screen.midX, y: screen.midY)
            rotatedScreen.bounds = CGRect(origin: .zero, size: turns % 2 != 0
                                          ? CGSize(width: screen.height, height: screen.width) : screen.size)
            rotatedScreen.setAffineTransform(CGAffineTransform(rotationAngle: -CGFloat(turns) * .pi / 2))
        }
        CATransaction.commit()
        updateIssuePin()
        layoutIssueEditor()
    }

    func toggleIssueAnnotation() {
        if isAnnotatingIssue {
            if let issueEditor { issueEditor.close() } else { endIssueAnnotation() }
        } else {
            cancelContact()
            isAnnotatingIssue = true
            shortcuts.showAnnotationMode(true)
            window?.invalidateCursorRects(for: self)
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if allowsReordering && !header.isHidden { addCursorRect(reorderArea, cursor: .openHand) }
        if isAnnotatingIssue && !isPreviewHidden { addCursorRect(convert(displayView.bounds, from: displayView), cursor: .crosshair) }
    }

    private var reorderArea: NSRect {
        convert(dragGrip.bounds, from: dragGrip).union(convert(deviceTitle.bounds, from: deviceTitle))
    }

    private func startCardDrag(with event: NSEvent) {
        let pasteboard = NSPasteboardItem()
        pasteboard.setString(inventoryKey, forType: DeviceGridView.cardType)
        let item = NSDraggingItem(pasteboardWriter: pasteboard)
        let size = NSSize(width: 188, height: 30)
        let appearance = effectiveAppearance
        let name = deviceName
        let image = NSImage(size: size, flipped: false) { bounds in
            appearance.performAsCurrentDrawingAppearance {
                NSColor.controlBackgroundColor.setFill()
                NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                (name as NSString).draw(in: bounds.insetBy(dx: 10, dy: 6), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                    .foregroundColor: NSColor.labelColor, .paragraphStyle: style
                ])
            }
            return true
        }
        let point = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: point.x - 12, y: point.y - size.height / 2,
                                    width: size.width, height: size.height), contents: image)
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    private func endIssueAnnotation() {
        issueEditor = nil
        issuePoint = nil
        isAnnotatingIssue = false
        shortcuts.showAnnotationMode(false)
        updateIssuePin()
        refreshDisplay()
        window?.invalidateCursorRects(for: self)
    }

    private func updateIssuePin() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        issuePin.isHidden = issuePoint == nil
        if let issuePoint {
            issuePin.position = CGPoint(x: issuePoint.x * displayView.bounds.width,
                                        y: (1 - issuePoint.y) * displayView.bounds.height)
        }
        CATransaction.commit()
    }

    private func layoutIssueEditor() {
        guard let issueEditor, let issuePoint else { return }
        let viewport = convert(displayView.bounds, from: displayView)
        issueEditor.frame = bounds
        issueEditor.position(in: viewport, at: CGPoint(x: viewport.minX + issuePoint.x * viewport.width,
                                                       y: viewport.maxY - issuePoint.y * viewport.height))
    }

    private func openIssueEditor(at location: CGPoint) {
        guard issueEditor == nil else { return }
        guard let contents = displayedScreenContents else {
            presentError(DeviceTools.failure(L("请等设备画面加载后再标注。")))
            return
        }
        let type = CFGetTypeID(contents as CFTypeRef)
        let frame: CGImage?
        if type == IOSurfaceGetTypeID() || (type == CGImage.typeID && displayedFrameTurns != 0) {
            let raw = type == IOSurfaceGetTypeID() ? CIImage(ioSurface: contents as! IOSurface) : CIImage(cgImage: contents as! CGImage)
            let source = raw.oriented(forExifOrientation: [1, 6, 3, 8][displayedFrameTurns])
            frame = ciCtx.createCGImage(source, from: source.extent, format: .BGRA8,
                                        colorSpace: CGColorSpaceCreateDeviceRGB(), deferred: false)
        } else if type == CGImage.typeID {
            frame = (contents as! CGImage)
        } else {
            frame = nil
        }
        guard let frame, displayView.bounds.width > 0, displayView.bounds.height > 0 else { return }
        let point = CGPoint(x: location.x / displayView.bounds.width, y: 1 - location.y / displayView.bounds.height)
        let draft = IssueAnnotation(frame: frame, point: point)
        applyScreenContents(frame)
        let editor = IssueAnnotationEditor(frame: bounds)
        issueEditor = editor
        issuePoint = point
        updateIssuePin()
        editor.onClose = { [weak self] in self?.endIssueAnnotation() }
        let target = wiredIPhone != nil || android != nil ? inventoryKey : udid.uppercased()
        let name = deviceName
        editor.onSave = { [weak self, weak editor] note in
            editor?.saving()
            DispatchQueue.global(qos: .userInitiated).async {
                let saved = try? draft.save(note: note, device: target, name: name)
                DispatchQueue.main.async { [weak self, weak editor] in
                    if let saved {
                        IssueInbox.shared.refreshIfVisible()
                        editor?.close()
                        if let number = saved.number { self?.motion.issueSaved(number) }
                    } else {
                        editor?.failed()
                    }
                }
            }
        }
        addSubview(editor)
        layoutIssueEditor()
        editor.layoutSubtreeIfNeeded()
        editor.startEditing()
    }

    private func showContact(_ event: NSEvent?) {
        if event == nil && contact.isHidden { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let event { contact.position = displayView.convert(event.locationInWindow, from: nil) }
        contact.isHidden = event == nil
        CATransaction.commit()
    }

    private func extendInteractivePreview() {
        let now = ProcessInfo.processInfo.systemUptime
        fastFramesUntil = now + 0.35
        if android != nil { lastAndroidInteraction = now }
    }

    // Use one live touch per scroll burst, including horizontal trackpad movement.
    // Option-scroll or scroll outside the glass to navigate the workbench itself.
    override func scrollWheel(with e: NSEvent) {
        let location = displayView.convert(e.locationInWindow, from: nil)
        guard !e.modifierFlags.contains(.option), !isPreviewHidden, wiredIPhone == nil,
              !isAnnotatingIssue, bezel.containsGlass(location), !geometryAction else {
            endWheel()
            super.scrollWheel(with: e)
            return
        }
        guard press == nil || wheelLocation != nil else { return }
        if e.phase.contains(.cancelled) { cancelContact(); return }
        // Let the guest OS handle inertia once the fingers have lifted.
        if !e.momentumPhase.isEmpty { endWheel(); return }
        let factor: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 18
        var dx = e.scrollingDeltaX * factor, dy = e.scrollingDeltaY * factor
        if dx == 0 && dy == 0 {
            if e.phase.contains(.ended) { endWheel() }
            return
        }
        let size = displayView.bounds.size
        if wheelLocation == nil {
            guard pendingFallbackGestures == 0 else { return }
            // A trackpad can emit fractional deltas when fingers settle or
            // lift. Sending DOWN/UP for these would tap whatever is underneath.
            if e.phase.contains(.began) || e.timestamp - lastScrollTime > 0.075 { pendingScroll = .zero }
            lastScrollTime = e.timestamp
            dx += pendingScroll.dx
            dy += pendingScroll.dy
            if hypot(dx, dy) < 4 {
                pendingScroll = e.phase.contains(.ended) ? .zero : CGVector(dx: dx, dy: dy)
                return
            }
            pendingScroll = .zero
            let start = CGPoint(x: min(size.width * 0.92, max(size.width * 0.08, location.x)),
                                y: min(size.height * 0.92, max(size.height * 0.08, location.y)))
            beginPress(e, start: start, bottomEdge: false)
            guard press != nil else { return }
            wheelLocation = start
        }
        guard let old = wheelLocation else { return }
        let next = CGPoint(x: min(size.width - 1, max(1, old.x + dx)),
                           y: min(size.height - 1, max(1, old.y - dy)))
        guard let point = fraction(at: next) else { cancelContact(); return }
        wheelLocation = next
        lastLocation = point
        dragged = true
        if directContact { digitizer?.move(to: point) }
        if androidContact { androidTouch?.move(to: point) }
        extendInteractivePreview()
        wheelEnd?.cancel()
        if next == old || e.phase.contains(.ended) { endWheel(); return }
        let finish = DispatchWorkItem { [weak self] in self?.endWheel() }
        wheelEnd = finish
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.075, execute: finish)
    }

    private func endWheel() {
        pendingScroll = .zero
        guard wheelLocation != nil else { return }
        wheelEnd?.cancel()
        wheelEnd = nil
        wheelLocation = nil
        finishPress(at: lastLocation, time: ProcessInfo.processInfo.systemUptime, moved: .zero)
    }

    override func mouseDown(with e: NSEvent) {
        endWheel()
        let pointInTile = convert(e.locationInWindow, from: nil)
        if allowsReordering && !header.isHidden && reorderArea.contains(pointInTile) {
            dragOrigin = pointInTile
            return
        }
        let casePoint = bezel.convert(e.locationInWindow, from: nil)
        let screenPoint = displayView.convert(e.locationInWindow, from: nil)
        if wiredIPhone == nil, !displayView.bounds.contains(screenPoint), let control = bezel.control(at: casePoint) {
            casePress = control
            bezel.pressedControl = control
            return
        }
        guard !isPreviewHidden else { return }
        let location = screenPoint
        let bottomEdge = isBottomEdge(location)
        guard bottomEdge || bezel.containsGlass(location) else { return }
        onPerformanceInput?()
        if isAnnotatingIssue {
            openIssueEditor(at: location)
            return
        }
        let start = bottomEdge ? CGPoint(x: location.x, y: displayView.bounds.minY + 0.5) : location
        beginPress(e, start: start, bottomEdge: bottomEdge)
    }

    private func beginPress(_ e: NSEvent, start: CGPoint, bottomEdge: Bool) {
        guard wiredIPhone == nil, !geometryAction, !awaitingPanelFrame,
              (androidTransition?.deadline ?? 0) <= ProcessInfo.processInfo.systemUptime,
              let point = fraction(at: start) else { return }
        keyboardAnchor = start
        window?.makeFirstResponder(self)
        lastLocation = point
        do {
            if gestureLease == nil { gestureLease = try debuggerLease ?? DeviceTools.Lease(android == nil ? udid.uppercased() : "android:" + udid) }
        } catch { presentError(error); return }
        if foldable && (!readyForTouch || warmingTap != nil) {
            digitizer?.prepare()
            if let panelIdentity, warmingTap == nil, !bottomEdge, wheelLocation == nil, e.type == .leftMouseDown {
                // Capture a single, short intent. Never replay against a different panel.
                let intent = UUID()
                warmingTap = intent
                showContact(e)
                waitForDigitizer(intent, point: point, panel: panelIdentity, generation: displayGeneration,
                                 deadline: ProcessInfo.processInfo.systemUptime + 0.45)
            } else {
                releaseGestureLeaseWhenIdle()
            }
            return
        }
        let canSendDirectly = pendingFallbackGestures == 0 && !keyboardInFlight && keyboardQueue.isEmpty
        let edge: SGTouchEdge = bottomEdge ? [SGTouchEdge.bottom, .right, .top, .left][previewTurns] : .none
        directContact = canSendDirectly && digitizer?.begin(at: point, edge: edge) == true
        let fullDisplay = androidViewport?.matchesPhysicalDisplay == true && androidViewport?.size == androidSnapshotSize
        androidContact = canSendDirectly &&
            androidTouch?.begin(at: point, pixels: CGSize(width: surfW, height: surfH),
                                consoleRotation: fullDisplay ? androidViewport?.rotation : nil) == true
        extendInteractivePreview()
        nextFrame = 0
        if e.type == .leftMouseDown { showContact(e) }
        press = (point, e.timestamp, e.locationInWindow, bottomEdge)
        edgeLastMoveAt = e.timestamp
        dragged = false
        if directContact { tick() }
        if androidContact, let androidPreview {
            // A press may land between display ticks on a previously idle tile.
            presentAndroidVideo(androidPreview, now: ProcessInfo.processInfo.systemUptime)
        }
    }

    private var warmingTap: UUID?
    private var warmReleased = false

    private func waitForDigitizer(_ id: UUID, point: CGPoint, panel: String, generation: Int, deadline: TimeInterval) {
        guard warmingTap == id else { return }
        guard panel == panelIdentity, displayGeneration == generation, !resourcesSuspended,
              window?.isKeyWindow == true, ProcessInfo.processInfo.systemUptime < deadline else {
            cancelContact()
            return
        }
        if warmReleased, readyForTouch, digitizer?.begin(at: point) == true {
            digitizer?.end(at: point)
            onLabInput?(.gesture(LabGesture(from: point, to: point, duration: 0.05, dragged: false).rotated(by: presentedTurns)))
            if workflowCapture.active { workflowCapture.touch(from: point, to: point, duration: 0.05, dragged: false) }
            extendInteractivePreview()
            refreshWorkflowSnapshot()
            warmingTap = nil
            warmReleased = false
            releaseGestureLeaseWhenIdle()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            self?.waitForDigitizer(id, point: point, panel: panel, generation: generation, deadline: deadline)
        }
    }

    override func mouseDragged(with e: NSEvent) {
        if warmingTap != nil { cancelContact(); return }
        if let casePress {
            let control = bezel.control(at: bezel.convert(e.locationInWindow, from: nil))
            bezel.pressedControl = control == casePress ? casePress : nil
            return
        }
        if let dragOrigin {
            let point = convert(e.locationInWindow, from: nil)
            guard allowsReordering, hypot(point.x - dragOrigin.x, point.y - dragOrigin.y) >= 4 else { return }
            self.dragOrigin = nil
            startCardDrag(with: e)
            return
        }
        guard let press, let point = fraction(e) else { return }
        if press.bottomEdge, lastLocation != point { edgeLastMoveAt = e.timestamp }
        lastLocation = point
        if directContact { digitizer?.move(to: point) }
        if androidContact { androidTouch?.move(to: point) }
        if !dragged && hypot(e.locationInWindow.x - press.windowPoint.x,
                            e.locationInWindow.y - press.windowPoint.y) > 3 {
            dragged = true
            showContact(nil)
        }
    }

    override func mouseUp(with e: NSEvent) {
        if warmingTap != nil {
            warmReleased = true
            showContact(nil)
            return
        }
        onPerformanceInput?()
        dragOrigin = nil
        if let casePress {
            self.casePress = nil
            bezel.pressedControl = nil
            guard bezel.control(at: bezel.convert(e.locationInWindow, from: nil)) == casePress else { return }
            switch casePress {
            case .power: invokeDeviceShortcut("lock")
            case .volumeUp: invokeDeviceShortcut("volumeUp")
            case .volumeDown: invokeDeviceShortcut("volumeDown")
            }
            return
        }
        guard let press, wheelLocation == nil else { return }
        let moved = CGPoint(x: e.locationInWindow.x - press.windowPoint.x, y: e.locationInWindow.y - press.windowPoint.y)
        finishPress(at: fraction(e) ?? lastLocation, time: e.timestamp, moved: moved)
    }

    private func finishPress(at end: CGPoint, time: TimeInterval, moved: CGPoint) {
        defer { press = nil; showContact(nil); releaseGestureLeaseWhenIdle() }
        guard let press else { return }
        let edgeButton = press.bottomEdge && dragged && moved.y >= displayView.bounds.height * 0.18 &&
            moved.y > abs(moved.x) ? (time - edgeLastMoveAt >= 0.22 ? "recents" : "home") : nil
        if let edgeButton {
            onLabInput?(.navigation(edgeButton))
            workflowCapture.button(edgeButton)
        } else {
            if let onLabInput {
                onLabInput(.gesture(LabGesture(from: press.point, to: end, duration: time - press.time,
                                                dragged: dragged).rotated(by: presentedTurns)))
            }
            if workflowCapture.active { workflowCapture.touch(from: press.point, to: end, duration: time - press.time, dragged: dragged) }
        }
        extendInteractivePreview()
        if directContact {
            digitizer?.end(at: end)
            refreshWorkflowSnapshot()
            directContact = false
            return
        }
        let duration = min(5, max(0.05, time - press.time))
        let pixels = CGSize(width: surfW, height: surfH)
        let start = press.point, wasDragged = dragged
        if androidContact, let androidTouch {
            androidContact = false
            pendingAndroidTouches += 1
            androidTouch.finish(at: end) { outcome in
                self.pendingAndroidTouches -= 1
                self.nextFrame = 0
                switch outcome {
                case .delivered: self.refreshWorkflowSnapshot()
                case .unavailable:
                    self.sendFallbackGesture(from: start, to: end, dragged: wasDragged, duration: duration, pixels: pixels)
                case .uncertain:
                    self.refreshWorkflowSnapshot()
                    NSSound.beep()
                }
                self.releaseGestureLeaseWhenIdle()
            }
            return
        }
        sendFallbackGesture(from: start, to: end, dragged: wasDragged, duration: duration, pixels: pixels,
                            systemButton: edgeButton)
    }

    private func sendFallbackGesture(from start: CGPoint, to end: CGPoint, dragged: Bool,
                                     duration: Double, pixels: CGSize, systemButton: String? = nil) {
        pendingFallbackGestures += 1
        inputQueue.async { [input, dragged] in
            defer { DispatchQueue.main.async {
                self.pendingFallbackGestures -= 1
                if self.android != nil { self.nextFrame = 0 }
                self.refreshWorkflowSnapshot()
                self.releaseGestureLeaseWhenIdle()
            } }
            do {
                if let android = self.android {
                    try android.gesture(from: start, to: end, dragged: dragged, duration: duration, pixels: pixels)
                } else if let systemButton {
                    try DeviceTools.simulatorNavigation(systemButton, device: self.udid)
                } else {
                    try input.gesture(start: start, end: end, dragged: dragged, duration: duration, pixels: pixels)
                }
            } catch {
                DispatchQueue.main.async { self.presentError(error) }
            }
        }
    }

    @objc private func cancelContact() {
        warmingTap = nil
        warmReleased = false
        wheelEnd?.cancel()
        wheelEnd = nil
        pendingScroll = .zero
        wheelLocation = nil
        casePress = nil
        bezel.pressedControl = nil
        if directContact { digitizer?.end(at: lastLocation) }
        directContact = false
        press = nil
        dragOrigin = nil
        if androidContact, let androidTouch {
            androidContact = false
            pendingAndroidTouches += 1
            androidTouch.finish(at: lastLocation, cancelled: true) { _ in
                self.pendingAndroidTouches -= 1
                self.releaseGestureLeaseWhenIdle()
            }
        }
        releaseGestureLeaseWhenIdle()
        showContact(nil)
    }

    private func releaseGestureLeaseWhenIdle() {
        deliverKeyboard()
        if pendingFallbackGestures == 0 && pendingAndroidTouches == 0 && pendingHomePresses == 0 && press == nil && warmingTap == nil &&
            !keyboardInFlight && keyboardQueue.isEmpty { gestureLease = nil }
    }

    override func viewDidHide() {
        super.viewDidHide()
        cancelContact()
        if isAnnotatingIssue { toggleIssueAnnotation() }
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            pausePreviews(now: ProcessInfo.processInfo.systemUptime, immediately: true)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            cancelContact()
            if isAnnotatingIssue { toggleIssueAnnotation() }
        }
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(cancelContact),
                name: NSWindow.didResignKeyNotification, object: newWindow)
        }
        super.viewWillMove(toWindow: newWindow)
    }

}

extension SimTile: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
}

// MARK: - Device workspace

final class Workspace: NSView {
    private final class DisplayTarget: NSObject {
        weak var workspace: Workspace?
        @objc func refresh(_ link: CADisplayLink) { workspace?.refreshPreviews(interval: link.targetTimestamp - link.timestamp) }
    }

    private static let orderPreference = "workspace.deviceOrder"
    private static let hiddenPreference = "workspace.hiddenDevicePreviews"
    private static let zoomPreference = "workspace.zoom"
    private static let sidebarWidthPreference = "workspace.sidebarWidth"
    private let preferences: UserDefaults
    private var deviceOrder: [String]
    private var hiddenPreviews: Set<String>
    private let document = DeviceGridView(frame: .zero)
    private let scroll = NSScrollView()
    private let canvasBackdrop = NSVisualEffectView()
    private let sidebarDivider = WorkspaceDivider()
    private var sidebarWidth: CGFloat?
    private let chooser = NSPopUpButton()
    private let title = NSTextField(labelWithString: L("设备工作台"))
    private let summary = NSTextField(labelWithString: "")
    private let empty = NSTextField(wrappingLabelWithString: L("启动一台模拟器，或连接设备后刷新。"))
    private lazy var restore = NSButton(title: L("返回工作台"), target: self, action: #selector(exitMini))
    private var savedWorkspace: (frame: NSRect, selection: String?)?
    private var tiles: [SimTile] = []
    private var animateFoldLayout = false
    private struct Catalog: Decodable {
        struct Runtime: Decodable {
            struct Model: Decodable { let identifier, name: String }
            let identifier, name: String
            let isAvailable: Bool
            let supportedDeviceTypes: [Model]?
        }
        struct Device: Decodable { let udid, name, state: String; let isAvailable: Bool }
        let runtimes: [Runtime]
        let devices: [String: [Device]]
        var iOS: [Runtime] {
            runtimes.filter { $0.isAvailable && $0.identifier.contains(".iOS-") }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        }
    }
    private var catalog: Catalog?
    private var catalogError: String?
    private let supportsIOS: Bool
    private var pendingManagedProfile: ManagedAndroid.Profile?
    private var managedAndroidPrompt = false
    private var androidAVDs: [String] = []
    private var androidCatalogStatus = L("正在读取 Android 设备…")
    private var inventoryTimer: Timer?
    private var inventoryPending = false
    private var lastInventory: [(String, String, Bool)]?
    private var inventoryRequest = 0
    private var selected: String?
    private var displayLink: CADisplayLink?
    private let displayTarget = DisplayTarget()
    private var toolbar: NSStackView!
    private lazy var identity = NSStackView(views: [title, summary])
    private static let toolbarHeight: CGFloat = 62
    private let toolbarBackground = NSVisualEffectView()
    private let toolbarDivider = NSBox()
    private let zoomRail = NSView()
    private let updateBadge = UpdateBadge(frame: .zero)
    private let zoomGlass = WorkbenchGlass(radius: 14)
    private let zoomLabel = NSTextField(labelWithString: "")
    private lazy var zoomInButton = zoomButton("plus", L("放大设备工作台"), #selector(zoomIn))
    private lazy var zoomOutButton = zoomButton("minus", L("缩小设备工作台"), #selector(zoomOut))
    private lazy var fitButton = zoomButton("rectangle.grid.2x2", L("适配全部设备"), #selector(fitAll))
    private var zoom: CGFloat?
    private var layoutZoom: CGFloat = 1
    private lazy var agentPanel = AgentPanel()
    private let launch = NSPopUpButton(frame: .zero, pullsDown: true)
    private var capturePane: NetworkCapture?
    private var databasePane: DatabaseInspector?
    private var performancePane: PerformancePanel?
    private let testLab = DeviceTestLab()
    private let sharing = DeviceSharing()
    private lazy var issues = WorkbenchButton(symbol: "list.bullet.rectangle", title: L("问题列表"), label: L("问题列表"),
                                               target: self, action: #selector(openIssueInbox))
    private var issuesTitleWidth: CGFloat { AppLanguage.current == .english ? 78 : 92 }
    private lazy var issuesWidth = issues.widthAnchor.constraint(equalToConstant: issuesTitleWidth)
    private lazy var shareWidth = sharing.button.widthAnchor.constraint(equalToConstant: shareTitleWidth)
    private var shareTitleWidth: CGFloat { AppLanguage.current == .english ? 129 : 98 }
    private lazy var testButton = WorkbenchButton(symbol: "checklist", title: L("测试"), label: L("设备测试"),
                                                 target: self, action: #selector(openTestLab))
    private lazy var testButtonWidth = testButton.widthAnchor.constraint(equalToConstant: 68)
    @objc private func openTestLab() { testLab.show() }
    private lazy var performanceButton = WorkbenchButton(symbol: "gauge.with.dots.needle.50percent", title: L("性能"),
        label: L("性能监控"), target: self, action: #selector(togglePerformance))
    private lazy var performanceTitleWidth: CGFloat = {
        let width = (performanceButton.title as NSString).size(withAttributes: [.font: WorkbenchChrome.labelFont]).width
        return max(68, ceil(width + 38))
    }()
    private lazy var performanceButtonWidth = performanceButton.widthAnchor.constraint(equalToConstant: performanceTitleWidth)
    private lazy var captureButton = WorkbenchButton(symbol: "waveform", title: L("抓包"), label: L("全局抓包"),
                                                     target: self, action: #selector(toggleCapture))
    private lazy var databaseButton = WorkbenchButton(symbol: "cylinder.split.1x2", title: L("数据库"), label: L("数据库预览"),
                                                      target: self, action: #selector(toggleDatabase))
    private lazy var dashboardButton = WorkbenchButton(symbol: "terminal", title: L("运行台"), label: L("运行台"),
                                                       target: self, action: #selector(openDashboard))
    private lazy var captureButtonWidth = captureButton.widthAnchor.constraint(equalToConstant: 72)
    private lazy var databaseButtonWidth = databaseButton.widthAnchor.constraint(equalToConstant: 85)
    private lazy var dashboardTitleWidth: CGFloat = {
        let textWidth = (dashboardButton.title as NSString).size(withAttributes: [.font: WorkbenchChrome.labelFont]).width
        return max(78, ceil(textWidth + 38))
    }()
    private lazy var dashboardButtonWidth = dashboardButton.widthAnchor.constraint(equalToConstant: dashboardTitleWidth)
    private lazy var mainToolButtons = [captureButton, databaseButton, performanceButton, testButton,
                                        sharing.button, dashboardButton, issues]

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshWorkspaceColor()
    }

    private func refreshWorkspaceColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
        }
    }

    @objc private func updateTransparency() {
        canvasBackdrop.isHidden = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        capturePane?.applyWorkspaceAppearance()
    }

    override convenience init(frame: NSRect) {
        self.init(frame: frame, preferences: .standard)
    }

    init(frame: NSRect, preferences: UserDefaults, supportsIOS: Bool = true) {
        self.preferences = preferences
        self.supportsIOS = supportsIOS
        deviceOrder = preferences.stringArray(forKey: Self.orderPreference) ?? []
        hiddenPreviews = Set(preferences.stringArray(forKey: Self.hiddenPreference) ?? [])
        if let value = preferences.object(forKey: Self.zoomPreference) as? NSNumber {
            zoom = CGFloat(value.doubleValue)
        }
        if let width = preferences.object(forKey: Self.sidebarWidthPreference) as? NSNumber {
            let value = CGFloat(width.doubleValue)
            if value.isFinite && value > 0 { sidebarWidth = value }
        }
        super.init(frame: frame)
        wantsLayer = true
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        summary.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        summary.textColor = WorkbenchChrome.muted
        WorkbenchChrome.styleMenu(chooser)
        WorkbenchChrome.styleMenu(launch)
        chooser.target = self
        chooser.action = #selector(selectDevice)
        chooser.setAccessibilityLabel(L("选择设备视图"))
        launch.addItem(withTitle: L("启动设备"))
        launch.item(at: 0)?.image = WorkbenchChrome.icon("plus")
        launch.menu?.delegate = self
        let reload = WorkbenchButton(symbol: "arrow.clockwise", label: L("刷新设备"), target: self, action: #selector(refreshDevices))
        reload.toolTip = L("刷新运行中的设备")
        testButton.toolTip = "Screen Inspector · Sync Control · AI Auto Test"
        testLab.activityChanged = { [weak self] active in
            self?.testButton.isAccent = active
            self?.testButton.showsAccentBackground = active
        }
        dashboardButton.toolTip = L("打开本机运行历史和设备控制台")
        let agent = WorkbenchButton(symbol: "sparkles", label: L("开发 Agent"), target: self, action: #selector(openAgentPanel))
        issues.toolTip = L("查看所有设备的问题标注")
        let appearance = AppAppearance.shared.toolbarButton()
        identity.orientation = .vertical
        identity.alignment = .leading
        identity.spacing = 3
        let devices = WorkbenchChrome.group([chooser, launch])
        let captureTools = WorkbenchChrome.group(mainToolButtons)
        let utilities = WorkbenchChrome.group([agent, appearance, reload])
        let controls: [NSView] = [chooser, launch] + mainToolButtons + [agent, appearance, reload]
        for control in controls {
            control.heightAnchor.constraint(equalToConstant: 32).isActive = true
        }
        for control in [agent, reload] { control.widthAnchor.constraint(equalToConstant: 34).isActive = true }
        appearance.widthAnchor.constraint(equalToConstant: 42).isActive = true
        chooser.widthAnchor.constraint(equalToConstant: 132).isActive = true
        launch.widthAnchor.constraint(greaterThanOrEqualToConstant: 94).isActive = true
        NSLayoutConstraint.activate([captureButtonWidth, databaseButtonWidth, performanceButtonWidth, testButtonWidth,
                                     shareWidth, dashboardButtonWidth, issuesWidth])
        toolbar = NSStackView(views: [identity, devices, captureTools, utilities, NSView()])
        toolbar.detachesHiddenViews = true
        toolbar.spacing = 10
        toolbar.alignment = .centerY
        // One compositor backdrop for the canvas, underneath the scroll view and all live previews.
        canvasBackdrop.material = .sidebar
        canvasBackdrop.blendingMode = .behindWindow
        canvasBackdrop.state = .active
        addSubview(canvasBackdrop)
        updateTransparency()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(updateTransparency),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        toolbarBackground.material = .titlebar
        toolbarBackground.blendingMode = .withinWindow
        toolbarDivider.boxType = .separator
        addSubview(toolbarBackground)
        addSubview(toolbarDivider)
        addSubview(toolbar)
        restore.isHidden = true
        addSubview(restore)
        scroll.hasVerticalScroller = true
        scroll.verticalScroller = WorkbenchScroller(frame: NSRect(x: 0, y: 0, width: 12, height: 100))
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = document
        document.moveCard = { [weak self] source, target, after in self?.moveDevice(source, relativeTo: target, after: after) ?? false }
        addSubview(scroll)
        sidebarDivider.isHidden = true
        sidebarDivider.onDrag = { [weak self] delta in
            guard let self else { return }
            let available = self.bounds.width
            let current = WorkspaceDivider.width(self.sidebarWidth, available: available)
            self.sidebarWidth = WorkspaceDivider.width(current + delta, available: available)
            self.needsLayout = true
            self.layoutSubtreeIfNeeded()
        }
        sidebarDivider.onResizeEnd = { [weak self] in
            guard let self, let width = self.sidebarWidth else { return }
            self.preferences.set(Double(width), forKey: Self.sidebarWidthPreference)
        }
        sidebarDivider.onReset = { [weak self] in
            guard let self else { return }
            self.sidebarWidth = nil
            self.preferences.removeObject(forKey: Self.sidebarWidthPreference)
            self.needsLayout = true
        }
        addSubview(sidebarDivider)
        zoomRail.addSubview(zoomGlass)
        zoomGlass.autoresizingMask = [.width, .height]
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 9, weight: .medium)
        zoomLabel.textColor = .secondaryLabelColor
        zoomLabel.alignment = .center
        for view in [zoomInButton, zoomLabel, zoomOutButton, fitButton] as [NSView] { zoomRail.addSubview(view) }
        addSubview(zoomRail)
        addSubview(updateBadge)
        refreshWorkspaceColor()
        empty.alignment = .center
        empty.textColor = .secondaryLabelColor
        document.addSubview(empty)
        sharing.tiles = { [weak self] in self?.tiles ?? [] }
        sharing.onSharedIssue = { [weak self] in
            self?.issues.image = WorkbenchChrome.icon("bell.badge.fill")
            self?.issues.statusTintColor = .systemOrange
            self?.issues.toolTip = L("收到新的共享标注，点击查看")
            IssueInbox.shared.refreshIfVisible()
        }
        sharing.startMonitoring()
        refreshDevices()
        displayTarget.workspace = self
        inventoryTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in
            guard let self, !self.inventoryPending, self.window?.occlusionState.contains(.visible) == true else { return }
            self.refreshInventory()
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit {
        displayLink?.invalidate()
        inventoryTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        displayLink?.invalidate()
        displayLink = nil
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        let link = window.displayLink(target: displayTarget, selector: #selector(DisplayTarget.refresh(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
        NotificationCenter.default.addObserver(self, selector: #selector(updatePreviewVisibility),
            name: NSWindow.didChangeOcclusionStateNotification, object: window)
        updatePreviewVisibility()
        if performancePane == nil && CommandLine.arguments.contains("--show-performance") {
            togglePerformance()
        } else if capturePane == nil && CommandLine.arguments.contains("--resume-network-capture") {
            showCapture(resume: true)
        }
    }

    @objc private func updatePreviewVisibility() {
        let visible = window?.occlusionState.contains(.visible) == true
        displayLink?.isPaused = !visible
        if !visible {
            let now = ProcessInfo.processInfo.systemUptime
            for tile in tiles { tile.pausePreviews(now: now, immediately: true) }
        }
    }

    private func refreshPreviews(interval: TimeInterval) {
        guard let window else { return }
        let visible = scroll.documentVisibleRect
        let pointer = document.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let now = ProcessInfo.processInfo.systemUptime
        // Let all the tiles sampled by this display tick commit together.
        CATransaction.begin()
        defer { CATransaction.commit() }
        for tile in tiles where !tile.isPreviewHidden {
            if !tile.isHidden && tile.frame.intersects(visible) {
                let primary = selected != nil || tiles.count == 1 || (window.isKeyWindow && visible.contains(pointer) && tile.frame.contains(pointer))
                tile.tick(preferFullRate: primary, displayInterval: interval)
            } else {
                tile.pausePreviews(now: now)
            }
        }
    }

    @objc private func openAgentPanel() { agentPanel.show(from: window) }
    @objc private func openIssueInbox() {
        issues.image = WorkbenchChrome.icon("list.bullet.rectangle")
        issues.statusTintColor = nil
        issues.toolTip = L("查看所有设备的问题标注")
        IssueInbox.shared.show()
    }

    @objc private func toggleCapture() {
        hidePerformance()
        hideDatabase()
        if let panel = capturePane {
            panel.setPanelVisible(panel.isHidden)
            needsLayout = true
            return
        }
        showCapture()
    }

    private func showCapture(resume: Bool = false) {
        let panel = NetworkCapture(frame: .zero)
        panel.onClose = { [weak self, weak panel] in
            panel?.setPanelVisible(false)
            self?.needsLayout = true
        }
        panel.onActivity = { [weak self] active in
            self?.captureButton.isAccent = active
            self?.captureButton.showsAccentBackground = active
            self?.captureButton.toolTip = active ? L("全局抓包进行中") : L("全局抓包")
        }
        capturePane = panel
        addSubview(panel, positioned: .below, relativeTo: updateBadge)
        panel.start(resume: resume)
        needsLayout = true
    }

    private var databaseDevices: [AppDatabase.Device] {
        tiles.map { tile in
            let connection: AppDatabase.Connection
            if let android = tile.android { connection = .android(android.serial) }
            else if tile.wiredIPhone != nil { connection = .exportOnly }
            else { connection = .simulator(tile.udid) }
            return AppDatabase.Device(id: tile.inventoryKey, name: tile.deviceName, connection: connection)
        }
    }

    private var performanceDevices: [PerformanceDevice] {
        tiles.map { tile in
            PerformanceDevice(id: tile.inventoryKey, name: tile.deviceName,
                              kind: tile.android != nil ? .android : tile.wiredIPhone != nil ? .iphone : .simulator,
                              target: tile.udid)
        }
    }

    @objc private func togglePerformance() {
        if performancePane?.isHidden == false { hidePerformance(); return }
        hideDatabase()
        capturePane?.setPanelVisible(false)
        if performancePane == nil {
            let pane = PerformancePanel(frame: .zero)
            pane.monitor.onClose = { [weak self] in self?.hidePerformance() }
            pane.monitor.onBadges = { [weak self] badges in
                for tile in self?.tiles ?? [] { tile.showPerformance(badges[tile.inventoryKey]) }
            }
            performancePane = pane
            addSubview(pane, positioned: .below, relativeTo: updateBadge)
        }
        performancePane?.isHidden = false
        performancePane?.monitor.setDevices(performanceDevices, preferred: selected)
        performancePane?.monitor.start()
        performanceButton.isAccent = true
        performanceButton.showsAccentBackground = true
        needsLayout = true
    }

    private func hidePerformance() {
        guard let pane = performancePane, !pane.isHidden else { return }
        pane.monitor.stop()
        pane.isHidden = true
        performanceButton.isAccent = false
        performanceButton.showsAccentBackground = false
        needsLayout = true
    }

    @objc private func toggleDatabase() {
        if databasePane?.isHidden == false { hideDatabase() }
        else { showDatabase(device: selected) }
    }

    private func showDatabase(device: String?) {
        hidePerformance()
        if databasePane == nil {
            let pane = DatabaseInspector(frame: .zero)
            pane.onClose = { [weak self] in self?.hideDatabase() }
            databasePane = pane
            addSubview(pane, positioned: .below, relativeTo: updateBadge)
        }
        capturePane?.setPanelVisible(false)
        databasePane?.setDevices(databaseDevices, preferred: device)
        databasePane?.isHidden = false
        databaseButton.isAccent = true
        databaseButton.showsAccentBackground = true
        needsLayout = true
    }

    private func hideDatabase() {
        guard databasePane?.isHidden == false else { return }
        databasePane?.isHidden = true
        databaseButton.isAccent = false
        databaseButton.showsAccentBackground = false
        needsLayout = true
    }

    func stopNetworkCapture(_ completion: @escaping () -> Void) {
        if let capturePane { capturePane.stop(completion) }
        else { completion() }
    }

    var resumesNetworkCapture: Bool { capturePane?.isActive == true }

    @objc private func openDashboard() {
        let root = DeviceTools.projectRoot()
        let script = root.appendingPathComponent("scripts/dashboard.sh")
        let python = root.appendingPathComponent("build/agent-venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: script.path), FileManager.default.isExecutableFile(atPath: python.path) else {
            presentError(DeviceTools.failure(L("请在项目目录运行 ./scripts/setup.sh，再从该项目的 build 目录打开 DeviceLoomAI。")))
            return
        }
        let process = Process()
        process.executableURL = script
        process.currentDirectoryURL = root
        process.arguments = ["--language", AppLanguage.current.rawValue]
        process.terminationHandler = { [weak self] finished in
            if finished.terminationStatus != 0 {
                DispatchQueue.main.async { self?.presentError(DeviceTools.failure(L("运行台启动失败，请在项目目录运行 ./scripts/dashboard.sh 查看诊断。"))) }
            }
        }
        do { try process.run() } catch { presentError(error) }
    }

    @objc func refreshDevices() {
        refreshInventory(reloadAndroidAVDs: true)
    }

    private func refreshInventory(reloadAndroidAVDs: Bool = false) {
        inventoryPending = true
        inventoryRequest += 1
        let request = inventoryRequest
        let supportsIOS = self.supportsIOS
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try AndroidDevice.connected() }
            let wired = Result { try WiredIPhone.connected() }
            let bootable = Result {
                guard supportsIOS else { throw DeviceTools.failure(L("安装 Xcode 后可启动 iOS 模拟器。")) }
                let data = try DeviceTools.run("xcrun", ["simctl", "list", "--json"])
                return try JSONDecoder().decode(Catalog.self, from: data)
            }
            let androidCatalog = reloadAndroidAVDs ? Result { try AndroidDevice.installedAVDs() } : nil
            // CoreSimulator service calls can block on another process. Only
            // reconcile the resulting device list on AppKit's main thread.
            let records = (supportsIOS ? SGFetchBooted() as? [[String: Any]] : nil) ?? []
            DispatchQueue.main.async {
                guard request == self.inventoryRequest else { return }
                self.inventoryPending = false
                switch bootable {
                case .success(let catalog): self.catalog = catalog; self.catalogError = nil
                case .failure(let error): self.catalogError = error.localizedDescription
                }
                if let androidCatalog {
                    switch androidCatalog {
                    case .success(let names):
                        self.androidAVDs = names
                        self.androidCatalogStatus = L("没有可启动的 Android 模拟器")
                    case .failure(let error):
                        self.androidAVDs = []
                        self.androidCatalogStatus = error.localizedDescription
                    }
                }
                let android = (try? result.get()) ?? self.tiles.compactMap(\.android)
                let wiredIPhones = (try? wired.get()) ?? self.tiles.compactMap(\.wiredIPhone)
                self.showDevices(records: records, android: android, wiredIPhones: wiredIPhones)
                if let profile = self.pendingManagedProfile,
                   let tile = self.tiles.first(where: { $0.android?.name == profile.avdName }) {
                    self.pendingManagedProfile = nil
                    if self.savedWorkspace != nil { self.exitMini() }
                    if self.selected != nil { self.focus(nil) }
                    self.layoutSubtreeIfNeeded()
                    tile.scrollToVisible(tile.bezel.frame)
                }
                if case .failure(let error) = result { self.summary.toolTip = error.localizedDescription }
                else { self.summary.toolTip = nil }
            }
        }
    }

    private func showDevices(records: [[String: Any]], android: [AndroidDevice], wiredIPhones: [WiredIPhone]) {
        let old = Dictionary(uniqueKeysWithValues: tiles.map { ($0.inventoryKey, $0) })
        let androidRecords: [[String: Any]] = android.map { device in
            let title = ManagedAndroid.Profile.matching(device.name)?.title ?? device.name
            return ["android": device, "udid": device.serial, "name": title]
        }
        let wiredRecords: [[String: Any]] = wiredIPhones.map { ["wiredIPhone": $0, "udid": $0.udid, "name": $0.name] }
        func inventoryKey(_ row: [String: Any], _ id: String) -> String {
            if row["wiredIPhone"] != nil { return "iphone:" + id }
            return row["android"] == nil ? id : "android:" + id
        }
        let sorted = (records + androidRecords + wiredRecords).sorted {
            let a = $0["name"] as? String ?? "", b = $1["name"] as? String ?? ""
            if a.contains("Duo") != b.contains("Duo") { return !a.contains("Duo") }
            if a == b { return ($0["udid"] as? String ?? "") < ($1["udid"] as? String ?? "") }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
        let snapshot = sorted.compactMap { row -> (String, String, Bool)? in
            guard let id = row["udid"] as? String, let name = row["name"] as? String else { return nil }
            return (inventoryKey(row, id), name, (row["wiredIPhone"] as? WiredIPhone)?.allowsCaptureNameMatch ?? false)
        }
        if let lastInventory, snapshot.elementsEqual(lastInventory, by: ==) { return }
        lastInventory = snapshot
        let ranks = Dictionary(deviceOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        let ordered = sorted.enumerated().sorted { first, second in
            let firstKey = inventoryKey(first.element, first.element["udid"] as? String ?? "")
            let secondKey = inventoryKey(second.element, second.element["udid"] as? String ?? "")
            return (ranks[firstKey] ?? deviceOrder.count + first.offset) < (ranks[secondKey] ?? deviceOrder.count + second.offset)
        }.map(\.element)
        tiles = ordered.enumerated().compactMap { index, record in
            guard let id = record["udid"] as? String else { return nil }
            let name = record["name"] as? String ?? id
            let key = inventoryKey(record, id)
            let wired = record["wiredIPhone"] as? WiredIPhone
            if let tile = old[key], tile.deviceName == name, tile.wiredIPhone == wired {
                tile.indexLabel.stringValue = String(index + 1)
                return tile
            }
            let tile = SimTile(device: record["dev"].map { $0 as AnyObject }, name: name, udid: id, index: index + 1,
                               android: record["android"] as? AndroidDevice, wiredIPhone: wired,
                               foldable: record["foldable"] as? Bool ?? false, isPad: record["isPad"] as? Bool ?? false)
            tile.isMini = savedWorkspace != nil && selected == key
            tile.setPreviewHidden(hiddenPreviews.contains(key))
            tile.onPreviewVisibilityChange = { [weak self] hidden in
                guard let self else { return }
                if hidden { self.hiddenPreviews.insert(key) } else { self.hiddenPreviews.remove(key) }
                self.preferences.set(self.hiddenPreviews.sorted(), forKey: Self.hiddenPreference)
            }
            tile.onDisplayResize = { [weak self, weak tile] in
                guard let self, let tile else { return }
                if tile.supportsFolding && !tile.isMini && tile.frame.width > 0 {
                    self.animateFoldLayout = true
                }
                self.needsLayout = true
                if tile.isMini { self.fitMini(tile) }
            }
            tile.onRefresh = { [weak self] in self?.refreshDevices() }
            tile.onCheckOwner = { [weak self] in self?.sharing.refresh() }
            tile.onInterrupt = { [weak self, weak tile] control in
                if let tile { self?.sharing.interrupt(tile, control) }
            }
            tile.onPerformanceInput = { [weak self] in self?.performancePane?.monitor.input(on: key) }
            tile.onFocus = { [weak self] in self?.focus(self?.selected == key ? nil : key) }
            tile.onDatabase = { [weak self] in self?.showDatabase(device: key) }
            tile.onMini = { [weak self] in self?.enterMini(key) }
            document.addSubview(tile)
            return tile
        }
        for tile in old.values where !tiles.contains(where: { $0 === tile }) { tile.removeFromSuperview() }
        rebuildChooser()
        databasePane?.setDevices(databaseDevices)
        performancePane?.monitor.setDevices(performanceDevices)
        testLab.update(tiles)
        if launch.isEnabled { summary.stringValue = L("\(tiles.count) 台在线") }
        if savedWorkspace != nil && !tiles.contains(where: { $0.inventoryKey == selected }) { exitMini() }
        focus(tiles.contains(where: { $0.inventoryKey == selected }) ? selected : nil)
    }

    private func rebuildChooser() {
        chooser.removeAllItems()
        chooser.addItem(withTitle: L("全部设备"))
        for tile in tiles {
            let entry = NSMenuItem(title: tile.deviceName, action: nil, keyEquivalent: "")
            entry.representedObject = tile.inventoryKey
            chooser.menu?.addItem(entry)
        }
    }

    private func moveDevice(_ source: String, relativeTo target: String, after: Bool) -> Bool {
        guard selected == nil, source != target,
              let from = tiles.firstIndex(where: { $0.inventoryKey == source }),
              let destination = tiles.firstIndex(where: { $0.inventoryKey == target }) else { return false }
        let insertion = destination + (after ? 1 : 0) - (from < destination ? 1 : 0)
        guard from != insertion else { return true }
        var known = Set(deviceOrder)
        deviceOrder += tiles.map(\.inventoryKey).filter { known.insert($0).inserted }
        deviceOrder.removeAll { $0 == source }
        if let sibling = deviceOrder.firstIndex(of: target) {
            deviceOrder.insert(source, at: sibling + (after ? 1 : 0))
        }
        preferences.set(deviceOrder, forKey: Self.orderPreference)
        let tile = tiles.remove(at: from)
        tiles.insert(tile, at: insertion)
        for (index, tile) in tiles.enumerated() { tile.indexLabel.stringValue = String(index + 1) }
        rebuildChooser()
        chooser.selectItem(at: 0)
        needsLayout = true
        layoutSubtreeIfNeeded()
        return true
    }

    @objc private func selectDevice() { focus(chooser.selectedItem?.representedObject as? String) }
    private func zoomButton(_ symbol: String, _ name: String, _ action: Selector) -> WorkbenchButton {
        WorkbenchButton(symbol: symbol, label: name, target: self, action: action)
    }

    @objc private func zoomIn() { changeZoom(by: 0.15) }
    @objc private func zoomOut() { changeZoom(by: -0.15) }

    private func changeZoom(by step: CGFloat) {
        let minimum = DeviceCanvasLayout.minimumWidth / DeviceCanvasLayout.standardWidth
        let maximum = min(DeviceCanvasLayout.maximumWidth, scroll.contentSize.width - 2 * DeviceCanvasLayout.gap)
            / DeviceCanvasLayout.standardWidth
        let value = min(maximum, max(minimum, layoutZoom + step))
        zoom = value
        preferences.set(Double(value), forKey: Self.zoomPreference)
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    @objc private func fitAll() {
        zoom = nil
        preferences.removeObject(forKey: Self.zoomPreference)
        focus(nil)
        layoutSubtreeIfNeeded()
    }

    private func enterMini(_ id: String) {
        guard let window, savedWorkspace == nil,
              let tile = tiles.first(where: { $0.inventoryKey == id }) else { return }
        savedWorkspace = (window.frame, selected)
        window.setFrameAutosaveName("")
        window.level = .floating
        window.minSize = NSSize(width: 185, height: 250)
        window.title = tile.deviceName
        toolbar.isHidden = true
        restore.isHidden = false
        tile.isMini = true
        focus(id)
        fitMini(tile)
    }

    private func fitMini(_ tile: SimTile) {
        guard let window else { return }
        let aspect = tile.previewAspect
        let width = min(aspect >= 1 ? 420 : tile.foldable ? 310 : 230, 465 * aspect + 2)
        let footprint = tile.bezel.deviceStyle.caseRatio(for: aspect, turns: tile.bezel.quarterTurns)
        let content = NSRect(x: 0, y: 0, width: width, height: width * footprint.height / footprint.width +
                             32 + DeviceShortcuts.reservedHeight)
        let frame = window.frameRect(forContentRect: content)
        window.minSize = NSSize(width: 150, height: 150)
        positionMini(window, size: frame.size)
    }

    private func positionMini(_ window: NSWindow, size: NSSize) {
        let visible = window.screen?.visibleFrame ?? window.frame
        let origin = NSPoint(x: min(max(window.frame.minX, visible.minX), visible.maxX - size.width),
                             y: max(visible.minY, min(window.frame.maxY, visible.maxY) - size.height))
        window.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    @objc private func exitMini() {
        guard let window, let savedWorkspace else { return }
        self.savedWorkspace = nil
        tiles.first(where: { $0.isMini })?.isMini = false
        toolbar.isHidden = false
        restore.isHidden = true
        window.level = .normal
        window.minSize = NSSize(width: 680, height: 400)
        window.title = "DeviceLoomAI"
        window.setFrameAutosaveName("SimGrid Workspace")
        window.setFrame(savedWorkspace.frame, display: true)
        focus(tiles.contains(where: { $0.inventoryKey == savedWorkspace.selection }) ? savedWorkspace.selection : nil)
    }

    private func focus(_ id: String?) {
        selected = id
        if let id { performancePane?.monitor.selection = id }
        chooser.selectItem(at: id.flatMap { target in tiles.firstIndex(where: { $0.inventoryKey == target }).map { $0 + 1 } } ?? 0)
        for tile in tiles {
            tile.isHidden = id != nil && tile.inventoryKey != id
            tile.isFocused = tile.inventoryKey == id
            tile.allowsReordering = id == nil && tiles.count > 1
        }
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let mini = savedWorkspace != nil
        toolbarBackground.isHidden = mini
        toolbarDivider.isHidden = mini
        zoomRail.isHidden = mini
        if mini {
            updateBadge.frame = .zero
            capturePane?.frame = .zero
            databasePane?.frame = .zero
            performancePane?.frame = .zero
            sidebarDivider.isHidden = true
            restore.frame = NSRect(x: 6, y: 2, width: bounds.width - 12, height: 24)
            scroll.frame = NSRect(x: 0, y: 28, width: bounds.width, height: max(1, bounds.height - 28))
            canvasBackdrop.frame = scroll.frame
            document.frame = NSRect(origin: .zero, size: scroll.contentView.bounds.size)
            tiles.first(where: { !$0.isHidden })?.frame = document.bounds
            empty.isHidden = true
            return
        }

        let header = Self.toolbarHeight
        let english = AppLanguage.current == .english
        let narrow = bounds.width < (english ? 1280 : 1100)
        let groupSpacing: CGFloat = bounds.width < 710 ? 4 : 10
        if toolbar.spacing != groupSpacing { toolbar.spacing = groupSpacing }
        identity.isHidden = bounds.width < (english ? 884 : 774)
        let captureWidth: CGFloat = narrow ? 34 : 72
        if captureButtonWidth.constant != captureWidth {
            captureButtonWidth.constant = captureWidth
            databaseButtonWidth.constant = narrow ? 34 : 85
            testButtonWidth.constant = narrow ? 34 : 68
            performanceButtonWidth.constant = narrow ? 34 : performanceTitleWidth
            dashboardButtonWidth.constant = narrow ? 34 : dashboardTitleWidth
            issuesWidth.constant = narrow ? 34 : issuesTitleWidth
            shareWidth.constant = narrow ? 34 : shareTitleWidth
            for button in mainToolButtons {
                button.imagePosition = narrow ? .imageOnly : .imageLeading
            }
        }
        toolbarBackground.frame = NSRect(x: 0, y: 0, width: bounds.width, height: header)
        toolbarDivider.frame = NSRect(x: 0, y: header - 1, width: bounds.width, height: 1)
        toolbar.frame = NSRect(x: 16, y: 10, width: max(1, bounds.width - 32), height: 42)
        let paneVisible = capturePane?.isHidden == false || databasePane?.isHidden == false || performancePane?.isHidden == false
        let paneWidth = paneVisible ? WorkspaceDivider.width(sidebarWidth, available: bounds.width) : 0
        let handleWidth = paneVisible ? WorkspaceDivider.thickness : 0
        let railWidth: CGFloat = 56
        scroll.frame = NSRect(x: railWidth, y: header, width: max(1, bounds.width - handleWidth - paneWidth - railWidth),
                              height: max(1, bounds.height - header))
        canvasBackdrop.frame = bounds
        sidebarDivider.isHidden = !paneVisible
        sidebarDivider.frame = NSRect(x: scroll.frame.maxX, y: header, width: handleWidth, height: scroll.frame.height)
        let pane = NSRect(x: sidebarDivider.frame.maxX, y: header, width: paneWidth, height: scroll.frame.height)
        capturePane?.frame = pane
        databasePane?.frame = pane
        performancePane?.frame = pane
        updateBadge.frame = NSRect(x: bounds.width - 56, y: bounds.height - 56, width: 42, height: 42)

        zoomRail.frame = NSRect(x: 10, y: header + 14, width: 38, height: 119)
        zoomInButton.frame = NSRect(x: 4, y: 87, width: 30, height: 26)
        zoomLabel.frame = NSRect(x: 0, y: 70, width: 38, height: 13)
        zoomOutButton.frame = NSRect(x: 4, y: 40, width: 30, height: 26)
        fitButton.frame = NSRect(x: 4, y: 6, width: 30, height: 26)

        let viewport = scroll.contentView.bounds.size
        let gap = DeviceCanvasLayout.gap
        let width = max(1, viewport.width - 2 * gap)
        let visible = tiles.filter { !$0.isHidden }
        let canvas = DeviceCanvasLayout.arrange(in: viewport, previews: visible.map(\.cardPreview), zoom: zoom)
        layoutZoom = (canvas.usesHeightLimit ? DeviceCanvasLayout.minimumWidth : canvas.cardWidth) / DeviceCanvasLayout.standardWidth
        if selected != nil { zoomLabel.stringValue = L("单台") }
        else if visible.isEmpty { zoomLabel.stringValue = "—" }
        else if zoom == nil { zoomLabel.stringValue = L("适配") }
        else { zoomLabel.stringValue = "\(Int((layoutZoom * 100).rounded()))%" }
        zoomInButton.isEnabled = selected == nil && !visible.isEmpty &&
            layoutZoom * DeviceCanvasLayout.standardWidth < min(width, DeviceCanvasLayout.maximumWidth) - 1
        zoomOutButton.isEnabled = selected == nil && !visible.isEmpty && !canvas.usesHeightLimit && canvas.cardWidth > DeviceCanvasLayout.minimumWidth + 1
        fitButton.isAccent = zoom == nil && selected == nil
        fitButton.isEnabled = !visible.isEmpty
        document.usesColumns = selected == nil && canvas.columns > 1
        let slide = animateFoldLayout && !inLiveResize && window?.isVisible == true &&
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        animateFoldLayout = false
        if selected != nil, let tile = visible.first {
            let frame = NSRect(x: gap, y: gap, width: width, height: max(180, viewport.height - 2 * gap))
            if tile.frame != frame { tile.frame = frame; tile.needsLayout = true }
        } else {
            for (tile, frame) in zip(visible, canvas.frames) where tile.frame != frame {
                let old = tile.frame
                tile.frame = frame
                tile.needsLayout = true
                // Move same-row cards on the compositor, without resizing video
                // surfaces on every animation frame or dragging cards across rows.
                if slide, !old.isEmpty, abs(old.minY - frame.minY) < 1, abs(old.midX - frame.midX) > 1 {
                    let move = CABasicAnimation(keyPath: "transform.translation.x")
                    move.fromValue = old.midX - frame.midX
                    move.toValue = 0
                    move.duration = 0.20
                    move.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    tile.layer?.add(move, forKey: "foldLayout")
                }
            }
        }
        let height = selected != nil ? (visible.first?.frame.maxY ?? 0) + gap : canvas.height
        document.frame = NSRect(x: 0, y: 0, width: viewport.width, height: max(viewport.height, height))
        empty.isHidden = !visible.isEmpty
        empty.frame = NSRect(x: gap, y: viewport.height * 0.4, width: width, height: 50)
    }

}

extension Workspace: NSMenuDelegate {
    private enum LaunchTarget {
        case iOS(String)
        case android(String)
        case runningAndroid(String)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        while menu.numberOfItems > 1 { menu.removeItem(at: 1) }
        var iOS: [(String, LaunchTarget)] = []
        if let catalog {
            let create = menu.addItem(withTitle: L("创建 iOS 模拟器…"), action: nil, keyEquivalent: "")
            let versions = NSMenu()
            create.submenu = versions
            for runtime in catalog.iOS {
                let entry = versions.addItem(withTitle: runtime.name, action: nil, keyEquivalent: "")
                let models = NSMenu()
                entry.submenu = models
                for model in runtime.supportedDeviceTypes ?? [] {
                    let action = models.addItem(withTitle: model.name, action: #selector(createDevice(_:)), keyEquivalent: "")
                    action.target = self
                    action.representedObject = [runtime.identifier, model.identifier]
                }
                for device in catalog.devices[runtime.identifier, default: []] where device.isAvailable && device.state == "Shutdown" {
                    iOS.append((device.name + " · " + runtime.name, .iOS(device.udid)))
                }
            }
            menu.addItem(.separator())
        }
        let profiles = ManagedAndroid.Profile.allCases
        let managedNames = Set(profiles.map(\.avdName))
        let installedAndroid = Set(androidAVDs).subtracting(managedNames)
        let runningNames = Set(tiles.compactMap { $0.android?.name })
        let activeAVDs = Dictionary(tiles.compactMap { tile -> (String, String)? in
            guard let device = tile.android, device.supportsResourceTuning, !managedNames.contains(device.name) else { return nil }
            return (device.name, tile.inventoryKey)
        }, uniquingKeysWith: { first, _ in first })
        let android = installedAndroid.union(activeAVDs.keys).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { name -> (String, LaunchTarget) in
                if let id = activeAVDs[name] { return (name + L(" · 运行中"), .runningAndroid(id)) }
                return (name, .android(name))
            }
        let iOSStatus = catalogError ?? (catalog == nil ? L("正在读取 iOS 设备…") : L("没有可启动的 iOS 模拟器"))

        func addPlatform(_ title: String, to root: NSMenu, choices: [(String, LaunchTarget)], empty: String,
                         slim: Bool) {
            let list = NSMenu()
            root.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = list
            if choices.isEmpty {
                list.addItem(withTitle: empty, action: nil, keyEquivalent: "")
            }
            for (name, target) in choices {
                let item = list.addItem(withTitle: name, action: #selector(launchSelection(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = (target, slim)
            }
        }
        addPlatform("iOS · SimSlim", to: menu, choices: iOS, empty: iOSStatus, slim: true)
        let androidMenu = NSMenu()
        menu.addItem(withTitle: L("Android 模拟器"), action: nil, keyEquivalent: "").submenu = androidMenu
        addManagedAndroidDevices(to: androidMenu, runningNames: runningNames)
        androidMenu.addItem(.separator())
        addPlatform(L("本地 AVD · avdslim"), to: androidMenu, choices: android, empty: androidCatalogStatus, slim: true)
        guard !iOS.isEmpty || !android.isEmpty else { return }
        menu.addItem(.separator())
        let stock = NSMenu()
        menu.addItem(withTitle: L("普通启动"), action: nil, keyEquivalent: "").submenu = stock
        if !iOS.isEmpty { addPlatform("iOS", to: stock, choices: iOS, empty: iOSStatus, slim: false) }
        if !android.isEmpty { addPlatform("Android", to: stock, choices: android, empty: androidCatalogStatus, slim: false) }
    }

    @objc private func createDevice(_ sender: NSMenuItem) {
        guard let identifiers = sender.representedObject as? [String], identifiers.count == 2 else { return }
        let alert = NSAlert()
        alert.messageText = L("创建模拟器")
        alert.informativeText = sender.title
        let name = NSTextField(string: sender.title)
        name.frame.size = NSSize(width: 280, height: 24)
        alert.accessoryView = name
        alert.window.initialFirstResponder = name
        alert.addButton(withTitle: L("创建并启动"))
        alert.addButton(withTitle: L("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let chosenName = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chosenName.isEmpty else { return }
        startDevice(L("SimSlim 正在创建并启动…")) {
            guard (try? DeviceTools.process("simslim", [])) != nil else {
                throw DeviceTools.failure(L("缺少 SimSlim。请运行 ./scripts/setup.sh 后再创建。"))
            }
            let data = try DeviceTools.run("xcrun", ["simctl", "create", chosenName, identifiers[1], identifiers[0]])
            guard let id = UUID(uuidString: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw DeviceTools.failure(L("无法读取新建模拟器的 ID"))
            }
            try DeviceTools.bootIOSSimulator(id.uuidString)
        }
    }

    func addManagedAndroidDevices(to menu: NSMenu, runningNames: Set<String>) {
        let profiles = ManagedAndroid.Profile.allCases
        let running = profiles.filter { runningNames.contains($0.avdName) }
        let stopped = profiles.filter { !runningNames.contains($0.avdName) }
        let switchHint = L("切换模式请先关闭此模拟器，已安装的应用和数据会保留。")
        func add(_ profile: ManagedAndroid.Profile, mode: ManagedAndroid.LaunchMode, to list: NSMenu,
                 suffix: String = "", hint: String? = nil) {
            let item = list.addItem(withTitle: profile.title + suffix, action: #selector(selectManagedAndroid(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (profile, mode)
            item.image = WorkbenchChrome.icon(profile.icon)
            item.toolTip = hint ?? mode.detail
        }
        if !running.isEmpty {
            menu.addItem(.sectionHeader(title: L("运行中 · 切换模式前请先关机")))
            for profile in running {
                let mode = profile.lastLaunchMode
                let title: String?
                if mode == .lowMemory, let memory = profile.lastLaunchMemoryMB {
                    title = L("低内存 · \(memory) MB")
                } else if mode == .minimal, let memory = profile.lastLaunchMemoryMB {
                    title = L("极省内存 · \(memory) MB")
                } else {
                    title = mode?.title
                }
                add(profile, mode: mode ?? .lowMemory, to: menu, suffix: title.map { " · " + $0 } ?? "", hint: switchHint)
            }
        }
        guard !stopped.isEmpty else { return }
        menu.addItem(.sectionHeader(title: L("默认低内存 · 1.5 GB · 降低分辨率，关闭音频和相机")))
        let suffix = ManagedAndroid.needsDownload ? L(" · 首次下载…") : L(" · 启动")
        for profile in stopped { add(profile, mode: .lowMemory, to: menu, suffix: suffix) }
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: L("原始分辨率 · 保留音频和模拟摄像头")))
        for mode in ManagedAndroid.LaunchMode.allCases where mode != .lowMemory {
            if mode == .minimal { menu.addItem(.sectionHeader(title: L("轻量测试 · 大型应用可能卡顿"))) }
            let list = NSMenu()
            let group = menu.addItem(withTitle: mode.title, action: nil, keyEquivalent: "")
            group.submenu = list
            group.toolTip = mode.detail
            for profile in stopped { add(profile, mode: mode, to: list) }
        }
    }

    @objc private func selectManagedAndroid(_ sender: NSMenuItem) {
        guard let (profile, mode) = sender.representedObject as? (ManagedAndroid.Profile, ManagedAndroid.LaunchMode) else { return }
        if tiles.contains(where: { $0.android?.name == profile.avdName }) {
            showManagedAndroid(profile)
        } else {
            startManagedAndroid(profile, mode: mode)
        }
    }

    func startManagedAndroid(_ profile: ManagedAndroid.Profile, mode: ManagedAndroid.LaunchMode) {
        guard launch.isEnabled, !managedAndroidPrompt else { return }
        guard ManagedAndroid.needsApproval else { bootManagedAndroid(profile, mode: mode); return }
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = L("准备内置 Android 16")
        alert.informativeText = L("首次启动会从 Google 下载模拟器和系统镜像。组件保存在本机，之后可直接启动。")
        let terms = NSTextField(labelWithString: L("Android SDK 许可条款"))
        terms.attributedStringValue = NSAttributedString(string: terms.stringValue, attributes: [.link: ManagedAndroid.terms])
        terms.allowsEditingTextAttributes = true
        terms.isSelectable = true
        terms.sizeToFit()
        alert.accessoryView = terms
        alert.addButton(withTitle: L("同意并下载"))
        alert.addButton(withTitle: L("取消"))
        managedAndroidPrompt = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.managedAndroidPrompt = false
            guard response == .alertFirstButtonReturn else { return }
            do {
                try ManagedAndroid.approveDownload()
                self.bootManagedAndroid(profile, mode: mode)
            } catch { self.presentError(error) }
        }
    }

    func showManagedAndroid(_ profile: ManagedAndroid.Profile) {
        pendingManagedProfile = profile
        refreshDevices()
    }

    private func bootManagedAndroid(_ profile: ManagedAndroid.Profile, mode: ManagedAndroid.LaunchMode) {
        startDevice(L("正在准备 \(profile.title)…"), completion: { [weak self] in
            self?.pendingManagedProfile = profile
        }) { [weak self] in
            _ = try ManagedAndroid.start(profile, mode: mode) { message in
                DispatchQueue.main.async { self?.summary.stringValue = message }
            }
        }
    }

    @objc private func launchSelection(_ sender: NSMenuItem) {
        guard let (target, slim) = sender.representedObject as? (LaunchTarget, Bool) else { return }
        switch target {
        case .iOS(let id):
            startDevice(slim ? L("SimSlim 正在启动并精简…") : L("正在启动 iOS…")) {
                try DeviceTools.bootIOSSimulator(id, slim: slim)
            }
        case .android(let name):
            startDevice(slim ? L("avdslim 正在启动并精简…") : L("正在启动 Android…")) {
                try AndroidDevice.bootAVD(name, slim: slim)
            }
        case .runningAndroid(let id):
            if tiles.contains(where: { $0.inventoryKey == id }) { focus(id) }
        }
    }

    private func startDevice(_ status: String, completion: (() -> Void)? = nil, _ boot: @escaping () throws -> Void) {
        launch.isEnabled = false
        summary.stringValue = status
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try boot() }
            DispatchQueue.main.async {
                self.launch.isEnabled = true
                self.summary.stringValue = L("\(self.tiles.count) 台在线")
                switch result {
                case .success: completion?()
                case .failure(let error): self.presentError(error)
                }
                self.refreshDevices()
            }
        }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    private var pendingAndroidRequest: ManagedAndroid.Request?
    private var changingLanguage = false

    func changeLanguage(to language: AppLanguage) {
        guard !changingLanguage else { return }
        let reopener = Process()
        reopener.executableURL = URL(fileURLWithPath: "/bin/sh")
        let waitAndOpen = """
            for attempt in $(/usr/bin/seq 240); do
                if ! kill -0 "$1" 2>/dev/null; then
                    shift
                    exec /usr/bin/open -a "$@"
                fi
                sleep 0.25
            done
            """
        reopener.arguments = ["-c", waitAndOpen, "DeviceLoomAI",
                             String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        if (window?.contentView as? Workspace)?.resumesNetworkCapture == true {
            reopener.arguments?.append(contentsOf: ["--args", "--resume-network-capture"])
        }
        do {
            try reopener.run()
            changingLanguage = true
            language.save()
            NSApp.terminate(nil)
        } catch {
            NSApp.presentError(error)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppAppearance.shared.start()
        let supportsIOS = SGLoadFrameworks()
        window = NSWindow(contentRect: NSRect(x: 80, y: 60, width: 1180, height: 760),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        // Quit cleanup still needs the workspace after the last window closes.
        window.isReleasedWhenClosed = false
        window.title = "DeviceLoomAI"
        window.minSize = NSSize(width: 680, height: 400)
        window.setFrameAutosaveName("SimGrid Workspace")
        window.contentView = Workspace(frame: window.contentLayoutRect, preferences: .standard, supportsIOS: supportsIOS)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let request = pendingAndroidRequest { openManagedAndroid(request) }
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        if let request = urls.lazy.compactMap(ManagedAndroid.Request.init(url:)).first {
            openManagedAndroid(request)
        }
    }
    private func openManagedAndroid(_ request: ManagedAndroid.Request) {
        guard let workspace = window?.contentView as? Workspace else { pendingAndroidRequest = request; return }
        pendingAndroidRequest = nil
        window.makeKeyAndOrderFront(nil)
        if request.setup { workspace.startManagedAndroid(request.profile, mode: request.mode) }
        else { workspace.showManagedAndroid(request.profile) }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !window.isVisible { window.makeKeyAndOrderFront(nil) }
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        SimulatorClipboardBackup.restoreIfStaged()
        let group = DispatchGroup()
        group.enter()
        AndroidPreview.stopAll { group.leave() }
        group.enter()
        DeviceReport.finishBeforeQuit { group.leave() }
        group.enter()
        DeviceRecording.finishBeforeQuit { group.leave() }
        if let workspace = window?.contentView as? Workspace {
            group.enter()
            workspace.stopNetworkCapture { group.leave() }
        }
        group.notify(queue: .main) { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
#if !SIMGRID_TESTING
@main struct SimGridApp {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--start-managed-android" {
            do {
                let args = CommandLine.arguments.dropFirst(2)
                guard args.count <= 2, let profile = ManagedAndroid.Profile(rawValue: args.first ?? "phone"),
                      let mode = ManagedAndroid.LaunchMode(rawValue: args.dropFirst().first ?? ManagedAndroid.LaunchMode.lowMemory.rawValue) else {
                    FileHandle.standardError.write(Data("Expected [phone|tablet|fold] [low-memory|balanced|performance|minimal].\n".utf8))
                    exit(2)
                }
                var response: [String: Any] = ["profile": profile.rawValue, "name": profile.title, "requested_mode": mode.rawValue]
                if ManagedAndroid.needsDownload {
                    response["status"] = ManagedAndroid.needsApproval ? "approval_required" : "download_required"
                } else {
                    let device = try ManagedAndroid.start(profile, mode: mode)
                    response["mode"] = profile.lastLaunchMode?.rawValue ?? "unknown"
                    response["memory_mb"] = profile.lastLaunchMemoryMB
                    response["status"] = "ready"
                    response["device"] = "android:" + device.serial
                }
                print(String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self))
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
            return
        }
        let app = NSApplication.shared
        let delegate = Delegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
#endif
