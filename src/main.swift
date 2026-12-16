import UniformTypeIdentifiers
import Cocoa
import CoreVideo
import IOSurface
import ObjectiveC

@_silgen_name("SGLoadFrameworks") func SGLoadFrameworks() -> Bool
@_silgen_name("SGFetchBooted") func SGFetchBooted() -> NSArray?
@_silgen_name("SGFrameForSize") func SGFrameForSize(_ dev: AnyObject, _ width: Int32, _ height: Int32) -> AnyObject?

// MARK: - Tile (card with phone bezel + live IOSurface)

final class SimTile: NSView {
    private static let cardHighlight = IssuePanelSurface.color(0xFCFCFD, 0x313337)
    private static let cardTint = IssuePanelSurface.color(0xF2F4F7, 0x222427)
    let displayView = NSView(frame: .zero)
    let bezel = BezelView()
    private let cardSurface = CAGradientLayer()
    private let rotatedScreen = CALayer()
    private let previewBlackout = CALayer()
    private let contact = CALayer()
    private let resources = WorkbenchButton(symbol: "ellipsis.circle", label: L("设备操作"))
    private lazy var focusButton = WorkbenchButton(symbol: "arrow.up.left.and.arrow.down.right", label: L("放大设备"),
                                                   target: self, action: #selector(focusDevice))
    private lazy var foldButton = WorkbenchButton(symbol: "rectangle.portrait.on.rectangle.portrait",
                                                   label: L("展开设备"), target: self, action: #selector(toggleFold))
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
    private let androidPreview: AndroidPreview?
    private let androidTouch: AndroidTouchStream?
    private var androidFrame: AndroidPreview.Frame?
    private var androidSnapshotSize = CGSize.zero
    private var androidViewport: AndroidDevice.Viewport?
    private var androidCornersKnown = false
    private var lastAndroidVideoFrame: TimeInterval = 0
    private var lastAndroidInteraction: TimeInterval = 0
    private var nextAndroidGeometryCheck: TimeInterval = 0
    let workflowCapture = WorkflowCapture()
    let workflowCaptureQueue = DispatchQueue(label: "DeviceLoom.WorkflowCapture", qos: .utility)
    var pendingWorkflowSnapshot: DispatchWorkItem?
    private lazy var deviceMenu = DeviceMenu(tile: self)
    private lazy var shortcuts = DeviceShortcuts(owner: self, resources: resources)
    func setupNativeRefresh() { deviceMenu.startXcodeBuild() }
    private var issueEditor: IssueAnnotationEditor?
    private let issuePin = CALayer()
    private var issuePoint: CGPoint?
    private(set) var isAnnotatingIssue = false
    weak var debuggerLease: DeviceTools.Lease?
    private var gestureLease: DeviceTools.Lease?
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
        DeviceCanvasLayout.Preview(aspect: cardAspect, style: foldable ? .duoCover : bezel.deviceStyle)
    }
    var canShutDown: Bool { wiredIPhone == nil && (android?.supportsResourceTuning ?? true) }
    var onFocus: (() -> Void)?
    var onDatabase: (() -> Void)?
    var isFocused = false {
        didSet {
            guard isFocused != oldValue else { return }
            let label = isFocused ? L("返回所有设备") : L("放大设备")
            let symbol = isFocused ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
            focusButton.image = WorkbenchChrome.icon(symbol)
            focusButton.setAccessibilityLabel(label)
            focusButton.toolTip = label
            focusButton.isAccent = isFocused
        }
    }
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
    private var requestedSimulatorTurns: Int?
    private var panelSize: (Int32, Int32) = (0, 0)
    private var panelIdentity: String?
    private var panelIsCover = true
    private var awaitingPanelFrame = false
    private var geometryAction = false
    private var androidTransition: (turns: Int?, deadline: TimeInterval)?
    private var nextPanelCheck: TimeInterval = 0
    private var fastPanelChecksUntil: TimeInterval = 0
    private var panelPending = false
    private var previewTurns: Int { ((requestedSimulatorTurns ?? panelTurns) + manualTurns) % 4 }
    private var presentedTurns: Int { awaitingPanelFrame ? displayedFrameTurns : previewTurns }
    var isDeviceLandscape: Bool {
        if let desired = androidTransition?.turns { return desired % 2 != 0 }
        return device == nil ? previewAspect > 1 : presentedTurns % 2 != 0
    }
    var supportsFolding: Bool { foldable || android?.supportsFolding == true }
    private(set) var foldPose: String?
    private(set) var hingeAngle: Double?

    struct Panel: Decodable {
        let nativeSize: [Int32]
        let displayId: Int?
        let primary: Bool?
        let currentOrientation, backlightState, uniqueId: String?
    }
    private struct PanelTable: Decodable { let displays: [Panel] }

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

    fileprivate func refreshChromeColors() {
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardSurface.colors = [
                Self.cardHighlight.withAlphaComponent(opaque ? 1 : 0.67).cgColor,
                Self.cardTint.withAlphaComponent(opaque ? 1 : 0.48).cgColor,
            ]
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshChromeColors()
    }

    init(device: AnyObject?, name: String, udid: String, index: Int, android: AndroidDevice? = nil,
         wiredIPhone: WiredIPhone? = nil, foldable: Bool = false) {
        self.udid = udid
        self.foldable = foldable
        input = DeviceTools.Input(device: udid)
        self.android = android
        self.wiredIPhone = wiredIPhone
        if foldable { cardAspect = 0.69 }
        wiredPreview = wiredIPhone.map(WiredIPhonePreview.init)
        androidPreview = android.map(AndroidPreview.init)
        androidTouch = android.map { AndroidTouchStream(serial: $0.serial) }
        digitizer = device.map { SGTouchChannel(device: $0) }
        deviceName = name
        self.device = device
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.6
        cardSurface.name = "deviceCardSurface"
        cardSurface.cornerRadius = 10
        cardSurface.masksToBounds = true
        cardSurface.startPoint = CGPoint(x: 0.5, y: 1)
        cardSurface.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.insertSublayer(cardSurface, at: 0)
        refreshChromeColors()

        // header: index + name + icon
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
        resources.toolTip = L("设备操作 · ") + name
        deviceMenu.populate(resourcesMenu)
        let contextMenu = NSMenu()
        deviceMenu.populate(contextMenu)
        self.menu = contextMenu
        if wiredIPhone == nil {
            recordingChanged(DeviceRecording.isRecording(udid))
        }
        let mini = WorkbenchButton(symbol: "pip.enter", label: L("缩为悬浮小窗"), target: self, action: #selector(openMini))
        mini.setAccessibilityIdentifier("deviceCardMini")
        focusButton.setAccessibilityIdentifier("deviceCardFocus")
        let headerActions = (supportsFolding ? [foldButton] : []) + [mini, focusButton]
        if supportsFolding { foldButton.setAccessibilityIdentifier("deviceFoldPosture") }
        for button in headerActions {
            button.widthAnchor.constraint(equalToConstant: 26).isActive = true
            button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        }
        let actions = WorkbenchChrome.group(headerActions, height: 32)
        actions.identifier = NSUserInterfaceItemIdentifier("deviceCardActionGroup")
        dragGrip.image = WorkbenchChrome.icon("grip")
        dragGrip.imageScaling = .scaleNone
        dragGrip.setAccessibilityLabel(L("拖动排序"))
        dragGrip.setAccessibilityIdentifier("deviceReorderHandle")
        dragGrip.contentTintColor = WorkbenchChrome.muted
        dragGrip.toolTip = L("拖动卡片调整顺序")
        dragGrip.isHidden = true
        dragGrip.widthAnchor.constraint(equalToConstant: 18).isActive = true
        header = NSStackView(views: [dragGrip, idx, tl, NSView(), actions])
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
            header.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            header.heightAnchor.constraint(equalToConstant: 32)
        ])
        displayView.layer?.masksToBounds = true
        displayView.layer?.addSublayer(rotatedScreen)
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

        digitizer?.prepare()
        if device != nil {
            simulatorFramebuffer.onFrame = { [weak self] surface in self?.presentPushedSimulatorFrame(surface) }
        }
        bezel.wantsLayer = true
        bezel.deviceStyle = android != nil ? .android : (foldable ? .duoCover : .iphone)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func openMini() { onMini?() }
    @objc private func focusDevice() { onFocus?() }
    private var shouldExpandFold: Bool { foldPose.map { $0 == "closed" } ?? (!foldable || panelIsCover) }
    @objc private func toggleFold() { invokeDeviceShortcut(shouldExpandFold ? "open" : "closed") }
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
            androidFrame = nil
            wiredFrame = nil
            if issueEditor == nil {
                rotatedScreen.contents = nil
                displayView.layer?.contents = nil
            }
        }
        window?.invalidateCursorRects(for: self)
    }

    func recordingChanged(_ active: Bool) {
        resources.image = WorkbenchChrome.icon(active ? "record.circle" : "ellipsis.circle")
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
        if isMini { onDisplayResize?() }
    }

    func beginGeometryAction() -> Bool {
        guard !geometryAction else { return false }
        geometryAction = true
        cancelContact()
        prioritizeGeometry()
        shortcuts.showGeometryPending(true)
        if supportsFolding { foldButton.isEnabled = false }
        return true
    }

    func endGeometryAction() {
        geometryAction = false
        shortcuts.showGeometryPending(false)
        if supportsFolding { foldButton.isEnabled = true }
    }

    private func prioritizeGeometry() {
        let now = ProcessInfo.processInfo.systemUptime
        fastPanelChecksUntil = now + 1.4
        fastFramesUntil = now + 1.4
        nextPanelCheck = 0
        nextFrame = 0
    }

    func updateFoldPose(_ pose: String?, angle: Double?) {
        foldPose = pose
        hingeAngle = angle
        let expands = shouldExpandFold
        let label = expands ? L("展开设备") : L("合上设备")
        foldButton.image = WorkbenchChrome.icon(expands ? "rectangle.portrait.on.rectangle.portrait" : "rectangle.split.2x1")
        foldButton.setAccessibilityLabel(label)
        foldButton.toolTip = angle.map { String(format: "%@ · %.0f°", label, $0) } ?? label
        foldButton.setAccessibilityValue(["closed": L("已合上"), "half-open": L("半开"), "open": L("已展开")][pose ?? ""])
    }

    func showPanel(_ panel: Panel, clearPreviewRotation: Bool = false, requestedTurns: Int? = nil) {
        let orientations = ["rot0": 0, "rot90": 1, "rot180": 2, "rot270": 3]
        guard let uuid = panel.uniqueId, UUID(uuidString: uuid) != nil, panel.nativeSize.count == 2, panel.nativeSize.allSatisfy({ $0 > 0 }),
              let turns = panel.currentOrientation.flatMap({ orientations[$0] }) else { return }
        let size = (panel.nativeSize[0], panel.nativeSize[1])
        let identity = uuid.uppercased()
        let changedPanel = identity != panelIdentity || size != panelSize
        let previousTurns = previewTurns
        let resetRotation = clearPreviewRotation || (foldable && changedPanel)
        let updatesPreview = requestedTurns != nil || (resetRotation && (manualTurns != 0 || requestedSimulatorTurns != nil))
        guard changedPanel || turns != panelTurns || updatesPreview else { return }
        cancelContact()
        activeDisplayID = panel.displayId
        panelIdentity = identity
        if foldable, changedPanel {
            digitizer?.displayUUID = identity
            digitizer?.prepare()
            awaitingPanelFrame = true
            panelIsCover = panel.primary ?? panelIsCover
            if panelIsCover { updateFoldPose("closed", angle: nil) }
            else if foldPose == nil || foldPose == "closed" { updateFoldPose(nil, angle: nil) }
        }
        panelSize = size
        panelTurns = turns
        if resetRotation || requestedTurns != nil {
            manualTurns = 0
            requestedSimulatorTurns = requestedTurns
        }
        if requestedSimulatorTurns == panelTurns { requestedSimulatorTurns = nil }
        if !awaitingPanelFrame, previewTurns != previousTurns, let contents = displayedScreenContents {
            applyScreenContents(contents as AnyObject, turns: previewTurns)
            animateCaseChange()
            if isMini { onDisplayResize?() }
        }
        refreshDisplay()
    }

    func refreshSimulatorOrientation(fallback turns: Int) {
        cancelContact()
        requestedSimulatorTurns = turns == panelTurns ? nil : turns
        manualTurns = 0
        if let contents = displayedScreenContents { applyScreenContents(contents as AnyObject, turns: previewTurns) }
        nextPanelCheck = 0
        refreshDisplay()
        animateCaseChange()
        if isMini { onDisplayResize?() }
    }

    static func readSimulatorPanel(_ id: String, foldable: Bool) throws -> Panel? {
        guard let helper = Bundle.main.url(forResource: "simgrid-fold", withExtension: nil) else { return nil }
        let data = try DeviceTools.run("xcrun", ["simctl", "spawn", id, helper.path, "panels"])
        let records = try JSONDecoder().decode(PanelTable.self, from: data).displays
        let active = records.filter { $0.backlightState == "activeOn" || $0.backlightState == "activeDimmed" }
        if active.count == 1 { return active.first }
        return !foldable && records.count == 1 ? records.first : nil
    }

    private func updateSimulatorPanel(_ now: TimeInterval) {
        guard device != nil, !panelPending, now >= nextPanelCheck else { return }
        nextPanelCheck = now + (now < fastPanelChecksUntil ? 0.16 : (foldable ? 0.85 : 3))
        panelPending = true
        let generation = displayGeneration
        DispatchQueue.global(qos: .utility).async {
            let panel = try? Self.readSimulatorPanel(self.udid, foldable: self.foldable)
            DispatchQueue.main.async {
                self.panelPending = false
                guard self.displayGeneration == generation else { return }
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
        curSurface = nil
        needsLayout = true
        nextFrame = 0
        lastPushedFrame = 0
    }

    func tick(preferFullRate: Bool = false, displayInterval: TimeInterval = 0) {
        guard !isPreviewHidden, issueEditor == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let wiredIPhone {
            updateWiredPreview(wiredIPhone, now: now)
            return
        }
        updateSimulatorPanel(now)
        if let android, let androidPreview {
            if let transition = androidTransition, now >= transition.deadline { androidTransition = nil }
            androidTouch?.prepare()
            if let video = androidPreview.update(now: now, nativeSize: androidSnapshotSize) {
                // Some encoders keep their original output dimensions on rotation.
                // For a framing-aware stream, the first frame matching the guest's new
                // viewport can be displayed while the snapshot request is still in flight.
                if androidPreview.deliversCompleteFrames, let viewport = androidViewport,
                   viewport.matchesPhysicalDisplay, let transition = androidTransition,
                   transition.turns == nil || transition.turns == viewport.rotation,
                   matchesAndroidAspect(video.width, video.height, viewport.size) {
                    applyAndroidDimensions(viewport.size)
                    androidTransition = nil
                }
                if matchesAndroidAspect(video.width, video.height, androidSnapshotSize) {
                    androidFrame = video
                    lastAndroidVideoFrame = now
                    applyScreenContents(video.surface)
                }
            }
            guard now >= nextFrame, !framePending else { return }
            let live = androidPreview.isLive && androidFrame != nil
            let previousSnapshot = androidSnapshotSize
            let interacting = press != nil || pendingAndroidTouches > 0 || now < fastFramesUntil
            // A static screen may not emit anything until the user acts. Give
            // framed video time to respond before requesting an expensive PNG.
            let videoDelayed = interacting && (androidPreview.deliversCompleteFrames
                ? now - lastAndroidInteraction > 0.20 && lastAndroidVideoFrame < lastAndroidInteraction
                : now - lastAndroidVideoFrame > 0.12)
            let checkGeometry = now >= nextAndroidGeometryCheck
            if live, !videoDelayed, !checkGeometry { return }
            if checkGeometry { nextAndroidGeometryCheck = now + (androidTransition == nil ? 1.25 : 0.09) }
            nextFrame = now + (interacting ? 0.08 : 0.25)
            framePending = true
            let generation = displayGeneration
            let transition = androidTransition
            let readCorners = checkGeometry && !androidCornersKnown
            frames.async { [weak self] in
                let viewport = checkGeometry ? (try? android.viewport()) : nil
                let size = viewport?.size ?? previousSnapshot
                let shortSide = min(size.width, size.height)
                let corner = readCorners && shortSide > 0 ? (try? android.displayCornerFraction(shortSide: shortSide)) : nil
                let waitingForOrientation = checkGeometry && transition?.turns != nil &&
                    viewport?.rotation != nil && viewport?.rotation != transition?.turns
                if waitingForOrientation ||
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
                let result = Result { try android.capture() }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.framePending = false
                    guard self.issueEditor == nil, self.displayGeneration == generation else { return }
                    self.updateAndroidCorners(corner)
                    self.updateAndroidViewport(viewport)
                    switch result {
                    case let .success(image):
                        let size = CGSize(width: image.width, height: image.height)
                        if let transition = self.androidTransition, let viewport = self.androidViewport {
                            guard transition.turns == nil || transition.turns == viewport.rotation else { return }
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
                        if !androidPreview.isLive {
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

    private func presentPushedSimulatorFrame(_ surface: IOSurface) {
        guard simulatorVisible, !isPreviewHidden, window != nil, issueEditor == nil else { return }
        guard !foldable || (IOSurfaceGetWidth(surface) == Int(panelSize.0) &&
                            IOSurfaceGetHeight(surface) == Int(panelSize.1)) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lastPushedFrame = now
        let foreground = awaitingPanelFrame || preferFullRate || press != nil || now < fastFramesUntil
        guard foreground || now - lastSimulatorPresentation >= 0.030 else { return }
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
            needsLayout = true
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

    func refreshAndroidOrientation(expect turns: Int? = nil) {
        cancelContact()
        androidTransition = (turns, ProcessInfo.processInfo.systemUptime + 2)
        nextAndroidGeometryCheck = 0
        prioritizeGeometry()
        refreshDisplay()
    }

    func pausePreviews(now: TimeInterval, immediately: Bool = false) {
        androidPreview?.hide(now: now, immediately: immediately)
        wiredPreview?.hide(now: now, immediately: immediately)
        if simulatorVisible {
            simulatorVisible = false
            lastPushedFrame = 0
            if device != nil {
                let reader = simulatorFramebuffer
                frames.async { reader.suspend() }
            }
        }
    }

    private func updateWiredPreview(_ phone: WiredIPhone, now: TimeInterval) {
        if let video = wiredPreview?.update(now: now) {
            if let pixels = video.frame, let surface = CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue() {
                wiredStatus.isHidden = true
                lastWiredVideoFrame = now
                setDimensions(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
                applyScreenContents(surface)
                wiredFrame = pixels
            }
            if video.live { return }
        }
        guard now >= nextFrame, !framePending else { return }
        nextFrame = now + 1
        framePending = true
        let generation = displayGeneration
        frames.async { [weak self] in
            let result = Result { try phone.capture() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.framePending = false
                guard self.issueEditor == nil, self.displayGeneration == generation, self.lastWiredVideoFrame <= now else { return }
                switch result {
                case let .success(image):
                    self.wiredStatus.isHidden = true
                    self.setDimensions(width: image.width, height: image.height)
                    self.applyScreenContents(image)
                case let .failure(error):
                    self.nextFrame = ProcessInfo.processInfo.systemUptime + 3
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
        displayView.toolTip = nil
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
        if !hasFixedCardAspect {
            hasFixedCardAspect = true
            cardAspect = min(surfW, surfH) / max(surfW, surfH)
            onDisplayResize?()
        } else if isMini { onDisplayResize?() }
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
        guard wiredIPhone == nil, !isAnnotatingIssue else { return }
        do {
            if gestureLease == nil { gestureLease = try debuggerLease ?? DeviceTools.Lease(inventoryKey) }
        } catch {
            NSSound.beep()
            return
        }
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
        switch previewTurns {
        case 1: return CGPoint(x: y, y: 1 - x)
        case 2: return CGPoint(x: 1 - x, y: 1 - y)
        case 3: return CGPoint(x: 1 - y, y: x)
        default: return CGPoint(x: x, y: y)
        }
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
        let dockWidth = min(shortcuts.preferredWidth, max(1, bounds.width - 10))
        let bottomSpace = isMini ? 4 : DeviceCanvasLayout.dockBottomInset
        shortcuts.frame = NSRect(x: (bounds.width - dockWidth) / 2, y: bottomSpace,
                                 width: dockWidth, height: DeviceShortcuts.height)
        let ratio = previewAspect
        let turns = presentedTurns
        let hardwareTurns = android != nil
            ? androidViewport?.rotation ?? (ratio > 1 ? 1 : 0)
            : wiredIPhone != nil ? (ratio > 1 ? 1 : 0) : turns
        let inset = isMini ? 0 : DeviceCanvasLayout.sideInset
        let topSpace = isMini ? 4 : DeviceCanvasLayout.previewTopInset
        let deviceHeight = max(1, bounds.height - topSpace - bottomSpace - DeviceShortcuts.reservedHeight)
        let available = CGSize(width: max(1, bounds.width - 2 * inset), height: deviceHeight)
        let shell = bezel.fittedSize(in: available, aspect: ratio, turns: hardwareTurns)
        let verticalSpace = max(0, deviceHeight - shell.height)
        bezel.frame = NSRect(x: (bounds.width - shell.width) / 2,
                             y: bottomSpace + DeviceShortcuts.reservedHeight + verticalSpace / 2,
                             width: shell.width, height: shell.height)
        bezel.layoutGlass(displayView, aspect: ratio, turns: hardwareTurns)
        let screen = displayView.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if cardSurface.frame != bounds { cardSurface.frame = bounds }
        previewBlackout.frame = displayView.bounds
        if device != nil {
            rotatedScreen.position = CGPoint(x: screen.midX, y: screen.midY)
            rotatedScreen.bounds = CGRect(origin: .zero, size: turns % 2 != 0
                                          ? CGSize(width: screen.height, height: screen.width) : screen.size)
            rotatedScreen.setAffineTransform(CGAffineTransform(rotationAngle: -CGFloat(turns) * .pi / 2))
        }
        CATransaction.commit()
        updateIssuePin()
        shortcuts.placeAgentActions()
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
        if type == IOSurfaceGetTypeID() {
            let source = CIImage(ioSurface: contents as! IOSurface).oriented(forExifOrientation: [1, 6, 3, 8][displayedFrameTurns])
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
        editor.onSave = { [weak editor] note in
            editor?.saving()
            DispatchQueue.global(qos: .userInitiated).async {
                let saved = (try? draft.save(note: note, device: target, name: name)) != nil
                DispatchQueue.main.async { [weak editor] in
                    if saved {
                        IssueInbox.shared.refreshIfVisible()
                        editor?.close()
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

    override func mouseDown(with e: NSEvent) {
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
        if isAnnotatingIssue {
            openIssueEditor(at: location)
            return
        }
        let start = bottomEdge ? CGPoint(x: location.x, y: displayView.bounds.minY + 0.5) : location
        guard wiredIPhone == nil, !geometryAction, !awaitingPanelFrame,
              (androidTransition?.deadline ?? 0) <= ProcessInfo.processInfo.systemUptime,
              let point = fraction(at: start) else { return }
        keyboardAnchor = location
        window?.makeFirstResponder(self)
        lastLocation = point
        do {
            if gestureLease == nil { gestureLease = try debuggerLease ?? DeviceTools.Lease(android == nil ? udid.uppercased() : "android:" + udid) }
        } catch { presentError(error); return }
        if foldable && !readyForTouch {
            gestureLease = nil
            NSSound.beep()
            return
        }
        let canSendDirectly = pendingFallbackGestures == 0 && !keyboardInFlight && keyboardQueue.isEmpty
        let edge: SGTouchEdge = bottomEdge ? [SGTouchEdge.bottom, .right, .top, .left][previewTurns] : .none
        directContact = canSendDirectly && digitizer?.begin(at: point, edge: edge) == true
        let fullDisplay = androidViewport?.rotation == 0 && androidViewport?.matchesPhysicalDisplay == true &&
            androidViewport?.size == androidSnapshotSize
        androidContact = canSendDirectly &&
            androidTouch?.begin(at: point, pixels: CGSize(width: surfW, height: surfH), naturalOrientation: fullDisplay) == true
        extendInteractivePreview()
        nextFrame = 0
        showContact(e)
        press = (point, e.timestamp, e.locationInWindow, bottomEdge)
        edgeLastMoveAt = e.timestamp
        dragged = false
        if directContact { tick() }
    }

    override func mouseDragged(with e: NSEvent) {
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
        showContact(e)
        if hypot(e.locationInWindow.x - press.windowPoint.x,
                 e.locationInWindow.y - press.windowPoint.y) > 3 { dragged = true }
    }

    override func mouseUp(with e: NSEvent) {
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
        defer { press = nil; showContact(nil); releaseGestureLeaseWhenIdle() }
        guard let press else { return }
        let end = fraction(e) ?? lastLocation
        let moved = CGPoint(x: e.locationInWindow.x - press.windowPoint.x, y: e.locationInWindow.y - press.windowPoint.y)
        let edgeButton = press.bottomEdge && dragged && moved.y >= displayView.bounds.height * 0.18 &&
            moved.y > abs(moved.x) ? (e.timestamp - edgeLastMoveAt >= 0.22 ? "recents" : "home") : nil
        if let edgeButton {
            workflowCapture.button(edgeButton)
        } else if workflowCapture.active {
            workflowCapture.touch(from: press.point, to: end, duration: e.timestamp - press.time, dragged: dragged)
        }
        extendInteractivePreview()
        if directContact {
            digitizer?.end(at: end)
            refreshWorkflowSnapshot()
            directContact = false
            return
        }
        let duration = min(5, max(0.05, e.timestamp - press.time))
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
        if pendingFallbackGestures == 0 && pendingAndroidTouches == 0 && pendingHomePresses == 0 && press == nil &&
            !keyboardInFlight && keyboardQueue.isEmpty { gestureLease = nil }
    }

    override func viewDidHide() {
        super.viewDidHide()
        cancelContact()
        shortcuts.hideAgentActions()
        if isAnnotatingIssue { toggleIssueAnnotation() }
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            pausePreviews(now: ProcessInfo.processInfo.systemUptime, immediately: true)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            cancelContact()
            shortcuts.hideAgentActions()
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
    private var revealManagedAndroid = false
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
        for tile in tiles { tile.refreshChromeColors() }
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
        dashboardButton.toolTip = L("打开本机运行历史和设备控制台")
        let agent = WorkbenchButton(symbol: "sparkles", label: L("开发 Agent"), target: self, action: #selector(openAgentPanel))
        let issues = WorkbenchButton(symbol: "list.bullet.rectangle", label: L("问题清单"), target: self, action: #selector(openIssueInbox))
        issues.toolTip = L("查看所有设备的问题标注")
        let appearance = AppAppearance.shared.toolbarButton()
        let identity = NSStackView(views: [title, summary])
        identity.orientation = .vertical
        identity.alignment = .leading
        identity.spacing = 3
        let devices = WorkbenchChrome.group([chooser, launch])
        let captureTools = WorkbenchChrome.group([captureButton, databaseButton, dashboardButton])
        let utilities = WorkbenchChrome.group([agent, issues, appearance, reload])
        for control in [chooser, launch, captureButton, databaseButton, dashboardButton, agent, issues, appearance, reload] as [NSView] {
            control.heightAnchor.constraint(equalToConstant: 32).isActive = true
        }
        for control in [agent, issues, reload] { control.widthAnchor.constraint(equalToConstant: 34).isActive = true }
        appearance.widthAnchor.constraint(equalToConstant: 42).isActive = true
        launch.widthAnchor.constraint(greaterThanOrEqualToConstant: 94).isActive = true
        NSLayoutConstraint.activate([captureButtonWidth, databaseButtonWidth, dashboardButtonWidth])
        toolbar = NSStackView(views: [identity, devices, captureTools, utilities, NSView()])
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
        chooser.widthAnchor.constraint(equalToConstant: 132).isActive = true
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
        if capturePane == nil && CommandLine.arguments.contains("--resume-network-capture") {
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
    @objc private func openIssueInbox() { IssueInbox.shared.show() }

    @objc private func toggleCapture() {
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

    @objc private func toggleDatabase() {
        if databasePane?.isHidden == false { hideDatabase() }
        else { showDatabase(device: selected) }
    }

    private func showDatabase(device: String?) {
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
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try AndroidDevice.connected() }
            let wired = Result { try WiredIPhone.connected() }
            let bootable = Result {
                guard self.supportsIOS else { throw DeviceTools.failure(L("安装 Xcode 后可启动 iOS 模拟器。")) }
                let data = try DeviceTools.run("xcrun", ["simctl", "list", "--json"])
                return try JSONDecoder().decode(Catalog.self, from: data)
            }
            let androidCatalog = reloadAndroidAVDs ? Result { try AndroidDevice.installedAVDs() } : nil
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
                self.showDevices(android: android, wiredIPhones: wiredIPhones)
                if self.revealManagedAndroid,
                   let tile = self.tiles.first(where: { $0.android?.name == ManagedAndroid.avdName }) {
                    self.revealManagedAndroid = false
                    self.focus(tile.inventoryKey)
                }
                if case .failure(let error) = result { self.summary.toolTip = error.localizedDescription }
                else { self.summary.toolTip = nil }
            }
        }
    }

    private func showDevices(android: [AndroidDevice], wiredIPhones: [WiredIPhone]) {
        let records = (supportsIOS ? SGFetchBooted() as? [[String: Any]] : nil) ?? []
        let old = Dictionary(uniqueKeysWithValues: tiles.map { ($0.inventoryKey, $0) })
        let managedName = ManagedAndroid.avdName
        let androidRecords: [[String: Any]] = android.map { device in
            let title = device.name == managedName ? ManagedAndroid.title : device.name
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
                               foldable: record["foldable"] as? Bool ?? false)
            tile.isMini = savedWorkspace != nil && selected == key
            tile.setPreviewHidden(hiddenPreviews.contains(key))
            tile.onPreviewVisibilityChange = { [weak self] hidden in
                guard let self else { return }
                if hidden { self.hiddenPreviews.insert(key) } else { self.hiddenPreviews.remove(key) }
                self.preferences.set(self.hiddenPreviews.sorted(), forKey: Self.hiddenPreference)
            }
            tile.onDisplayResize = { [weak self, weak tile] in
                guard let self, let tile else { return }
                self.needsLayout = true
                if tile.isMini { self.fitMini(tile) }
            }
            tile.onRefresh = { [weak self] in self?.refreshDevices() }
            tile.onFocus = { [weak self] in self?.focus(self?.selected == key ? nil : key) }
            tile.onDatabase = { [weak self] in self?.showDatabase(device: key) }
            tile.onMini = { [weak self] in self?.enterMini(key) }
            document.addSubview(tile)
            return tile
        }
        for tile in old.values where !tiles.contains(where: { $0 === tile }) { tile.removeFromSuperview() }
        rebuildChooser()
        databasePane?.setDevices(databaseDevices)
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
        let narrow = bounds.width < 840
        let captureWidth: CGFloat = narrow ? 34 : 72
        if captureButtonWidth.constant != captureWidth {
            captureButtonWidth.constant = captureWidth
            databaseButtonWidth.constant = narrow ? 34 : 85
            dashboardButtonWidth.constant = narrow ? 34 : dashboardTitleWidth
            for button in [captureButton, databaseButton, dashboardButton] {
                button.imagePosition = narrow ? .imageOnly : .imageLeading
            }
        }
        toolbarBackground.frame = NSRect(x: 0, y: 0, width: bounds.width, height: header)
        toolbarDivider.frame = NSRect(x: 0, y: header - 1, width: bounds.width, height: 1)
        toolbar.frame = NSRect(x: 16, y: 10, width: max(1, bounds.width - 32), height: 42)
        let paneVisible = capturePane?.isHidden == false || databasePane?.isHidden == false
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
        if selected != nil, let tile = visible.first {
            let frame = NSRect(x: gap, y: gap, width: width, height: max(180, viewport.height - 2 * gap))
            if tile.frame != frame { tile.frame = frame; tile.needsLayout = true }
        } else {
            for (tile, frame) in zip(visible, canvas.frames) where tile.frame != frame {
                tile.frame = frame
                tile.needsLayout = true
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
        let managedName = ManagedAndroid.avdName
        let installedAndroid = Set(androidAVDs).subtracting([managedName])
        let managedDevice = tiles.first { $0.android?.name == managedName }
        let activeAVDs = Dictionary(tiles.compactMap { tile -> (String, String)? in
            guard let device = tile.android, device.supportsResourceTuning, device.name != managedName else { return nil }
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
        if let managedDevice {
            let item = androidMenu.addItem(withTitle: ManagedAndroid.title + L(" · 运行中"),
                                           action: #selector(launchSelection(_:)), keyEquivalent: "")
            item.target = self
            item.image = WorkbenchChrome.icon("iphone")
            item.representedObject = (LaunchTarget.runningAndroid(managedDevice.inventoryKey), false)
        } else {
            let status = ManagedAndroid.needsDownload ? L(" · 首次下载…") : L(" · 启动")
            let item = androidMenu.addItem(withTitle: ManagedAndroid.title + status,
                                           action: #selector(startManagedAndroid), keyEquivalent: "")
            item.target = self
            item.image = WorkbenchChrome.icon(ManagedAndroid.needsDownload ? "arrow.down.to.line" : "iphone")
            item.toolTip = L("首次使用时准备 Android 运行环境，启动后在工作台内显示画面。")
        }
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

    @objc func startManagedAndroid() {
        guard launch.isEnabled, !managedAndroidPrompt else { return }
        guard ManagedAndroid.needsApproval else { bootManagedAndroid(); return }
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
                self.bootManagedAndroid()
            } catch { self.presentError(error) }
        }
    }

    func showManagedAndroid() {
        revealManagedAndroid = true
        refreshDevices()
    }

    private func bootManagedAndroid() {
        startDevice(L("正在准备 Android 16…"), completion: { [weak self] in
            self?.revealManagedAndroid = true
        }) { [weak self] in
            _ = try ManagedAndroid.start { message in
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
    private var pendingAndroidRequest: String?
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
        window.title = "DeviceLoomAI"
        window.minSize = NSSize(width: 680, height: 400)
        window.setFrameAutosaveName("SimGrid Workspace")
        window.contentView = Workspace(frame: window.contentLayoutRect, preferences: .standard, supportsIOS: supportsIOS)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let request = pendingAndroidRequest { openManagedAndroid(request) }
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { $0.scheme == "deviceloomai" && $0.host == "android" &&
            ["/setup", "/show"].contains($0.path) && $0.query == nil }) else { return }
        openManagedAndroid(url.path)
    }
    private func openManagedAndroid(_ request: String) {
        guard let workspace = window?.contentView as? Workspace else { pendingAndroidRequest = request; return }
        pendingAndroidRequest = nil
        window.makeKeyAndOrderFront(nil)
        if request == "/setup" { workspace.startManagedAndroid() }
        else { workspace.showManagedAndroid() }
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
                let response: [String: String]
                if ManagedAndroid.needsDownload {
                    response = ["status": ManagedAndroid.needsApproval ? "approval_required" : "download_required"]
                } else {
                    let device = try ManagedAndroid.start()
                    response = ["status": "ready", "device": "android:" + device.serial, "name": ManagedAndroid.title]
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
