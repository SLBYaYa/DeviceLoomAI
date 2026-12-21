import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PerformancePanel: NSView {
    let monitor = PerformanceMonitor()

    override init(frame: NSRect) {
        super.init(frame: frame)
        let host = NSHostingView(rootView: PerformanceSidebar(monitor: monitor))
        host.sizingOptions = []
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { monitor.stop() }
        super.viewWillMove(toWindow: newWindow)
    }
}

private struct PerformanceSidebar: View {
    @ObservedObject var monitor: PerformanceMonitor
    @State private var duration = 60
    @State private var section = 0
    @State private var copyTicket: UUID?
    @State private var cursor: Double?
    @State private var confirmingReset = false
    @State private var pendingApp: PerformanceApp?

    private func export(_ type: UTType) {
        let report = PerformanceReport(monitor.tracks)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = "DeviceLoomAI-Performance." + (type == .html ? "html" : "json")
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = type == .html ? Data(report.html().utf8) : try report.json()
                    try data.write(to: url, options: .atomic)
                } catch { DispatchQueue.main.async { NSApp.presentError(error) } }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if monitor.tracks.isEmpty {
                        Label(L("启动一台模拟器，或连接设备后刷新。"), systemImage: "iphone")
                            .foregroundStyle(.secondary).padding(.top, 24)
                    } else {
                        deviceList
                        if let track = monitor.selected {
                            if track.device.kind == .iphone {
                                Label(L("iPhone 真机暂不支持实时采样。可用 Instruments 分析有调试权限的应用。"),
                                      systemImage: "info.circle").foregroundStyle(.secondary)
                            } else {
                                applicationRow(track)
                                if let message = track.message {
                                    Label(message, systemImage: "info.circle").foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                Picker("", selection: $section) {
                                    Text(L("实时")).tag(0)
                                    Text(L("诊断") + (track.diagnostics.allFindings.isEmpty ? "" : " · \(track.diagnostics.allFindings.count)")).tag(1)
                                    Text(L("启动与媒体")).tag(2)
                                }.pickerStyle(.segmented).labelsHidden()
                                if section == 1 { insights(track) }
                                else if section == 2 { startup(track) }
                                else if !track.samples.isEmpty { graphs(track) }
                                else if track.message == nil && !monitor.paused {
                                    ProgressView(L("正在读取应用进程…")).controlSize(.small).frame(maxWidth: .infinity).padding(.top, 32)
                                }
                            }
                        }
                    }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial)
        .alert(L("清空所有设备的性能记录？"), isPresented: $confirmingReset) {
            Button(L("取消"), role: .cancel) {}
            Button(L("清空"), role: .destructive) { cursor = nil; monitor.reset() }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L("性能监控")).font(.system(size: 18, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                HStack(spacing: 5) {
                    let live = monitor.tracks.contains { $0.latest != nil } && !monitor.paused
                    Circle().fill(live ? Color.green : Color.secondary).frame(width: 6, height: 6)
                    Text(monitor.paused ? L("已暂停") : live ? L("实时采样") : L("等待数据"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 1) {
                tool(monitor.paused ? "play.fill" : "pause.fill", monitor.paused ? L("继续监控") : L("暂停监控")) {
                    cursor = nil
                    if monitor.paused { monitor.start() } else { monitor.stop() }
                }
                tool("flag", L("标记当前时刻")) { monitor.mark() }
                    .disabled(monitor.paused || !monitor.tracks.contains { $0.latest != nil })
                Menu {
                    Button(L("导出 HTML 报告…")) { export(.html) }.disabled(!monitor.hasData)
                    Button(L("导出 JSON 数据…")) { export(.json) }.disabled(!monitor.hasData)
                    Divider()
                    Toggle(L("设备旁显示性能"), isOn: $monitor.showOnDevices)
                    Divider()
                    Button(L("清空记录…")) { confirmingReset = true }.disabled(!monitor.hasData)
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 28, height: 26)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(L("导出与设置"))
                Divider().frame(height: 15)
                tool("xmark", L("关闭性能监控")) { monitor.onClose?() }
            }.padding(3).background(.thinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.primary.opacity(0.1)))
        }
    }

    private func tool(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 13, weight: .medium))
                .frame(width: 28, height: 26).contentShape(Rectangle())
        }.buttonStyle(.plain).help(title).accessibilityLabel(title)
    }

    private var deviceList: some View {
        VStack(spacing: 2) {
            ForEach(monitor.tracks) { track in
                let selected = monitor.selection == track.id
                Button {
                    cursor = nil
                    monitor.selection = track.id
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: track.device.kind == .android ? "smartphone" : "iphone")
                            .font(.system(size: 17)).foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.device.name).font(.system(size: 12, weight: .semibold))
                            Text(track.app?.name ?? (track.device.kind == .iphone ? L("真机") : "—"))
                                .font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                        }.lineLimit(1)
                        Spacer(minLength: 0)
                        if !track.online { Text(L("已断开")).foregroundStyle(.secondary) }
                        else if let sample = track.latest {
                            Text(sample.cpuPercent.map { String(format: "%.1f%%", $0) } ?? "—")
                                .foregroundStyle(Color.blue).frame(minWidth: 46, alignment: .trailing)
                            Text("\(Int(sample.rssMiB.rounded())) MiB")
                                .frame(minWidth: 60, alignment: .trailing)
                        }
                    }
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .padding(.horizontal, 10).frame(height: 45).contentShape(Rectangle())
                    .background(selected ? Color.accentColor.opacity(0.13) : .clear,
                                in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain).help(track.device.name + " · " + track.device.id)
            }
        }.padding(4).performanceSurface()
    }

    private func appOption(_ app: PerformanceApp, on track: PerformanceTrack) -> some View {
        Button {
            guard app.id != track.app?.id else { return }
            if track.samples.isEmpty { monitor.choose(app, on: track.id) }
            else { pendingApp = app }
        } label: {
            if track.app?.id == app.id { Label(app.title, systemImage: "checkmark") }
            else { Text(app.title) }
        }
    }

    private func applicationRow(_ track: PerformanceTrack) -> some View {
        HStack(spacing: 5) {
            Menu {
                ForEach(track.apps.filter { !$0.system || $0.id == track.app?.id }) { app in
                    appOption(app, on: track)
                }
                let system = track.apps.filter { $0.system && $0.id != track.app?.id }
                if !system.isEmpty {
                    Menu(L("系统应用")) {
                        ForEach(system) { app in appOption(app, on: track) }
                    }
                }
            } label: {
                Text(track.app?.title ?? L("选择运行中的应用")).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityLabel(L("选择运行中的应用"))
            .disabled(track.apps.isEmpty || !track.online || monitor.paused)
            .alert(L("切换应用将清空这台设备的性能记录"), isPresented: Binding(
                get: { pendingApp != nil }, set: { if !$0 { pendingApp = nil } }
            ), presenting: pendingApp) { app in
                Button(L("取消"), role: .cancel) {}
                Button(L("切换应用")) { cursor = nil; monitor.choose(app, on: track.id) }
            }
            if let sample = track.latest {
                Text("PID " + String(sample.pid)).font(.caption).monospacedDigit()
                    .foregroundStyle(.secondary).fixedSize()
            }
            tool("arrow.clockwise", L("刷新应用列表")) { monitor.refresh() }.disabled(monitor.paused)
        }
    }

    private func metricCard(_ title: String, _ icon: String, rows: [PerformanceMetric], hint: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: icon).font(.headline)
            if !rows.isEmpty {
                Divider()
                LazyVGrid(columns: [.init(.adaptive(minimum: 124), spacing: 8, alignment: .leading)],
                          alignment: .leading, spacing: 12) {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.name).font(.caption).foregroundStyle(.secondary)
                            Text(row.value).font(.system(size: 15, weight: .medium, design: .rounded))
                                .lineLimit(1).minimumScaleFactor(0.75).monospacedDigit()
                        }
                    }
                }
            }
            if let hint { Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(13).performanceSurface()
    }

    @ViewBuilder
    private func insights(_ track: PerformanceTrack) -> some View {
        let d = track.diagnostics
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { monitor.analyze() } label: {
                    Label(L("AI 分析"), systemImage: "sparkles")
                }.buttonStyle(.borderedProminent).disabled(d.analyzing || track.samples.isEmpty)
                Button {
                    let board = NSPasteboard.general
                    board.clearContents()
                    board.setString(PerformanceAnalysis.prompt(track), forType: .string)
                    let ticket = UUID()
                    copyTicket = ticket
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if copyTicket == ticket { copyTicket = nil }
                    }
                } label: {
                    Image(systemName: copyTicket == nil ? "doc.on.doc" : "checkmark")
                }.help(L("复制脱敏分析提示词")).accessibilityLabel(L("复制脱敏分析提示词")).disabled(track.samples.isEmpty)
                if d.analyzing { ProgressView().controlSize(.small) }
                Spacer()
                if let time = d.assessedAt {
                    Text(time.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Text(d.assessment ?? L("仅在本机分析指标和诊断结果。系统模型不可用时自动生成规则摘要。"))
                .textSelection(.enabled).font(.callout).fixedSize(horizontal: false, vertical: true)
        }.padding(13).performanceSurface()
        if d.allFindings.isEmpty {
            Label(L("暂未触发诊断规则。建议重复同一操作，再观察内存与 CPU 是否回落。"), systemImage: "waveform.path.ecg")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        ForEach(d.allFindings) { finding in
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    Text(finding.title).fontWeight(.semibold)
                    Spacer()
                    Text(finding.time.formatted(date: .omitted, time: .standard)).font(.caption).monospacedDigit()
                }
                Text(finding.evidence).monospacedDigit().textSelection(.enabled)
                Text(finding.suggestion).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.font(.callout).padding(12).performanceSurface()
        }
        if !track.deviceMetrics.isEmpty {
            metricCard(L("资源与绘制"), "cpu", rows: track.deviceMetrics, hint: L("仅显示可读取的指标。温度和功率为真机电池读数。"))
        }
        metricCard(L("设备抓包"), "network", rows: track.networkMetrics, hint: track.networkMetrics.isEmpty
                   ? L("先开启抓包，再返回性能面板。仅分析采样期间的设备请求。")
                   : L("包含整台设备的请求。仅统计已知正文大小，最多保留 600 条。"))
    }

    @ViewBuilder
    private func startup(_ track: PerformanceTrack) -> some View {
        let d = track.diagnostics
        HStack {
            Button { monitor.measureLaunch() } label: {
                Label(L("打开并测量"), systemImage: "stopwatch")
            }.disabled(monitor.paused || track.app == nil || !track.online || d.launching)
            if d.launching { ProgressView().controlSize(.small) }
            Spacer()
        }
        Text(track.device.kind == .android
             ? L("启动所选应用并读取系统耗时。测冷启动前请先退出应用。")
             : L("仅测量 simctl 启动命令耗时。首屏及可交互耗时需接入 Debug 事件。"))
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if let error = d.launchError { Text(error).font(.callout).foregroundStyle(.orange) }
        if !track.launchMetrics.isEmpty {
            metricCard(L("最近启动"), "timer", rows: track.launchMetrics, hint: L("峰值和设备请求取启动起 10 秒内已采集的数据。"))
        }
        metricCard(L("应用事件"), "play.rectangle", rows: track.mediaMetrics,
                   hint: track.mediaMetrics.isEmpty ? L("等待应用写入 DeviceLoomPerf.jsonl。接入示例见项目的性能监控文档。") : nil)
        DisclosureGroup(L("如何接入应用事件")) {
            VStack(alignment: .leading, spacing: 6) {
                Text(track.device.kind == .android ? "files/DeviceLoomPerf.jsonl" : "Documents/DeviceLoomPerf.jsonl")
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Text(L("在 Debug 应用中每行追加一个事件。time 使用 Unix 秒，耗时使用毫秒。"))
                Text(#"{"event":"videoFirstFrame","time":1760000000,"value":425}"#)
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Text(L("示例和完整事件列表见项目 examples/performance 目录。"))
            }.font(.callout).padding(.top, 6).fixedSize(horizontal: false, vertical: true)
        }
        if !d.signals.isEmpty {
            Text(L("事件记录")).font(.headline)
            ForEach(d.signals.suffix(30).reversed()) { signal in
                HStack {
                    Text(signal.time.formatted(date: .omitted, time: .standard)).foregroundStyle(.secondary)
                    Text(signal.label)
                    Spacer()
                    Text(signal.formatted).fontWeight(.medium)
                }.monospacedDigit().font(.callout).help(signal.source)
            }
        }
    }

    private func graphs(_ track: PerformanceTrack) -> some View {
        let end = track.samples.last!.time
        let first = track.samples.first?.time ?? end
        let span = min(Double(duration), max(10, end.timeIntervalSince(first)))
        let start = end.addingTimeInterval(-span)
        let samples = track.samples.filter { $0.time >= start }
        let hover = cursor.flatMap { samples.nearest(to: start.addingTimeInterval(span * $0))?.time }
        let points = track.events.filter { $0.time >= start && $0.time <= end && $0.marker }.map(\.time)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                let format = Date.FormatStyle().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)
                Text(hover.map { $0.formatted(format) } ?? (start.formatted(format) + " – " + end.formatted(format)))
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Spacer()
                Picker(L("时间范围"), selection: $duration) {
                    Text("30s").tag(30)
                    Text("1m").tag(60)
                    Text("5m").tag(300)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 140)
            }
            PerformanceGraph(name: "CPU", unit: "%", color: .blue, values: samples, key: \.cpuPercent,
                             start: start, end: end, markers: points, hover: hover, cursor: $cursor)
            PerformanceGraph(name: L("常驻内存"), unit: "MiB", color: .teal, values: samples, key: \.optionalRSS,
                             start: start, end: end, markers: points, hover: hover, cursor: $cursor)
            if track.device.kind == .android {
                PerformanceGraph(name: L("界面绘制"), unit: "FPS", color: .orange, values: samples, key: \.hwuiFPS,
                                 start: start, end: end, markers: points, hover: hover, cursor: $cursor)
                HStack {
                    Text("HWUI").fontWeight(.semibold)
                    Spacer()
                    let sample = samples.nearest(to: hover)
                    Text("P95 " + (sample?.p95FrameMS.map { String(format: "%.1f ms", $0) } ?? "—"))
                    Text(L("超时帧") + " " + (sample?.missedDeadlines.map(String.init) ?? "—"))
                }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
            } else {
                PerformanceGraph(name: L("线程"), unit: "", color: .purple, values: samples, key: \.threadValue,
                                 start: start, end: end, markers: points, hover: hover, cursor: $cursor)
            }
            Text(track.device.kind == .android
                 ? L("CPU 以单核为 100%。HWUI 仅统计新绘制的界面帧，静止或无数据时显示 —。")
                 : L("CPU 以单核为 100%。模拟器使用 Mac 资源，实际性能请以真机为准。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Text(L("事件记录")).font(.headline)
                Spacer()
                Text(L("\(track.samples.count) 个样本")).foregroundStyle(.secondary).font(.caption)
            }
            if track.events.isEmpty {
                Text(L("点击旗帜，在所有采样设备上标记当前操作。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(track.events.reversed()) { event in
                HStack(spacing: 8) {
                    Text(event.time.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundStyle(.secondary)
                    Image(systemName: event.marker ? "flag.fill" : "waveform.path.ecg")
                        .foregroundStyle(event.marker ? Color.accentColor : Color.orange)
                    Text(event.text)
                }.font(.system(size: 12))
            }
        }.padding(.bottom, 36)
    }
}

private extension View {
    func performanceSurface() -> some View {
        let outline = RoundedRectangle(cornerRadius: 13, style: .continuous)
        return background(.thinMaterial, in: outline).overlay(outline.stroke(.primary.opacity(0.09)))
    }
}

private extension PerformanceSample {
    var optionalRSS: Double? { rssMiB }
    var threadValue: Double? { threads.map(Double.init) }
}

private extension Array where Element == PerformanceSample {
    func nearest(to date: Date?) -> PerformanceSample? {
        guard let date else { return last }
        let sample = self.min { abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date)) }
        guard let sample, abs(sample.time.timeIntervalSince(date)) < 1.5 else { return nil }
        return sample
    }
}

private struct PerformanceGraph: View {
    let name: String
    let unit: String
    let color: Color
    let values: [PerformanceSample]
    let key: KeyPath<PerformanceSample, Double?>
    let start, end: Date
    let markers: [Date]
    let hover: Date?
    @Binding var cursor: Double?

    private func display(_ number: Double?) -> String {
        guard let number else { return "—" }
        return String(format: unit.isEmpty ? "%.0f" : "%.1f", number)
    }

    var body: some View {
        let series = values.compactMap { $0[keyPath: key] }
        let peak = series.max()
        let current = values.nearest(to: hover)?[keyPath: key]
        let span = end.timeIntervalSince(start)
        VStack(spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                ViewThatFits(in: .horizontal) {
                    Text(name).fixedSize()
                    Text(unit == "MiB" ? "RSS" : unit == "FPS" ? "HWUI" : name)
                }.font(.system(size: 12, weight: .medium))
                Text(display(current)).font(.system(size: 19, weight: .semibold, design: .rounded)).fixedSize()
                Text(unit).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    Text(L("最低") + " " + display(series.min()) + "    " + L("峰值") + " " + display(peak))
                    Text(L("峰值") + " " + display(peak))
                }.font(.caption).foregroundStyle(.secondary).layoutPriority(-1)
            }.monospacedDigit().lineLimit(1)
            Canvas { context, size in
                let bottom = size.height - 2
                let high = max((peak ?? 0) * 1.01, 1)
                let low = unit == "%" || unit == "FPS" ? 0 : max(0, min(series.min() ?? 0, high * 0.98) - high * 0.01)
                func x(_ time: Date) -> CGFloat { size.width * time.timeIntervalSince(start) / span }
                func line(_ a: CGPoint, _ b: CGPoint, _ color: Color, _ dash: [CGFloat]) {
                    var path = Path()
                    path.move(to: a)
                    path.addLine(to: b)
                    context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: dash.isEmpty ? 1.6 : 0.8, lineCap: .round, dash: dash))
                }
                for i in 0...2 {
                    let y = bottom * CGFloat(i) / 2
                    line(CGPoint(x: 0, y: y), CGPoint(x: size.width, y: y), .secondary.opacity(0.23), [3, 3])
                }
                var last: (CGPoint, PerformanceSample)?
                for item in values {
                    guard let v = item[keyPath: key] else { last = nil; continue }
                    let p = CGPoint(x: x(item.time), y: bottom - (bottom - 3) * (v - low) / (high - low))
                    if let (a, prev) = last, item.time.timeIntervalSince(prev.time) < 2.6, item.pid == prev.pid,
                       item.cpuPercent != nil {
                        var area = Path()
                        area.move(to: a)
                        area.addLine(to: p)
                        area.addLine(to: CGPoint(x: p.x, y: bottom))
                        area.addLine(to: CGPoint(x: a.x, y: bottom))
                        area.closeSubpath()
                        context.fill(area, with: .linearGradient(Gradient(colors: [color.opacity(0.23), color.opacity(0.02)]),
                                                                startPoint: .zero, endPoint: CGPoint(x: 0, y: bottom)))
                        line(a, p, color, [])
                    }
                    if last == nil || item.time == end {
                        context.fill(Path(ellipseIn: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)), with: .color(color))
                    }
                    last = (p, item)
                }
                for stamp in markers {
                    line(CGPoint(x: x(stamp), y: 0), CGPoint(x: x(stamp), y: bottom), .accentColor, [3, 2])
                }
                if let hover, hover >= start, hover <= end {
                    let location = x(hover)
                    line(CGPoint(x: location, y: 0), CGPoint(x: location, y: bottom), .secondary, [])
                    if let current {
                        let y = bottom - (bottom - 3) * (current - low) / (high - low)
                        context.fill(Path(ellipseIn: CGRect(x: location - 3, y: y - 3, width: 6, height: 6)), with: .color(color))
                    }
                }
            }
            .frame(height: 52)
            .overlay {
                if series.isEmpty {
                    Text(unit == "FPS" ? L("暂无新绘制的界面帧") : L("等待数据"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .overlay(GeometryReader { proxy in
                Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                    if case .active(let location) = phase {
                        cursor = min(1, max(0, location.x / max(1, proxy.size.width)))
                    } else { cursor = nil }
                }
            })
        }.padding(12).performanceSurface()
    }
}
