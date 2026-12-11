import AppKit
import SwiftUI

// 当前 SDK 同时导出 State 宏；命令行 Swift 5 构建明确使用属性包装器。
private typealias PanelState<Value> = SwiftUI.State<Value>

/// 数据主视图与设置页共享同一层轻玻璃；所有采样和历史仍由 SystemMonitor 持有。
enum DashboardPage { case overview, settings }
enum DashboardDetail: String { case cpu = "CPU", gpu = "GPU", memory = "内存", network = "网络" }

struct DashboardView: View {
    @ObservedObject var monitor: SystemMonitor
    @ObservedObject var preferences: Preferences
    let usesWindowSurface: Bool
    let naturalSizeDidChange: ((CGSize) -> Void)?
    @ObservedObject private var login = LaunchAtLogin.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @PanelState private var page: DashboardPage
    @PanelState private var selectedDetail: DashboardDetail?
    @PanelState private var displayedDetail: DashboardDetail
    @StateObject private var detailMotion: PanelDetailAnimation
    @PanelState private var nativeCanvasAttached = false
    @PanelState private var hoveredMetric: DashboardDetail?
    @PanelState private var isDetailHovered = false

    private var detailAutoCollapseKey: DashboardDetail? {
        guard page == .overview, let detail = selectedDetail,
              hoveredMetric != detail, !isDetailHovered else { return nil }
        return detail
    }

    init(monitor: SystemMonitor, preferences: Preferences,
         initialPage: DashboardPage = .overview, initialDetail: DashboardDetail? = nil,
         usesWindowSurface: Bool = false, naturalSizeDidChange: ((CGSize) -> Void)? = nil,
         detailMotion: PanelDetailAnimation? = nil) {
        self.monitor = monitor
        self.preferences = preferences
        self.usesWindowSurface = usesWindowSurface
        self.naturalSizeDidChange = naturalSizeDidChange
        _page = State(initialValue: initialPage)
        _selectedDetail = State(initialValue: initialDetail)
        _displayedDetail = State(initialValue: initialDetail ?? .cpu)
        let motion = detailMotion ?? PanelDetailAnimation(initiallyExpanded: initialDetail != nil)
        motion.initialize(expanded: initialDetail != nil)
        _detailMotion = StateObject(wrappedValue: motion)
    }

    private var snapshot: MetricsSnapshot { monitor.snapshot }
    private var palette: PanelPalette {
        PanelPalette(transparency: reduceTransparency ? 0 : transparency, colorScheme: colorScheme)
    }

    private var transparency: Double {
        Preferences.normalizedPanelTransparency(preferences.panelTransparency)
    }
    var body: some View {
        Group {
            if usesWindowSurface {
                content
                    // 首次离屏测量仍取自然高度；挂到窗口后，内容始终贴齐宿主顶边。
                    .frame(minHeight: nativeCanvasAttached ? 0 : nil,
                           maxHeight: nativeCanvasAttached ? .infinity : nil, alignment: .top)
                    .background(PanelWindowAttachment { _ in
                        DispatchQueue.main.async {
                            if !nativeCanvasAttached { nativeCanvasAttached = true }
                        }
                    })
            } else if #available(macOS 26.0, *), !reduceTransparency {
                content
                    .background {
                        PanelBackdrop(transparency: transparency, colorScheme: colorScheme)
                            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                    .glassEffect(
                        Glass.clear,
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
            } else {
                content
                    .background {
                        PanelMaterial()
                            .overlay {
                                if reduceTransparency {
                                    palette.surface
                                } else {
                                    PanelBackdrop(transparency: transparency, colorScheme: colorScheme)
                                }
                            }
                            .allowsHitTesting(false)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
        .task(id: detailAutoCollapseKey) { [detail = detailAutoCollapseKey] in
            await autoCollapseDetail(afterIdleFor: detail)
        }
        .onDisappear {
            hoveredMetric = nil
            isDetailHovered = false
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            if page == .overview {
                overview.transition(.opacity)
            } else {
                settings.transition(.opacity)
            }
        }
        .padding(14)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { naturalSizeDidChange?($0) }
        .foregroundStyle(palette.primary)
        .tint(palette.accent)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: page)
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
                .padding(.horizontal, 6)
            metricGrid
            if usesWindowSurface {
                PanelDetailSection(animation: detailMotion, expanded: selectedDetail != nil,
                                   reduceMotion: reduceMotion,
                                   detail: { AnyView(detailPanel(displayedDetail)) },
                                   tail: AnyView(overviewTail))
                    .frame(width: 332)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if let detail = selectedDetail {
                        detailPanel(detail).transition(.opacity)
                    }
                    overviewTail
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: selectedDetail)
            }
        }
    }

    private var overviewTail: some View {
        VStack(alignment: .leading, spacing: 12) {
            deviceInformationPanel
            metricToggles
            separator
            footer
                .padding(.horizontal, 4)
                .padding(.vertical, 5)
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(palette.accent)
                        .frame(width: 18, height: 19)
                    #if SYSPULSE_TEST_BUILD
                    Text("SysPulse 性能测试版")
                        .font(.system(size: 15, weight: .semibold))
                    #else
                    Text("SysPulse")
                        .font(.system(size: 15, weight: .semibold))
                    #endif
                }
                Text("系统运行 \(Format.uptime(snapshot.uptime)) · \(snapshot.processCount) 进程")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    // 对齐上方文字，避开 18pt 图标和 8pt 图文间距。
                    .padding(.leading, 26)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            Button { detailMotion.cancel(); page = .settings } label: {
                PanelHoverPlate(palette: palette, circular: true, bouncesOnHover: true) { hovered in
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .regular))
                        .rotationEffect(.degrees(hovered ? 32 : 0))
                        .frame(width: 30, height: 30)
                }
            }
            .buttonStyle(PanelPressButtonStyle())
            .help("显示与外观")
            .accessibilityLabel("打开显示与外观设置")
            .accessibilityIdentifier("panel.settings")
        }
        .padding(.vertical, 10)
    }

    private var metricGrid: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                metricTile(.cpu, icon: "cpu", fraction: snapshot.cpuUsage,
                           detail: "用户 \(Format.percent(snapshot.cpuUser)) · 系统 \(Format.percent(snapshot.cpuSystem))",
                           history: monitor.cpuHistory)
                metricTile(.gpu, icon: "display", fraction: snapshot.gpuUsage.map { $0 / 100 },
                           detail: gpuSubtitle, history: monitor.gpuHistory)
            }
            HStack(spacing: 8) {
                metricTile(.memory, icon: "memorychip", fraction: snapshot.memoryFraction,
                           detail: "\(Format.bytes(snapshot.memoryUsed, decimals: 2)) / \(Format.bytes(snapshot.memoryTotal))",
                           history: monitor.memoryHistory)
                networkTile
            }
        }
    }

    private func metricTile(_ kind: DashboardDetail, icon: String, fraction: Double?,
                            detail: String, history: [Double]) -> some View {
        Button { toggleDetail(kind) } label: {
            VStack(alignment: .leading, spacing: 5) {
                tileHeading(kind.rawValue, icon: icon, kind: kind)
                Text(fraction.map { Format.percent($0) } ?? "--")
                    .font(.system(size: 28, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(palette.readingColor(kind, fraction: fraction,
                                                          memoryPressure: snapshot.memoryPressure))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(detail)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                Sparkline(series: [history], colors: [palette.metricTint(kind)], upperBound: 1)
                    .frame(height: 30)
                    .accessibilityHidden(true)
            }
            .padding(11)
            .frame(maxWidth: .infinity)
            .frame(height: 136)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(PointerCardButtonStyle(tint: palette.metricTint(kind), palette: palette,
                                           selected: selectedDetail == kind, isMetric: true))
        .onHover { updateMetricHover(kind, hovered: $0) }
        .help(detailDescription(kind))
        .accessibilityLabel("\(kind.rawValue)，\(fraction.map { Format.percent($0) } ?? "尚未就绪")，\(detail)\(kind == .memory ? "，压力：" + snapshot.memoryPressure.title : "")")
        .accessibilityHint("展开详细信息")
        .accessibilityIdentifier("panel.metric.\(kind)")
    }

    private var networkTile: some View {
        Button { toggleDetail(.network) } label: {
            VStack(alignment: .leading, spacing: 5) {
                tileHeading("网络", icon: "arrow.up.arrow.down", kind: .network)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(palette.metricTint(.network))
                    Text(Format.speed(snapshot.downSpeed))
                        .font(.system(size: 21, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(palette.readingPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                }
                .frame(height: 34, alignment: .leading)
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up")
                    Text(Format.speed(snapshot.upSpeed)).monospacedDigit()
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.secondary)
                .lineLimit(1)
                Spacer(minLength: 0)
                Sparkline(series: [monitor.downHistory, monitor.upHistory],
                          colors: [palette.metricTint(.network), palette.metricTint(.network).opacity(0.65)], upperBound: nil)
                    .frame(height: 30)
                    .accessibilityHidden(true)
            }
            .padding(11)
            .frame(maxWidth: .infinity)
            .frame(height: 136)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(PointerCardButtonStyle(tint: palette.metricTint(.network), palette: palette,
                                           selected: selectedDetail == .network, isMetric: true))
        .onHover { updateMetricHover(.network, hovered: $0) }
        .help(detailDescription(.network))
        .accessibilityLabel("网络，下载 \(Format.speed(snapshot.downSpeed))，上传 \(Format.speed(snapshot.upSpeed))")
        .accessibilityHint("展开本次运行累计流量")
        .accessibilityIdentifier("panel.metric.network")
    }

    private func tileHeading(_ title: String, icon: String, kind: DashboardDetail) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 11.5, weight: .medium))
            Text(title).font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(palette.metricLabel(kind))
    }

    private func setDetail(_ detail: DashboardDetail?) {
        if detail != selectedDetail { isDetailHovered = false }
        if usesWindowSurface { detailMotion.request(expanded: detail != nil) }
        if let detail { displayedDetail = detail }
        selectedDetail = detail
    }

    private func updateMetricHover(_ kind: DashboardDetail, hovered: Bool) {
        if hovered { hoveredMetric = kind }
        else if hoveredMetric == kind { hoveredMetric = nil }
    }

    @MainActor
    private func autoCollapseDetail(afterIdleFor detail: DashboardDetail?) async {
        guard let detail else { return }
        do { try await Task.sleep(nanoseconds: 10_000_000_000) }
        catch { return }
        guard !Task.isCancelled, detailAutoCollapseKey == detail else { return }
        setDetail(nil)
    }

    private func toggleDetail(_ detail: DashboardDetail) {
        setDetail(selectedDetail == detail ? nil : detail)
    }

    private var gpuSubtitle: String {
        if snapshot.gpuUsage == nil {
            return snapshot.gpuUnavailable ? "该机型未提供计数器" : "等待 GPU 数据"
        }
        var parts: [String] = []
        if let cores = snapshot.gpuCores { parts.append("\(cores) 核") }
        if let memory = snapshot.gpuMemory { parts.append(Format.bytes(memory)) }
        return parts.isEmpty ? "实时利用率" : parts.joined(separator: " · ")
    }

    private func detailDescription(_ kind: DashboardDetail) -> String {
        switch kind {
        case .cpu:
            return "用户 \(Format.percent(snapshot.cpuUser)) · 系统 \(Format.percent(snapshot.cpuSystem)) · \(snapshot.cpuCores) 核"
        case .gpu:
            var parts: [String] = []
            if snapshot.gpuUsage == nil { parts.append(gpuSubtitle) }
            if let cores = snapshot.gpuCores { parts.append("\(cores) 核") }
            if let memory = snapshot.gpuMemory { parts.append("GPU 内存 \(Format.bytes(memory))") }
            return parts.isEmpty ? "实时利用率" : parts.joined(separator: " · ")
        case .memory:
            return "压力：\(snapshot.memoryPressure.title) · 已用 \(Format.bytes(snapshot.memoryUsed, decimals: 2)) / \(Format.bytes(snapshot.memoryTotal)) · 交换 \(Format.bytes(snapshot.swapUsed))"
        case .network:
            return "本次运行接收 \(Format.bytes(snapshot.totalDown)) · 发送 \(Format.bytes(snapshot.totalUp))"
        }
    }

    private func detailPanel(_ kind: DashboardDetail) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                Text("\(kind.rawValue) 明细")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.metricLabel(kind))
                    .contentTransition(.opacity)
                Text(detailDescription(kind))
                    .font(.system(size: 11, weight: .medium))
                    .contentTransition(.opacity)
                    .monospacedDigit()
                    .foregroundStyle(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button { setDetail(nil) } label: {
                PanelHoverPlate(palette: palette, circular: true,
                                restingOpacity: 0.76, bouncesOnHover: true) { hovered in
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .medium))
                        .rotationEffect(.degrees(hovered ? 12 : 0))
                        .frame(width: 24, height: 24)
                }
            }
            .buttonStyle(PanelPressButtonStyle())
            .accessibilityLabel("收起明细")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PanelGlassStyle(palette: palette, cornerRadius: 16, tint: palette.metricTint(kind), kind: .metric))
        .background(PanelCardPointerTracking { point in
            let hovered = point != nil && selectedDetail != nil
            if isDetailHovered != hovered { isDetailHovered = hovered }
        })
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: kind)
    }

    private var deviceInformationPanel: some View {
        let device = monitor.deviceInformation
        var processorParts = [device.processorName]
        if snapshot.cpuCores > 0 { processorParts.append("\(snapshot.cpuCores) 核 CPU") }
        if let cores = snapshot.gpuCores { processorParts.append("\(cores) 核 GPU") }
        return DeviceInformationCard(
            modelName: device.modelName,
            processorDescription: processorParts.filter { !$0.isEmpty }.joined(separator: " · "),
            memoryDescription: device.memoryDescription,
            palette: palette
        )
    }

    private var metricToggles: some View {
        HStack(spacing: 7) {
            Text("菜单栏")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.secondary)
                .fixedSize()
            HStack(spacing: 2) {
                metricToggle("网速", key: "network", isOn: $preferences.showNetwork)
                metricToggle("CPU", key: "cpu", isOn: $preferences.showCPU)
                metricToggle("GPU", key: "gpu", isOn: $preferences.showGPU)
                metricToggle("内存", key: "memory", isOn: $preferences.showMemory)
            }
            .padding(2)
            .background(palette.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        }
        .padding(.horizontal, 6)
        .padding(.top, 1)
    }

    private func metricToggle(_ title: String, key: String, isOn: Binding<Bool>) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            PanelHoverPlate(palette: palette, cornerRadius: 7) { _ in
                HStack(spacing: 5) {
                    Circle()
                        .fill(isOn.wrappedValue ? palette.controlGreen : Color.clear)
                        .overlay(Circle().strokeBorder(isOn.wrappedValue ? Color.clear : palette.secondary, lineWidth: 1))
                        .frame(width: 5, height: 5)
                    Text(title).font(.system(size: 11, weight: .medium))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
        }
        .buttonStyle(PanelPressButtonStyle())
        .accessibilityAddTraits(.isToggle)
        .accessibilityLabel("菜单栏显示\(title)")
        .accessibilityValue(isOn.wrappedValue ? "开启" : "关闭")
        .accessibilityIdentifier("panel.toggle.\(key)")
        .help("在菜单栏\(isOn.wrappedValue ? "隐藏" : "显示")\(title)")
    }

    private var menuBarEffects: some View {
        settingSection("菜单栏背景") {
            PanelSegmentedControl(selection: $preferences.menuBarEffect,
                options: MenuBarEffect.allCases.map { ($0, $0.title) },
                label: "菜单栏背景", palette: palette,
                optionHelp: { effect in
                    switch effect {
                    case .glow: return "冰青水纹带动细雪漂移"
                    case .iridescent: return "星点随水纹在通透玻璃中流动"
                    default: return effect.title
                    }
                },
                optionIdentifier: { "panel.effect.\($0.rawValue)" })
        }
    }

    private var separator: some View { palette.divider.frame(height: 0.5) }

    private var footer: some View {
        HStack(spacing: 8) {
            Button { detailMotion.cancel(); page = .settings } label: {
                PanelHoverPlate(palette: palette, bouncesOnHover: true) { _ in
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.clockwise").font(.system(size: 10.5))
                        Text("\(intervalTitle(preferences.refreshInterval))刷新 · \(layoutTitle(preferences.menuBarLayout))排版")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                }
            }
            .buttonStyle(PanelPressButtonStyle())
            .accessibilityLabel("调整刷新频率和排版")
            Spacer(minLength: 8)
            Button { NSApp.terminate(nil) } label: {
                PanelHoverPlate(palette: palette, bouncesOnHover: true) { _ in
                    Label("退出", systemImage: "power")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                }
            }
            .buttonStyle(PanelPressButtonStyle())
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 7) {
                Button { page = .overview } label: {
                    PanelHoverPlate(palette: palette, circular: true, bouncesOnHover: true) { hovered in
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12, weight: .medium))
                            .offset(x: hovered ? -1.4 : 0)
                            .frame(width: 24, height: 24)
                    }
                }
                .buttonStyle(PanelPressButtonStyle())
                .accessibilityLabel("返回指标面板")
                .accessibilityIdentifier("panel.back")
                Text("显示与外观").font(.system(size: 14, weight: .semibold))
                Spacer()
            }

            settingSection("刷新频率") {
                PanelSegmentedControl(selection: $preferences.refreshInterval,
                    options: [(0.5, "0.5 秒"), (1.0, "1 秒"), (2.0, "2 秒"), (5.0, "5 秒")],
                    label: "刷新频率", palette: palette)
            }
            settingSection("菜单栏排版") {
                PanelSegmentedControl(selection: $preferences.menuBarLayout,
                    options: [(.auto, "自动"), (.full, "单行"), (.compact, "双行"), (.minimal, "极简")],
                    label: "菜单栏排版", palette: palette)
            }
            menuBarEffects
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("玻璃通透")
                    Spacer()
                    Text("\(Int((transparency * 100).rounded()))%")
                        .monospacedDigit()
                        .foregroundStyle(palette.primary)
                        .contentTransition(.numericText(value: transparency))
                        .animation(reduceMotion ? nil : .smooth(duration: 0.2, extraBounce: 0), value: transparency)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.secondary)
                PanelGlassSlider(value: $preferences.panelTransparency,
                                 valueText: "\(Int((transparency * 100).rounded()))%")
                    .disabled(reduceTransparency)
                HStack {
                    Text(colorScheme == .dark ? "柔暗玻璃" : "柔白玻璃")
                    Spacer()
                    Text("清透玻璃")
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.secondary)
                if reduceTransparency {
                    Text("系统已开启减少透明度，面板使用实色背景。")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.secondary)
                }
            }
            separator
            VStack(alignment: .leading, spacing: 7) {
                Toggle(LaunchAtLogin.isSupported ? "开机启动" : "开机启动（测试版禁用）",
                       isOn: Binding(get: { login.isEnabled }, set: { login.set($0) }))
                    .toggleStyle(PanelSwitchToggleStyle(palette: palette))
                    .font(.system(size: 11, weight: .medium))
                    #if SYSPULSE_TEST_BUILD
                    .disabled(true)
                    #endif
                    .accessibilityIdentifier("panel.login")
                if let message = login.errorMessage {
                    Text(message)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button { preferences.resetDisplaySettings() } label: {
                Text("恢复显示默认值")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(PointerCardButtonStyle(tint: palette.accent, palette: palette,
                                               cornerRadius: 8, liftsFromCenter: true))
            .help("恢复显示项、刷新频率、排版、菜单栏效果和通透度；保留开机启动设置")
        }
    }

    private func settingSection<Content: View>(_ title: String,
                                               @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(palette.primary)
            content()
        }
    }

    private func intervalTitle(_ interval: Double) -> String {
        String(format: interval == interval.rounded() ? "%.0f 秒" : "%.1f 秒", interval)
    }

    private func layoutTitle(_ layout: MenuBarLayout) -> String {
        switch layout {
        case .auto: return "自动"
        case .full: return "单行"
        case .compact: return "双行"
        case .minimal: return "极简"
        }
    }
}

/// 文字与告警颜色跟随面板外观。
struct PanelPalette {
    let transparency: Double
    var colorScheme: ColorScheme = .light
    private var isDark: Bool { colorScheme == .dark }
    var surface: Color { isDark ? Color(white: 0.13) : Color(red: 240 / 255, green: 241 / 255, blue: 242 / 255) }
    var softWhite: Color { isDark ? Color(white: 0.18) : Color(red: 248 / 255, green: 249 / 255, blue: 250 / 255) }
    var primary: Color { isDark ? Color(white: 0.97) : Color(red: 28 / 255, green: 31 / 255, blue: 36 / 255) }
    // 大读数用不带蓝灰偏色的实色；独立于标题、小字和通用提示配色。
    var readingPrimary: Color { Color(white: isDark ? 0.98 : 20 / 255) }
    var readingWarning: Color { isDark ? Color(red: 1, green: 0.76, blue: 0.31) : Color(red: 150 / 255, green: 86 / 255, blue: 0) }
    var readingCritical: Color { isDark ? Color(red: 1, green: 0.48, blue: 0.45) : Color(red: 181 / 255, green: 34 / 255, blue: 24 / 255) }
    var secondary: Color { isDark ? Color(white: 0.92) : Color(red: 44 / 255, green: 48 / 255, blue: 54 / 255) }
    var accent: Color { isDark ? Color(red: 0.47, green: 0.82, blue: 1) : Color(red: 0.04, green: 0.40, blue: 0.68) }
    var controlGreen: Color { isDark ? Color(red: 0.44, green: 0.92, blue: 0.63) : Color(red: 55 / 255, green: 203 / 255, blue: 105 / 255) }
    var warning: Color { isDark ? readingWarning : Color(red: 165 / 255, green: 99 / 255, blue: 25 / 255) }
    var critical: Color { isDark ? readingCritical : Color(red: 181 / 255, green: 57 / 255, blue: 47 / 255) }
    var tileBorder: Color { isDark ? .white.opacity(0.16) : Color(red: 99 / 255, green: 113 / 255, blue: 130 / 255).opacity(0.13) }
    var divider: Color { isDark ? .white.opacity(0.14) : Color(red: 0.08, green: 0.31, blue: 0.55).opacity(0.14) }
    func metricTint(_ kind: DashboardDetail) -> Color {
        if isDark {
            switch kind {
            case .cpu: return Color(red: 0.43, green: 0.92, blue: 0.77)
            case .gpu: return Color(red: 0.81, green: 0.66, blue: 1)
            case .memory: return Color(red: 1, green: 0.79, blue: 0.40)
            case .network: return Color(red: 0.46, green: 0.83, blue: 1)
            }
        }
        switch kind {
        case .cpu: return Color(red: 0 / 255, green: 163 / 255, blue: 119 / 255)
        case .gpu: return Color(red: 151 / 255, green: 78 / 255, blue: 235 / 255)
        case .memory: return Color(red: 218 / 255, green: 143 / 255, blue: 12 / 255)
        case .network: return Color(red: 0 / 255, green: 150 / 255, blue: 223 / 255)
        }
    }
    // 图线和反光使用鲜亮的指标色，小标题单独配色以保证浅色玻璃上的对比。
    func metricLabel(_ kind: DashboardDetail) -> Color {
        if isDark { return metricTint(kind) }
        switch kind {
        case .cpu: return Color(red: 0, green: 105 / 255, blue: 78 / 255)
        case .gpu: return Color(red: 107 / 255, green: 51 / 255, blue: 172 / 255)
        case .memory: return Color(red: 129 / 255, green: 76 / 255, blue: 0)
        case .network: return Color(red: 0, green: 93 / 255, blue: 145 / 255)
        }
    }
    func readingColor(_ kind: DashboardDetail, fraction: Double?, memoryPressure: MemoryPressure) -> Color {
        guard let fraction else { return secondary }
        switch kind {
        case .cpu: return metricColor(fraction)
        case .gpu: return fraction >= 0.97 ? readingCritical : fraction >= 0.92 ? readingWarning : readingPrimary
        case .memory: return memoryColor(memoryPressure)
        case .network: return readingPrimary
        }
    }
    func memoryColor(_ pressure: MemoryPressure) -> Color {
        switch pressure {
        case .normal, .unknown: return readingPrimary
        case .warning: return readingWarning
        case .critical: return readingCritical
        }
    }
    func metricColor(_ fraction: Double) -> Color {
        fraction >= 0.92 ? readingCritical : fraction >= 0.80 ? readingWarning : readingPrimary
    }
}

private struct PanelCardSurfaceShape: InsettableShape {
    var cornerRadius: CGFloat
    var reserve: CGFloat = 0
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> Self {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let box = rect.insetBy(dx: reserve + insetAmount, dy: reserve + insetAmount)
        guard box.width > 0, box.height > 0 else { return Path() }
        return RoundedRectangle(cornerRadius: max(0, cornerRadius - insetAmount), style: .continuous)
            .path(in: box)
    }
}

/// 卡片保留自己的透光面，厚度集中在切边。
struct PanelGlassStyle: ViewModifier {
    enum Kind {
        case track, control, plate, subtleCard, card, metric
    }

    let palette: PanelPalette
    var cornerRadius: CGFloat = 12
    var tint: Color = .white
    var selected = false
    var magnetic = false
    var kind: Kind = .track
    var emphasis: Double = 0
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var shape: PanelCardSurfaceShape {
        PanelCardSurfaceShape(cornerRadius: cornerRadius, reserve: magnetic ? 2 : 0)
    }

    private var isDark: Bool { palette.colorScheme == .dark }
    private var isControl: Bool { kind == .control }
    private var isNativeCard: Bool { kind == .card }
    private var drawsCard: Bool { isNativeCard || kind == .plate || kind == .subtleCard || kind == .metric }
    private var rimStrength: Double { kind == .subtleCard ? 0.52 : 1 }
    private var glassReflection: Color {
        isDark ? Color(red: 0.43, green: 0.82, blue: 0.98) : Color(red: 0.20, green: 0.48, blue: 0.68)
    }

    private var trackSurface: Color {
        // 静止时不在整块玻璃上铺白光；选中仍有一层很薄的指标色。
        tint.opacity(selected ? 0.12 : 0.018 + 0.025 * (1 - palette.transparency))
    }

    private var clearCardSurface: LinearGradient {
        let isMetric = kind == .metric
        let lightOpacity = isMetric ? 0.34 : (selected && kind == .plate ? 0.32 : 0.24)
        let opacity = (isDark ? 0.12 : lightOpacity) * rimStrength
        // 读数玻璃由面板透出的底色托住，亮度差收在斜面和切边。
        return LinearGradient(stops: [
            .init(color: .white.opacity(opacity), location: 0),
            .init(color: .white.opacity(opacity * (isMetric ? 0.72 : 0.65)), location: 0.53),
            .init(color: .white.opacity(opacity * (isMetric ? 0.53 : 0.38)), location: 1)
        ], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var clearCardRim: some View {
        let depth = kind == .metric ? 0.17 : (kind == .plate && selected ? 0.22 : 0.14)
        return ZStack {
            // 上沿接光，下沿留一条很窄的暗边，让卡面从背景上微微浮起。
            shape.inset(by: 0.55).strokeBorder(LinearGradient(stops: [
                .init(color: .black.opacity(kind == .metric ? 0.032 : 0), location: 0.16),
                .init(color: .black.opacity(isDark ? 0.09 : 0.045), location: 0.59),
                .init(color: .black.opacity(isDark ? 0.26 : depth), location: 1)
            ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.85)
                .blur(radius: 0.25)
            shape.strokeBorder(LinearGradient(stops: [
                .init(color: .white.opacity(isDark ? 0.52 : 0.77), location: 0),
                .init(color: .white.opacity(isDark ? 0.25 : 0.48), location: 0.28),
                .init(color: selected || emphasis > 0
                      ? tint.opacity(selected ? 0.56 : emphasis)
                      : .white.opacity(isDark ? 0.17 : 0.30), location: 0.59),
                .init(color: .white.opacity(isDark ? 0.31 : 0.42), location: 1)
            ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: selected ? 1 : 0.8)
        }
        .opacity(rimStrength)
    }

    private var innerReflection: LinearGradient {
        LinearGradient(stops: [
            .init(color: glassReflection.opacity(isDark ? 0.23 : 0.14), location: 0),
            .init(color: .clear, location: 0.45),
            .init(color: glassReflection.opacity(isDark ? 0.20 : 0.13), location: 1)
        ], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var edgeStyle: AnyShapeStyle {
        if !isControl && !reduceTransparency {
            return AnyShapeStyle(LinearGradient(stops: [
                .init(color: glassReflection.opacity(isDark ? 0.70 : 0.54), location: 0),
                .init(color: .white.opacity(isDark ? 0.27 : 0.56), location: 0.26),
                .init(color: selected ? tint.opacity(0.65) : palette.tileBorder, location: 0.57),
                .init(color: glassReflection.opacity(isDark ? 0.50 : 0.44), location: 1)
            ], startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        return AnyShapeStyle(LinearGradient(
            colors: [.white.opacity(isControl ? 0.60 : 0.30),
                     selected ? tint.opacity(0.48) : palette.tileBorder,
                     .white.opacity(isControl ? 0.30 : 0.13)], startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private var wash: Color {
        tint.opacity(reduceTransparency ? 0.045 : selected ? 0.16 : 0.035)
    }

    func body(content: Content) -> some View {
        Group {
            if reduceTransparency {
                content.background(shape.fill(palette.softWhite).overlay(shape.fill(wash)))
            } else if isNativeCard, #available(macOS 26.0, *) {
                content.glassEffect(.regular, in: shape)
            } else if drawsCard {
                content.background {
                    shape.fill(clearCardSurface)
                        .overlay {
                            shape.fill(tint.opacity(selected ? 0.040 : 0))
                        }
                        .allowsHitTesting(false)
                }
            } else if !isControl {
                content.background {
                    shape.fill(trackSurface).allowsHitTesting(false)
                }
            } else if #available(macOS 26.0, *) {
                content
                    .background(shape.fill(wash))
                    .glassEffect(.clear, in: shape)
            } else {
                content.background {
                    PanelMaterial()
                        .overlay(palette.softWhite.opacity(0.16 + 0.16 * (1 - palette.transparency)))
                        .overlay(wash)
                        .clipShape(shape)
                        .allowsHitTesting(false)
                }
            }
        }
        .overlay {
            ZStack {
                if isNativeCard && !reduceTransparency, #available(macOS 26.0, *) {
                    if selected || emphasis > 0 {
                        shape.strokeBorder(LinearGradient(colors: [.clear, tint.opacity(selected ? 0.63 : emphasis)],
                                                          startPoint: .top, endPoint: .bottom), lineWidth: 0.9)
                    }
                } else if drawsCard && !reduceTransparency {
                    clearCardRim
                } else {
                    if !isControl && !reduceTransparency {
                        shape.inset(by: 0.9).strokeBorder(innerReflection, lineWidth: 1.1)
                    }
                    shape.strokeBorder(edgeStyle, lineWidth: selected ? 1 : 0.75)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// 表面的淡反光和玻璃切边共用光标位置，亮线沿轮廓跟随。
private struct PanelCardHighlight: ViewModifier, Animatable {
    let shape: PanelCardSurfaceShape
    let size: CGSize
    let tint: Color
    let isDark: Bool
    let strength: Double
    var pointer: CGPoint
    let isHovered: Bool

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(pointer.x, pointer.y) }
        set { pointer = CGPoint(x: newValue.first, y: newValue.second) }
    }

    private func reflection(_ color: Color, peak: Double, tail: Double = 0) -> RadialGradient {
        let center = UnitPoint(x: (pointer.x + 1) * 0.5, y: (pointer.y + 1) * 0.5)
        let radius = min(96, max(23, min(size.width, size.height) * 0.70))
        return RadialGradient(stops: [
            .init(color: color.opacity(strength * peak), location: 0),
            .init(color: color.opacity(strength * peak * 0.78), location: 0.35),
            .init(color: color.opacity(strength * (peak * 0.26 + tail)), location: 0.72),
            .init(color: color.opacity(strength * tail), location: 1)
        ], center: center, startRadius: 0, endRadius: radius)
    }

    func body(content: Content) -> some View {
        content
            .background {
                shape.fill(reflection(.white, peak: 0.025))
                    .opacity(isHovered ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay {
                ZStack {
                    shape.inset(by: 0.55)
                        .strokeBorder(reflection(tint, peak: 0.23, tail: 0.04), lineWidth: 1)
                    shape.strokeBorder(reflection(.white, peak: isDark ? 0.92 : 0.79, tail: 0.07),
                                       lineWidth: 0.85)
                }
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

/// 不含前景的旋钮与轨道使用同一材质；不接管控件事件。
private struct PanelGlassSurface: View {
    let palette: PanelPalette
    var cornerRadius: CGFloat = 12
    var tint: Color = .white
    var selected = false
    var isControl = false

    var body: some View {
        Color.clear.modifier(PanelGlassStyle(palette: palette, cornerRadius: cornerRadius,
                                            tint: tint, selected: selected, kind: isControl ? .control : .track))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 卡面、内容与反光一起偏转，外层命中区域固定。
struct PointerCardHover: ViewModifier {
    var cornerRadius: CGFloat = 10
    var borderTint: Color = .white
    var borderOpacity: Double = 0.80
    let palette: PanelPalette
    var selected = false
    var emphasis: Double = 0
    var edgeLift: Double = 3
    var glass: PanelGlassStyle.Kind = .card
    var isPressed = false
    var pressedScale: CGFloat = 0.978
    var liftsFromCenter = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @PanelState private var isHovered = false
    @PanelState private var position = CGPoint.zero
    @PanelState private var cardSize = CGSize.zero

    /// 距离任一边缘 28pt 内逐渐吸附；中心保持平整，四角连续衔接。
    private var edgeAttraction: Double {
        guard isHovered, !reduceMotion, !isPressed else { return 0 }
        let band = min(28, min(cardSize.width, cardSize.height) * 0.38)
        guard band > 0 else { return 0 }
        let distance = min((1 - abs(position.x)) * cardSize.width * 0.5,
                           (1 - abs(position.y)) * cardSize.height * 0.5)
        let proximity = Double(min(max(1 - distance / band, 0), 1))
        return proximity * proximity * (3 - 2 * proximity)
    }

    private func tilt(_ coordinate: CGFloat, span: CGFloat) -> Double {
        guard isHovered, !reduceMotion, !isPressed, span > 0 else { return 0 }
        let response = 0.45 + 0.55 * edgeAttraction
        return atan2(Double(coordinate) * edgeLift * response, Double(span) * 0.5)
    }

    private var reflectionShape: PanelCardSurfaceShape {
        PanelCardSurfaceShape(cornerRadius: cornerRadius, reserve: 2)
    }

    private func updatePointer(_ point: CGPoint?) {
        guard let point else {
            isHovered = false
            return
        }
        guard cardSize.width > 0, cardSize.height > 0 else { return }
        if !isHovered { isHovered = true }
        if !reduceMotion && !liftsFromCenter {
            position = CGPoint(x: min(max(point.x / cardSize.width, 0), 1) * 2 - 1,
                               y: min(max(point.y / cardSize.height, 0), 1) * 2 - 1)
        }
    }

    func body(content: Content) -> some View {
        Group {
            if liftsFromCenter {
                centeredSurface(content)
            } else {
                glassContainer { tiltedSurface(content) }
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onChange(of: geometry.size, initial: true) { _, size in
                        if cardSize != size { cardSize = size }
                    }
            }
            .allowsHitTesting(false)
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): updatePointer(point)
            case .ended: updatePointer(nil)
            }
        }
        .onDisappear {
            isHovered = false
            position = .zero
        }
    }

    @ViewBuilder
    private func glassContainer<Surface: View>(@ViewBuilder _ surface: () -> Surface) -> some View {
        if #available(macOS 26.0, *), glass == .card {
            GlassEffectContainer(spacing: 0) { surface() }
        } else {
            surface()
        }
    }

    private func centeredSurface<V: View>(_ content: V) -> some View {
        let hoverScale: CGFloat = isHovered && !reduceMotion ? 1.028 : 1
        let pressScale: CGFloat = isPressed && !reduceMotion ? pressedScale : 1
        return glassContainer { hoverSurface(content) }
            .scaleEffect(hoverScale * pressScale, anchor: .center)
            .animation(reduceMotion ? .easeOut(duration: 0.10) : PanelControlMotion.hover(isHovered), value: isHovered)
            .animation(reduceMotion ? nil : PanelControlMotion.press(isPressed), value: isPressed)
    }

    private func tiltedSurface<V: View>(_ content: V) -> some View {
        ZStack {
            hoverSurface(content)
                .rotation3DEffect(.radians(tilt(position.y, span: cardSize.height)),
                                  axis: (x: 1, y: 0, z: 0), anchor: .center, perspective: 0.5)
                .rotation3DEffect(.radians(tilt(-position.x, span: cardSize.width)),
                                  axis: (x: 0, y: 1, z: 0), anchor: .center, perspective: 0.5)
                .scaleEffect(reduceMotion || !isPressed ? 1 : pressedScale)
                .animation(reduceMotion ? nil :
                    .interactiveSpring(response: isHovered ? 0.20 : 0.24,
                                       dampingFraction: 0.86, blendDuration: 0), value: position)
                .animation(reduceMotion ? .easeOut(duration: 0.10) : .spring(duration: 0.29, bounce: 0.21),
                           value: isHovered)
                .animation(reduceMotion ? .easeOut(duration: 0.08) :
                    isPressed ? .easeOut(duration: 0.075) : .spring(duration: 0.32, bounce: 0.32), value: isPressed)
        }
    }

    private func hoverSurface<V: View>(_ content: V) -> some View {
        content
            .modifier(PanelGlassStyle(palette: palette, cornerRadius: cornerRadius,
                                      tint: borderTint, selected: selected, magnetic: true,
                                      kind: glass, emphasis: emphasis))
            .modifier(PanelCardHighlight(shape: reflectionShape, size: cardSize, tint: borderTint,
                                         isDark: palette.colorScheme == .dark, strength: borderOpacity,
                                         pointer: reduceMotion ? CGPoint(x: 0, y: -0.4) : position,
                                         isHovered: isHovered))
    }
}

/// 指针区域固定在未变换的卡片外层，子按钮的 SwiftUI 悬停不会截断位置跟踪。
private struct PanelCardPointerTracking: NSViewRepresentable {
    let didMove: (CGPoint?) -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView(didMove: didMove) }
    func updateNSView(_ view: TrackingView, context: Context) { view.didMove = didMove }
    static func dismantleNSView(_ view: TrackingView, coordinator: ()) { view.clearTracking() }

    final class TrackingView: NSView {
        var didMove: (CGPoint?) -> Void
        private var pointerArea: NSTrackingArea?
        private var motionMonitor: Any?
        override var isFlipped: Bool { true }

        init(didMove: @escaping (CGPoint?) -> Void) {
            self.didMove = didMove
            super.init(frame: .zero)
            setAccessibilityElement(false)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let motionMonitor { NSEvent.removeMonitor(motionMonitor) }
            motionMonitor = nil
            guard window != nil else { return }
            motionMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.isKeyWindow else { return event }
                let point = self.convert(event.locationInWindow, from: nil)
                self.didMove(self.bounds.contains(point) ? point : nil)
                return event
            }
        }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            // inVisibleRect 自动跟随可见区域；位置动画不应重建追踪区。
            guard pointerArea == nil else { return }
            let area = NSTrackingArea(rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self, userInfo: nil)
            pointerArea = area
            addTrackingArea(area)
        }
        override func mouseEntered(with event: NSEvent) { move(event) }
        override func mouseMoved(with event: NSEvent) { move(event) }
        override func mouseExited(with event: NSEvent) { didMove(nil) }
        private func move(_ event: NSEvent) { didMove(convert(event.locationInWindow, from: nil)) }
        func clearTracking() {
            if let motionMonitor { NSEvent.removeMonitor(motionMonitor) }
            motionMonitor = nil
            if let pointerArea { removeTrackingArea(pointerArea) }
            pointerArea = nil
        }
        deinit {
            if let motionMonitor { NSEvent.removeMonitor(motionMonitor) }
        }
    }
}

/// 指标卡片的命中区域保持原尺寸，视觉反馈只作用于内部绘制。
private struct PointerCardButtonStyle: ButtonStyle {
    let tint: Color
    let palette: PanelPalette
    var selected = false
    var cornerRadius: CGFloat = 15
    var edgeLift: Double = 5.8
    var isMetric = false
    var liftsFromCenter = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(PointerCardHover(cornerRadius: isMetric ? 18 : cornerRadius, borderTint: tint,
                                       borderOpacity: 0.80, palette: palette, selected: selected,
                                       edgeLift: edgeLift, glass: isMetric ? .metric : .card,
                                       isPressed: configuration.isPressed,
                                       pressedScale: isMetric ? 0.955 : liftsFromCenter ? 0.965 : 0.978,
                                       liftsFromCenter: liftsFromCenter))
    }
}

private enum PanelControlMotion {
    static func hover(_ active: Bool) -> Animation {
        active ? .spring(duration: 0.31, bounce: 0.37) : .spring(duration: 0.28, bounce: 0.20)
    }

    static func press(_ active: Bool) -> Animation {
        active ? .easeOut(duration: 0.075) : .spring(duration: 0.28, bounce: 0.30)
    }
}

/// 按压只改变绘制，不改变按钮布局。
private struct PanelPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var scalesContent = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && scalesContent && !reduceMotion ? 0.965 : 1)
            .brightness(configuration.isPressed ? 0.015 : 0)
            .animation(reduceMotion ? .easeOut(duration: 0.08) : PanelControlMotion.press(configuration.isPressed),
                value: configuration.isPressed)
    }
}

/// 小按钮悬停时浮出薄底和细边，前景颜色独立于玻璃。
private struct PanelHoverPlate<Content: View>: View {
    let palette: PanelPalette
    var cornerRadius: CGFloat = 8
    var circular = false
    /// 默认只在悬停时浮出，明细关闭键的圆框常显。
    var restingOpacity: Double = 0
    var bouncesOnHover = false
    @ViewBuilder let content: (Bool) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @PanelState private var isHovered = false

    private var isDark: Bool { palette.colorScheme == .dark }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: circular ? 15 : cornerRadius,
                         style: circular ? .circular : .continuous)
    }

    private var fill: Color {
        if reduceTransparency { return palette.softWhite }
        return isDark ? .black.opacity(0.06) : .white.opacity(0.22)
    }

    private var hoverFade: Animation? {
        reduceMotion ? nil : .easeOut(duration: isHovered ? 0.16 : 0.24)
    }

    private var hoverSpring: Animation? {
        guard bouncesOnHover, !reduceMotion else { return hoverFade }
        return PanelControlMotion.hover(isHovered)
    }

    var body: some View {
        let lifts = bouncesOnHover && isHovered && !reduceMotion
        let scale: CGFloat = circular ? 1.10 : 1.045
        content(lifts)
            .foregroundStyle(isHovered ? palette.primary : palette.secondary)
            .background {
                // 避免在会旋转的卡面中二次采样原生玻璃背景。
                shape.fill(fill)
                    .overlay {
                        shape.strokeBorder(LinearGradient(colors: [
                            .white.opacity(isDark ? 0.48 : 0.70),
                            palette.tileBorder,
                            .white.opacity(isDark ? 0.22 : 0.38)
                        ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.75)
                    }
                    .opacity(isHovered ? 1 : restingOpacity)
                    .animation(hoverFade, value: isHovered)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            // 缩放只作用于画面，悬停仍使用原本的按钮轮廓。
            .scaleEffect(lifts ? scale : 1)
            .animation(hoverSpring, value: isHovered)
            .contentShape(shape)
            .onHover { isHovered = $0 }
    }
}

/// 玻璃通透滑块：自绘轨道与玻璃滑钮，拖动即时跟手，外部重置时平滑滑动。
/// 无障碍由原生 Slider 提供，角色、数值与调节动作与改动前一致。
private struct PanelGlassSlider: View {
    @Binding var value: Double
    let valueText: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @PanelState private var isHovered = false
    @PanelState private var isDragging = false
    @PanelState private var dragPull: CGFloat = 0
    @PanelState private var lastDragPosition: CGFloat?
    @PanelState private var lastDragTime: Date?
    @FocusState private var isFocused: Bool

    /// 透明玻璃槽加厚，滑钮略高于轨道；整体仍保留紧凑的设置页尺度。
    private let knobWidth: CGFloat = 32
    private let knobHeight: CGFloat = 22
    private let trackHeight: CGFloat = 16
    private let step = 0.01

    var body: some View {
        GeometryReader { geometry in
            let travel = max(1, geometry.size.width - knobWidth)
            let fraction = min(max(value, 0), 1)
            PanelSliderPosition(progress: fraction,
                chrome: PanelSliderChrome(progress: fraction, travel: travel,
                                          knobSize: CGSize(width: knobWidth, height: knobHeight),
                                          trackHeight: trackHeight,
                                          hovered: isHovered, dragging: isDragging, focused: isFocused,
                                          reduced: reduceMotion, enabled: isEnabled,
                                          press: reduceMotion ? 0 : isDragging ? 1 : 0,
                                          pull: reduceMotion ? 0 : dragPull,
                                          hover: reduceMotion ? 0 : isHovered ? 1 : 0))
            .frame(maxHeight: .infinity)
            .animation(isDragging || reduceMotion ? nil : .smooth(duration: 0.23, extraBounce: 0), value: fraction)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    isDragging = true
                    isFocused = true
                    let position = min(max(drag.location.x - knobWidth / 2, 0), travel)
                    if !reduceMotion, let previous = lastDragPosition, let previousTime = lastDragTime {
                        let elapsed = max(0.008, drag.time.timeIntervalSince(previousTime))
                        let velocity = (position - previous) / elapsed
                        let target = min(max(velocity / 650, -1), 1)
                        dragPull = dragPull * 0.35 + target * 0.65
                    }
                    lastDragPosition = position
                    lastDragTime = drag.time
                    setValue(position / travel)
                }
                .onEnded { _ in finishDrag() })
        }
        .frame(height: 24)
        .onHover { isHovered = $0 }
        .opacity(isEnabled ? 1 : 0.45)
        .allowsHitTesting(isEnabled)
        .focusable(isEnabled)
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(.leftArrow) { nudge(-step) }
        .onKeyPress(.downArrow) { nudge(-step) }
        .onKeyPress(.rightArrow) { nudge(step) }
        .onKeyPress(.upArrow) { nudge(step) }
        .accessibilityRepresentation {
            Slider(value: $value, in: 0...1, step: step)
                .accessibilityLabel("玻璃通透")
                .accessibilityValue(valueText)
                .accessibilityIdentifier("panel.transparency")
        }
        .onDisappear { finishDrag() }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { finishDrag() }
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { dragPull = 0 }
        }
    }

    private func finishDrag() {
        isDragging = false
        dragPull = 0
        lastDragPosition = nil
        lastDragTime = nil
    }

    private func setValue(_ proposed: Double) {
        let rounded = (min(max(proposed, 0), 1) * 100).rounded() / 100
        if value != rounded { value = rounded }
    }

    private func nudge(_ delta: Double) -> KeyPress.Result {
        guard isEnabled else { return .ignored }
        setValue(value + delta)
        return .handled
    }
}

/// 位置只接受数值变化动画，形变的弹簧不会再次插值滑钮位置。
private struct PanelSliderPosition: View, Animatable {
    var progress: Double
    let chrome: PanelSliderChrome

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        var visual = chrome
        visual.progress = progress
        return visual
            .animation(visual.reduced ? nil : PanelControlMotion.press(visual.dragging), value: visual.press)
            .animation(visual.reduced ? nil : visual.dragging ?
                .interactiveSpring(response: 0.16, dampingFraction: 0.88) :
                PanelControlMotion.press(false), value: visual.pull)
            .animation(visual.reduced ? nil : PanelControlMotion.hover(visual.hovered), value: visual.hover)
    }
}

/// 滑钮和挖空色区读取同一组插值姿态；内部绘制不再独立插值变换。
private struct PanelSliderChrome: View, Animatable {
    var progress: Double
    let travel: CGFloat
    let knobSize: CGSize
    let trackHeight: CGFloat
    let hovered: Bool
    let dragging: Bool
    let focused: Bool
    let reduced: Bool
    let enabled: Bool
    var press: CGFloat
    var pull: CGFloat
    var hover: CGFloat
    @Environment(\.displayScale) private var displayScale

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat> {
        get { AnimatablePair(AnimatablePair(press, pull), hover) }
        set {
            press = newValue.first.first
            pull = newValue.first.second
            hover = newValue.second
        }
    }

    private var pressure: CGFloat { reduced ? 0 : min(max(press, -0.2), 1.12) }
    private var direction: CGFloat { reduced ? 0 : min(max(pull, -1.05), 1.05) }
    private var liftAmount: CGFloat { reduced ? 0 : min(max(hover, -0.2), 1.16) }
    private var scaleX: CGFloat { 1 + liftAmount * 0.055 + pressure * 0.075 + abs(direction) * 0.045 }
    private var scaleY: CGFloat { 1 + liftAmount * 0.10 - pressure * 0.085 - abs(direction) * 0.022 }
    private var angle: CGFloat { direction * .pi / 90 }
    private var lift: CGFloat { -liftAmount * 0.65 + pressure * 0.35 }
    @Environment(\.colorScheme) private var colorScheme
    private var lightBaseCoverage: Double { colorScheme == .dark ? 0 : PanelBackdrop.coverage(at: progress) }

    var body: some View {
        ZStack(alignment: .leading) {
            Color.clear
                .modifier(PanelSliderClearGlass())
                .overlay {
                    Capsule().strokeBorder(.black.opacity(lightBaseCoverage * 0.16), lineWidth: 0.65)
                        .allowsHitTesting(false)
                }
                .frame(height: trackHeight)
                .overlay {
                    PanelSliderStarlight(reduced: reduced || !enabled,
                                         active: hovered || dragging,
                                         engaged: dragging || focused,
                                         dragging: dragging, progress: progress)
                        .frame(height: trackHeight)
                        .mask {
                            Rectangle()
                                .frame(width: travel * progress + knobSize.width / 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .clipShape(Capsule())
                        .opacity(progress > 0 ? 1 : 0)
                        .allowsHitTesting(false)
                }
                .mask {
                    Canvas { context, size in
                        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
                        let center = CGPoint(x: travel * progress + knobSize.width / 2,
                                             y: size.height / 2 + lift)
                        let transform = CGAffineTransform(translationX: center.x, y: center.y)
                            .rotated(by: angle)
                            .scaledBy(x: scaleX, y: scaleY)
                            .translatedBy(x: -knobSize.width / 2, y: -knobSize.height / 2)
                        // 一物理像素覆盖抗锯齿交界，避免快拖时出现细小色边。
                        let guardBand = 1 / max(displayScale, 1)
                        let rect = CGRect(origin: .zero, size: knobSize).insetBy(dx: -guardBand, dy: -guardBand)
                        let cutout = Path(roundedRect: rect, cornerRadius: knobSize.height / 2 + guardBand)
                            .applying(transform)
                        context.blendMode = .destinationOut
                        context.fill(cutout, with: .color(.white))
                    }
                }
            Color.clear
                .modifier(PanelSliderClearGlass(drawsBorder: false))
                .overlay {
                    // 无色反光随牵引方向偏移，玻璃本体保持清透。
                    Capsule().fill(LinearGradient(stops: [
                        .init(color: .white.opacity(0.24), location: 0),
                        .init(color: .clear, location: 0.38),
                        .init(color: .clear, location: 0.72),
                        .init(color: .black.opacity(0.045), location: 1)
                    ], startPoint: UnitPoint(x: 0.25 + direction * 0.25, y: 0),
                       endPoint: UnitPoint(x: 0.75 + direction * 0.15, y: 1)))
                        .opacity(min(max(pressure, 0), 1))
                        .allowsHitTesting(false)
                }
                .overlay {
                    Capsule().strokeBorder(LinearGradient(colors: [
                        .white.opacity(focused ? 0.72 : hovered || dragging ? 0.58 : 0.38),
                        .black.opacity(lightBaseCoverage * 0.32)
                    ], startPoint: .top, endPoint: .bottom), lineWidth: focused ? 0.9 : 0.65)
                        .allowsHitTesting(false)
                }
                .frame(width: knobSize.width, height: knobSize.height)
                .scaleEffect(x: scaleX, y: scaleY)
                .rotationEffect(.radians(Double(angle)))
                .offset(x: travel * progress, y: lift)
        }
        .transaction { $0.animation = nil }
    }
}

/// 专用于通透滑条：不使用 palette 染色，轨道与滑钮始终为 clear 玻璃。
private struct PanelSliderClearGlass: ViewModifier {
    var drawsBorder = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        Group {
            if reduceTransparency {
                content.background(Capsule().fill(Color(white: 0.94)))
            } else if #available(macOS 26.0, *) {
                content.glassEffect(Glass.clear, in: Capsule())
            } else {
                content.background { PanelMaterial().clipShape(Capsule()) }
            }
        }
        .overlay {
            if drawsBorder {
                Capsule().strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.78), .white.opacity(0.14), .white.opacity(0.44)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.65)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// 蓝紫与冰青交织在玻璃内部，珠光细线与星点缓慢流动；减少动态效果时静止。
private struct PanelSliderStarlight: View {
    let reduced: Bool
    let active: Bool
    let engaged: Bool
    let dragging: Bool
    let progress: Double
    @StateObject private var particleClock = PanelSliderParticleClock()
    private let champagneGold = Color(red: 1, green: 0.79, blue: 0.38)
    private let paleGold = Color(red: 1, green: 0.87, blue: 0.58)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduced)) { timeline in
            let time = reduced ? 0 : timeline.date.timeIntervalSinceReferenceDate
            let particleTime = reduced ? 0 : particleClock.phase(at: timeline.date.timeIntervalSinceReferenceDate)
            Canvas { context, size in
                guard size.width > 0, size.height > 0 else { return }
                drawColorField(context: &context, size: size, time: time)
                let wake = reduced ? 0 : particleClock.wake(at: timeline.date.timeIntervalSinceReferenceDate)
                let feedback = reduced ? 0 : particleClock.feedback(at: timeline.date.timeIntervalSinceReferenceDate)
                let goldBurst = reduced ? 0 : particleClock.dragActivity(at: timeline.date.timeIntervalSinceReferenceDate)
                drawFlowDust(context: &context, size: size, time: particleTime, wake: wake, feedback: feedback,
                             goldBurst: goldBurst)
                // 固定粒子身份：拖动时新增的金星只淡入淡出，位置不会重新随机。
                for index in 0..<526 {
                    let extraGold = index >= 286
                    if extraGold && goldBurst < 0.002 { continue }
                    let seed = Double(index)
                    // 金色分布由固定种子决定；少数大亮星用浅金，细星尘用香槟金。
                    let isGold = extraGold || (index % 31 == 0 ? index % 62 == 0 : random(seed + 911) < 0.22)
                    let starTint = isGold ? (!extraGold && index % 31 == 0 ? paleGold : champagneGold) : Color.white
                    let base = random(seed + 1)
                    let direction = random(seed + 71) < 0.5 ? -1.0 : 1.0
                    let rate = 0.24 + random(seed + 137) * 0.83
                    let angle = random(seed + 293) * .pi * 2
                    // 每颗星点有独立速度、相位与回转尺度；反射边界避免堆在槽边。
                    let drift = (0.025 + random(seed + 409) * 0.055) * sin(particleTime * rate * direction + angle)
                              + 0.026 * sin(particleTime * (rate * 1.73) - angle * 2.1)
                    let rawU = base + drift
                    let front = (size.width - 32) * progress / size.width
                    let nearKnob = exp(-pow((rawU - front) / 0.15, 2))
                    let displaced = rawU + wake * nearKnob * (0.65 + 0.65 * cos(angle + particleTime * 0.9))
                    let u = reflected(displaced)
                    let v = reflected(0.5 + 0.32 * sin(particleTime * rate * 0.83 + angle * 1.7)
                                          + 0.19 * sin(particleTime * rate * 1.31 - angle)
                                          + wake * nearKnob * 3.2 * sin(angle + particleTime * 1.1))
                    let point = CGPoint(x: 2 + u * max(size.width - 4, 1),
                                        y: 1.5 + v * max(size.height - 3, 1))
                    let pulse = reduced ? 0.75 : 0.68 + 0.32 * sin(particleTime * (0.65 + rate) + angle)
                    let density = extraGold ? 0.62 : index % 31 == 0 ? 1.0 : index % 7 == 0 ? 0.78 : 0.56
                    let presence = extraGold ? goldBurst * (0.55 + 0.45 * random(seed + 947)) : 1
                    let opacity = min(1, ((active || engaged) ? 0.95 : 0.80) * pulse
                                            + nearKnob * feedback * 0.55) * density * presence
                    let radius: CGFloat = extraGold ? (index % 9 == 0 ? 0.32 : 0.24) :
                        index % 31 == 0 ? 0.60 : index % 7 == 0 ? 0.38 : 0.24
                    let halo = radius * (3.0 + nearKnob * feedback * 1.5)
                    let core = Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius,
                                                     width: radius * 2, height: radius * 2))
                    // 少数星点有微小光晕，细尘保持锐利，避免密度增加后蒙上一层白雾。
                    if index % 7 == 0 || nearKnob * feedback > 0.3 {
                        context.fill(Path(ellipseIn: CGRect(x: point.x - halo, y: point.y - halo,
                                                            width: halo * 2, height: halo * 2)),
                                     with: .radialGradient(Gradient(colors: [starTint.opacity(opacity * 0.24), .clear]),
                                                           center: point, startRadius: 0, endRadius: halo))
                    }
                    context.fill(core, with: .color(starTint.opacity(opacity)))
                    if !extraGold && index % 31 == 0 {
                        let ray: CGFloat = 1.15 + nearKnob * feedback * 0.45
                        var rays = Path()
                        rays.move(to: CGPoint(x: point.x - ray, y: point.y))
                        rays.addLine(to: CGPoint(x: point.x + ray, y: point.y))
                        rays.move(to: CGPoint(x: point.x, y: point.y - ray * 1.2))
                        rays.addLine(to: CGPoint(x: point.x, y: point.y + ray * 1.2))
                        context.stroke(rays, with: .color(starTint.opacity(opacity * 0.85)),
                                       style: StrokeStyle(lineWidth: 0.35, lineCap: .round))
                    }
                }
            }
        }
        .onChange(of: engaged, initial: true) { _, _ in
            particleClock.setInteraction(engaged: engaged, dragging: dragging)
        }
        .onChange(of: dragging, initial: true) { _, _ in
            particleClock.setInteraction(engaged: engaged, dragging: dragging)
        }
        .onChange(of: progress, initial: true) { _, progress in particleClock.move(to: progress, dragging: dragging) }
        .accessibilityHidden(true)
    }

    private func random(_ seed: Double) -> Double {
        let value = sin(seed * 127.1 + 311.7) * 43758.5453
        return value - floor(value)
    }

    private func reflected(_ value: Double) -> Double {
        let wrapped = value - floor(value / 2) * 2
        return wrapped <= 1 ? wrapped : 2 - wrapped
    }

    private func drawFlowDust(context: inout GraphicsContext, size: CGSize, time: Double, wake: Double, feedback: Double,
                              goldBurst: Double) {
        let front = (size.width - 32) * progress
        // 短小流光散成星点簇，方向各异；近滑钮的星尘随拖动扬起。
        for index in 0..<80 {
            let extraGold = index >= 48
            if extraGold && goldBurst < 0.002 { continue }
            let seed = Double(index + 701)
            let rate = 0.3 + random(seed) * 0.9
            let phase = random(seed + 17) * .pi * 2
            let x = size.width * reflected(random(seed + 31) + 0.06 * sin(time * rate + phase))
            let y = 1.5 + (size.height - 3) * reflected(0.5 + 0.39 * sin(time * rate * 0.71 - phase))
            let response = exp(-pow((x - front) / 42, 2))
            let angle = phase + 1.8 * sin(time * rate * 0.63 + phase)
            let length = 0.8 + random(seed + 43) * 1.4 + response * feedback * 1.8
            let point = CGPoint(x: x + wake * response * 65, y: y)
            let opacity = (0.20 + 0.16 * (0.5 + 0.5 * sin(time * rate + phase)) + response * feedback * 0.30)
                * (extraGold ? goldBurst : 1)
            var spark = Path()
            spark.move(to: point)
            spark.addLine(to: CGPoint(x: point.x + cos(angle) * length, y: point.y + sin(angle) * length))
            let tint = extraGold || random(seed + 911) < 0.22 ? champagneGold : Color.white
            context.stroke(spark, with: .color(tint.opacity(opacity)),
                           style: StrokeStyle(lineWidth: 0.40, lineCap: .round))
        }
        // 无色光脉冲只在滑钮旁短暂出现，反馈强度来自实际位移，反向拖动也有响应。
        if feedback > 0.005 {
            let center = CGPoint(x: front - 5, y: size.height * 0.5)
            let rect = CGRect(x: front - 43, y: 0, width: 48, height: size.height)
            context.fill(Path(rect), with: .radialGradient(
                Gradient(colors: [.white.opacity(feedback * 0.22), .white.opacity(feedback * 0.05), .clear]),
                center: center, startRadius: 0, endRadius: 35))
            let ripple = Path(ellipseIn: CGRect(x: front - 18 - feedback * 8, y: -2,
                                               width: 30 + feedback * 10, height: size.height + 4))
            context.stroke(ripple, with: .color(.white.opacity(feedback * 0.38)), lineWidth: 0.65)
        }
    }

    private func drawColorField(context: inout GraphicsContext, size: CGSize, time: Double) {
        let rect = CGRect(origin: .zero, size: size)
        let width = max(24, (size.width - 32) * progress)
        let phase = time * 0.36
        let blue = Color(red: 0.04, green: 0.42, blue: 1)
        let periwinkle = Color(red: 0.34, green: 0.20, blue: 1)
        let violet = Color(red: 0.58, green: 0.08, blue: 0.98)
        // 保留玻璃透底，使用更纯的色相而不是靠厚重实色提高亮度。
        context.fill(Path(rect), with: .linearGradient(
            Gradient(colors: [blue.opacity(0.86), periwinkle.opacity(0.80), violet.opacity(0.86)]),
            startPoint: .zero, endPoint: CGPoint(x: width, y: size.height * 0.45)))

        // 交织色场收轻，避免大面积叠色遮住底层玻璃。
        let fields: [(Double, Double, Color)] = [
            (0.08 + progress * 0.22 + 0.06 * sin(phase * 0.7), 0.9, Color(red: 0.02, green: 0.85, blue: 1)),
            (0.25 + progress * 0.34 + 0.08 * sin(phase * 0.6 + 1.5), 0.1, Color(red: 0.72, green: 0.16, blue: 1)),
            (0.50 + progress * 0.28 + 0.07 * sin(phase * 0.8 + 3), 0.85, Color(red: 0.04, green: 0.65, blue: 1))
        ]
        var light = context
        light.blendMode = .normal
        for (x, y, color) in fields {
            let center = CGPoint(x: width * x, y: size.height * y)
            light.fill(Path(rect), with: .radialGradient(
                Gradient(colors: [color.opacity(0.44), color.opacity(0.12), .clear]),
                center: center, startRadius: 0, endRadius: width * 0.34))
        }

        // 细窄有色色带交叠，少量亮线保留玻璃内部反光。
        for index in 0..<3 {
            let offset = Double(index) * 1.8
            let y0 = size.height * (0.5 + 0.32 * sin(phase + offset))
            let y1 = size.height * (0.5 + 0.38 * sin(phase * 0.8 + offset + 2))
            var ribbon = Path()
            ribbon.move(to: CGPoint(x: -12, y: y0))
            ribbon.addCurve(to: CGPoint(x: width + 12, y: y1),
                control1: CGPoint(x: width * 0.33, y: size.height * (index == 1 ? 1.6 : -0.5)),
                control2: CGPoint(x: width * 0.67, y: size.height * (index == 1 ? -0.5 : 1.6)))
            var glow = context
            glow.blendMode = .normal
            glow.addFilter(.blur(radius: 0.65))
            let color = index == 1 ? Color(red: 0.04, green: 0.91, blue: 1) : Color(red: 0.66, green: 0.25, blue: 1)
            glow.stroke(ribbon, with: .color(color.opacity(0.26)), lineWidth: 2.8)
            context.stroke(ribbon, with: .color(.white.opacity(index == 1 ? 0.06 : 0.035)),
                           style: StrokeStyle(lineWidth: 0.55, lineCap: .round))
        }
        context.fill(Path(rect), with: .linearGradient(
            Gradient(stops: [.init(color: .white.opacity(0.025), location: 0),
                             .init(color: .clear, location: 0.22),
                             .init(color: Color(red: 0.12, green: 0.08, blue: 0.40).opacity(0.015), location: 1)]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
    }
}

/// 时间积分保持光点位置连续；选中时平滑提速，拖动尾流按方向自然衰减。
private final class PanelSliderParticleClock: ObservableObject {
    private var anchorTime = Date.timeIntervalSinceReferenceDate
    private var anchorPhase = 0.0
    private var sourceSpeed = 1.0
    private var targetSpeed = 1.0
    private var rampDuration = 0.40
    private var dragTime = Date.timeIntervalSinceReferenceDate
    private var dragSource = 0.0
    private var dragTarget = 0.0
    private var lastProgress: Double?
    private var wakeTime = Date.timeIntervalSinceReferenceDate
    private var wakeStrength = 0.0
    private var wakeSource = 0.0
    private var feedbackSource = 0.0
    private var feedbackStrength = 0.0

    func phase(at time: Double) -> Double {
        let elapsed = max(0, time - anchorTime)
        let u = min(elapsed / rampDuration, 1)
        let integratedRamp = rampDuration * (u * u * u - 0.5 * u * u * u * u)
        let ramp = sourceSpeed * min(elapsed, rampDuration) + (targetSpeed - sourceSpeed) * integratedRamp
        return anchorPhase + ramp + targetSpeed * max(0, elapsed - rampDuration)
    }

    func setInteraction(engaged: Bool, dragging: Bool) {
        let now = Date.timeIntervalSinceReferenceDate
        let nextDragTarget = dragging ? 1.0 : 0.0
        if dragTarget != nextDragTarget {
            dragSource = dragActivity(at: now)
            dragTarget = nextDragTarget
            dragTime = now
        }
        let speed = dragging ? 7.2 : engaged ? 3.2 : 1.0
        guard speed != targetSpeed else { return }
        let u = min(max((now - anchorTime) / rampDuration, 0), 1)
        anchorPhase = phase(at: now)
        sourceSpeed += (targetSpeed - sourceSpeed) * u * u * (3 - 2 * u)
        targetSpeed = speed
        anchorTime = now
        rampDuration = dragging ? 0.14 : 0.40
    }

    func dragActivity(at time: Double) -> Double {
        let duration = dragTarget > dragSource ? 0.10 : 0.45
        let u = min(max((time - dragTime) / duration, 0), 1)
        return dragSource + (dragTarget - dragSource) * u * u * (3 - 2 * u)
    }

    func move(to progress: Double, dragging: Bool) {
        let now = Date.timeIntervalSinceReferenceDate
        if let lastProgress, dragging, abs(progress - lastProgress) > 0.00001 {
            wakeSource = wake(at: now)
            feedbackSource = feedback(at: now)
            wakeStrength = min(max(wakeSource + (progress - lastProgress) * 2.2, -0.09), 0.09)
            feedbackStrength = min(feedbackSource + abs(progress - lastProgress) * 8, 1)
            wakeTime = now
        }
        lastProgress = progress
    }

    func wake(at time: Double) -> Double {
        let elapsed = max(0, time - wakeTime)
        let ramp = exp(-elapsed / 0.05)
        return wakeSource * ramp + wakeStrength * exp(-elapsed / 0.42) * (1 - ramp)
    }

    func feedback(at time: Double) -> Double {
        let elapsed = max(0, time - wakeTime)
        let ramp = exp(-elapsed / 0.045)
        return feedbackSource * ramp + feedbackStrength * exp(-elapsed / 0.30) * (1 - ramp)
    }
}

/// 开机启动开关：保留 Toggle 的标签与无障碍语义，外观换成面板内的滑动开关。
private struct PanelSwitchToggleStyle: ToggleStyle {
    let palette: PanelPalette

    func makeBody(configuration: Configuration) -> some View {
        PanelSwitch(configuration: configuration, palette: palette)
    }
}

private struct PanelSwitch: View {
    let configuration: ToggleStyleConfiguration
    let palette: PanelPalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @PanelState private var isHovered = false

    var body: some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 9) {
                configuration.label
                ZStack {
                    PanelGlassSurface(palette: palette, cornerRadius: 10,
                                      tint: configuration.isOn ? palette.accent : .white,
                                      selected: configuration.isOn)
                        .overlay {
                            Capsule().strokeBorder(palette.accent.opacity(isHovered ? 0.65 : 0.15),
                                                   lineWidth: isHovered ? 1 : 0.5)
                                .allowsHitTesting(false)
                        }
                    PanelGlassSurface(palette: palette, cornerRadius: 8, isControl: true)
                        .frame(width: 16, height: 16)
                        .scaleEffect(isHovered && !reduceMotion ? 1.10 : 1)
                        .offset(x: configuration.isOn ? 12 : -12)
                }
                .frame(width: 44, height: 20)
                .animation(reduceMotion ? nil : .spring(duration: 0.29, bounce: 0.24), value: configuration.isOn)
                .animation(reduceMotion ? nil : .smooth(duration: 0.18, extraBounce: 0), value: isHovered)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PanelPressButtonStyle())
        .accessibilityAddTraits(.isToggle)
        .onHover { isHovered = $0 }
    }
}

/// 选中与悬停底板沿用卡片的玻璃切边。
private struct PanelSegmentGlassPlate: View {
    let palette: PanelPalette
    let selected: Bool

    var body: some View {
        Color.clear
            .modifier(PanelGlassStyle(palette: palette, cornerRadius: 6,
                                      selected: selected, kind: .plate))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct PanelSegmentOptionStyle: ButtonStyle {
    let palette: PanelPalette
    let selected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @PanelState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                PanelSegmentGlassPlate(palette: palette, selected: false)
                    .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
                    .opacity(hovered && !selected ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered && !selected)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
            }
            .onHover { hovered = $0 }
    }
}

private struct PanelSegmentedControl<Value: Equatable>: View {
    @Binding var selection: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let options: [(Value, String)]
    let label: String
    let palette: PanelPalette
    var optionHelp: ((Value) -> String)? = nil
    var optionIdentifier: ((Value) -> String)? = nil

    var body: some View {
        HStack(spacing: 3) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let selected = selection == option.0
                Button { selection = option.0 } label: {
                    Text(option.1)
                        .font(.system(size: 11, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? palette.primary : palette.secondary)
                        .transaction { $0.animation = nil }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PanelSegmentOptionStyle(palette: palette, selected: selected))
                .help(optionHelp?(option.0) ?? option.1)
                .accessibilityLabel("\(label)，\(option.1)")
                .accessibilityValue(selected ? "已选择" : "未选择")
                .accessibilityIdentifier(optionIdentifier?(option.0) ?? "\(label).\(index)")
            }
        }
        .background {
            GeometryReader { geometry in
                if let selectedIndex = options.firstIndex(where: { $0.0 == selection }) {
                    let slotWidth = max(0, (geometry.size.width - CGFloat(options.count - 1) * 3) / CGFloat(options.count))
                    PanelSegmentGlassPlate(palette: palette, selected: true)
                        .frame(width: slotWidth, height: geometry.size.height)
                        .offset(x: CGFloat(selectedIndex) * (slotWidth + 3))
                        .animation(reduceMotion ? nil : .spring(duration: 0.29, bounce: 0.23), value: selection)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .padding(3)
        .modifier(PanelGlassStyle(palette: palette, cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// 高通透时保留 AppKit 弹窗玻璃的底色，箭头与正文共用同一材质。
/// 降低通透度时，逐渐显露跟随系统外观的底材。
struct PanelWindowSurface: View {
    @ObservedObject var preferences: Preferences
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var transparency: Double {
        Preferences.normalizedPanelTransparency(preferences.panelTransparency)
    }
    var body: some View {
        Group {
            if reduceTransparency {
                PanelPalette(transparency: 0, colorScheme: colorScheme).surface
            } else if #available(macOS 26.0, *) {
                PanelBackdrop(transparency: transparency, colorScheme: colorScheme)
            } else {
                PanelMaterial().overlay {
                    PanelBackdrop(transparency: transparency, colorScheme: colorScheme)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// 原生弹窗承担采样，底色根据外观从低通透的柔和基底过渡到透光。
private struct PanelBackdrop: View {
    let transparency: Double
    let colorScheme: ColorScheme

    static func coverage(at transparency: Double) -> Double {
        pow(1 - min(max(transparency, 0), 1), 1.35)
    }

    var body: some View {
        let dark = colorScheme == .dark
        let coverage = Self.coverage(at: transparency)
        let base = dark ? Color(red: 0.21, green: 0.225, blue: 0.25)
                        : Color(red: 0.977, green: 0.978, blue: 0.979)
        let depth = dark ? Color(red: 0.15, green: 0.16, blue: 0.18)
                         : Color(red: 0.945, green: 0.949, blue: 0.953)
        LinearGradient(stops: [
            .init(color: base.opacity(coverage + (1 - coverage) * (dark ? 0.08 : 0.19)), location: 0),
            .init(color: base.opacity(coverage + (1 - coverage) * (dark ? 0.12 : 0.10)), location: 0.54),
            .init(color: depth.opacity(coverage * 0.92 + (1 - coverage) * (dark ? 0.17 : 0.08)), location: 1)
        ], startPoint: .topLeading, endPoint: .bottomTrailing)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct PanelMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = PanelMaterialView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private final class PanelMaterialView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 迷你曲线：百分比固定量程，网速跟随峰值；上传使用虚线以便区分两条趋势。
struct Sparkline: View {
    let series: [[Double]]
    let colors: [Color]
    let upperBound: Double?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let bound = resolvedBound
            ZStack {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: size.height - 0.5))
                    path.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
                }
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                if let first = series.first, first.count > 1 {
                    areaPath(first, in: size, bound: bound)
                        .fill(LinearGradient(colors: [colors.first?.opacity(0.085) ?? .clear, .clear],
                                             startPoint: .top, endPoint: .bottom))
                }
                ForEach(Array(series.enumerated()), id: \.offset) { index, values in
                    linePath(values, in: size, bound: bound)
                        .stroke(colors.isEmpty ? .clear : colors[min(index, colors.count - 1)],
                                style: StrokeStyle(lineWidth: 1.65, lineCap: .round,
                                                   lineJoin: .round, dash: index == 0 ? [] : [3, 2]))
                }
            }
        }
    }

    private var resolvedBound: Double {
        if let upperBound, upperBound > 0 { return upperBound }
        let peak = series.flatMap { $0 }.filter { $0.isFinite }.max() ?? 0
        return max(peak * 1.2, 1024)
    }
    private func points(_ values: [Double], in size: CGSize, bound: Double) -> [CGPoint] {
        let step = values.count > 1 ? size.width / CGFloat(values.count - 1) : 0
        return values.enumerated().map { index, value in
            let normalized = value.isFinite ? min(max(value / bound, 0), 1) : 0
            return CGPoint(x: CGFloat(index) * step,
                           y: size.height - CGFloat(normalized) * max(size.height - 2, 0) - 1)
        }
    }
    private func linePath(_ values: [Double], in size: CGSize, bound: Double) -> Path {
        var path = Path()
        let pts = points(values, in: size, bound: bound)
        guard let first = pts.first else { return path }
        path.move(to: first)
        if pts.count == 1 { path.addLine(to: CGPoint(x: first.x + 0.6, y: first.y)) }
        else { for point in pts.dropFirst() { path.addLine(to: point) } }
        return path
    }
    private func areaPath(_ values: [Double], in size: CGSize, bound: Double) -> Path {
        var path = linePath(values, in: size, bound: bound)
        let pts = points(values, in: size, bound: bound)
        guard let first = pts.first, let last = pts.last else { return path }
        path.addLine(to: CGPoint(x: last.x, y: size.height))
        path.addLine(to: CGPoint(x: first.x, y: size.height))
        path.closeSubpath()
        return path
    }
}

extension NSColor {
    var swiftUIColor: Color { Color(nsColor: self) }
}
