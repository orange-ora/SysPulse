import AppKit
import SwiftUI
import QuartzCore
import ObjectiveC
import ServiceManagement

// 本文件只编译进隔离 probe。系统偏好不会改变；该替换只影响当前进程的读取。
private var probeReducedMotion = false
private var probeReducedTransparency = false
extension NSWorkspace {
    @objc func panelProbeReducedMotion() -> Bool { probeReducedMotion }
    @objc func panelProbeReducedTransparency() -> Bool { probeReducedTransparency }
}

private var nativeChecks: [String] = []
private var nativeNotes: [String] = []
private var geometryRecords: [[String: Any]] = []
private var originalMotion: Bool = false
private var originalTransparency: Bool = false

@MainActor
private func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    guard condition() else { fail(name) }
    nativeChecks.append(name)
    print("PASS [native \(nativeChecks.count)]: \(name)")
    fflush(stdout)
}

@MainActor
private func settle(_ seconds: Double = 0.30) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

@MainActor
private func click(_ view: NSView, _ point: NSPoint) {
    guard let window = view.window else { fail("local click without window") }
    let local = view.convert(point, to: nil)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        guard let event = NSEvent.mouseEvent(with: type, location: local, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { fail("local native mouse event") }
        app.sendEvent(event)
    }
}

@MainActor
private func hover(_ view: NSView, _ point: NSPoint) {
    guard let window = view.window else { fail("hover without window") }
    let screen = window.convertPoint(toScreen: view.convert(point, to: nil))
    let top = NSScreen.screens.first?.frame.maxY ?? 0
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
            mouseCursorPosition: CGPoint(x: screen.x, y: top - screen.y), mouseButton: .left)?.post(tap: .cghidEventTap)
}

@MainActor
private func nativeTrackingEvent(_ view: NSView, _ point: NSPoint) {
    guard let window = view.window,
          let event = NSEvent.mouseEvent(with: .mouseMoved, location: view.convert(point, to: nil), modifierFlags: [],
              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
              context: nil, eventNumber: 1, clickCount: 0, pressure: 0) else { fail("native tracking event") }
    view.mouseEntered(with: event)
    view.mouseMoved(with: event)
}

/// 真实指针悬停前后比较同一控件的局部像素；只断言渲染结果变化，不断言动效的具体数值。
/// 坐标为宿主视图坐标（翻转，y 从顶部算起），与 press 的坐标体系一致。
///
/// `quiet` 是同一页面上一块不受该控件影响的区域。
/// 没有这条对照，`diff > 0` 可能只是整页重绘、光标闪烁或别的控件在动。
private var nativeGlassPixelTolerance: Double {
    // 原生玻璃重新采样时，允许远处区域平均每通道不到 0.064 个 8-bit 色阶的变化。
    if #available(macOS 26.0, *), !probeReducedTransparency { return 0.00025 }
    return 0
}

@MainActor
private func verifyHover(_ tag: String, _ name: String, at point: NSPoint, region: NSRect,
                         quiet: NSRect, host: NSView) async {
    // 星点在普通模式持续流动，悬停与复原只比较滑钮上沿（16pt 轨道从 y=291 开始）。
    // 此处仍要求真实悬停变化和静态复原，不能用粒子本身的运动冒充反馈。
    let comparisonRegion = name == "slider" && !probeReducedMotion
        ? NSRect(x: 14 + 300 * CGFloat(preferences.panelTransparency) - 3,
                 y: 285, width: 38, height: 5)
        : region
    hover(host, NSPoint(x: -20, y: 390))
    await settle()
    let neutral = bodyBitmap(host, name: tag + "-" + name + "-neutral")
    hover(host, point)
    await settle(0.5)
    save(host, name: tag + "-" + name + "-hover-native")
    let hovered = bodyBitmap(host, name: tag + "-" + name + "-hover")
    let diff = difference(neutral, hovered, rect: comparisonRegion, size: host.bounds.size)
    let quietDiff = difference(neutral, hovered, rect: quiet, size: host.bounds.size)
    print("PIXELS \(tag) \(name): hover=\(diff) quiet=\(quietDiff)")
    check(diff > 0.0001, tag + " " + name + " actual pointer hover produces a visible change")
    check(quietDiff <= nativeGlassPixelTolerance,
          tag + " " + name + " hover leaves the page's unrelated region visually stationary")
    check(darkFraction(hovered, rect: region, size: host.bounds.size) < 0.10,
          tag + " " + name + " hover preserves a light glass surface without black compositing blocks")
    hover(host, NSPoint(x: -20, y: 390))
    // 等图标与切边的弹簧回落后，再比较静止图像。
    await settle(0.55)
    let restored = bodyBitmap(host, name: tag + "-" + name + "-restored")
    let restoreDiff = difference(neutral, restored, rect: comparisonRegion, size: host.bounds.size)
    print("PIXELS \(tag) \(name): restored=\(restoreDiff)")
    check(restoreDiff < 0.002,
          tag + " " + name + " glass returns to its idle rendering after pointer exit")
}

/// 用真实鼠标分别触碰四边与四角，检查单张玻璃的方向响应、回落与固定几何。
@MainActor
private func verifyMagneticEdges(_ tag: String, reduced: Bool, panel: PanelContentController, host: NSView) async {
    let bounds = host.bounds
    let natural = panel.naturalContentSize
    let card = NSRect(x: 14, y: 86.5, width: 162, height: 136)
    let region = card.insetBy(dx: -2, dy: -2)
    let quiet = NSRect(x: 210, y: 260, width: 60, height: 30)
    hover(host, NSPoint(x: -20, y: 390))
    await settle(0.55)
    let idle = bodyBitmap(host, name: tag + "-magnet-idle")
    var first: NSBitmapImageRep?
    for (name, point) in [("top", NSPoint(x: card.midX, y: card.minY + 4)),
                          ("bottom", NSPoint(x: card.midX, y: card.maxY - 4)),
                          ("left", NSPoint(x: card.minX + 4, y: card.midY)),
                          ("right", NSPoint(x: card.maxX - 4, y: card.midY)),
                          ("top-left", NSPoint(x: card.minX + 8, y: card.minY + 8)),
                          ("top-right", NSPoint(x: card.maxX - 8, y: card.minY + 8)),
                          ("bottom-left", NSPoint(x: card.minX + 8, y: card.maxY - 8)),
                          ("bottom-right", NSPoint(x: card.maxX - 8, y: card.maxY - 8))] {
        hover(host, point)
        await settle(0.5)
        let rendered = bodyBitmap(host, name: tag + "-magnet-" + name)
        check(darkFraction(rendered, rect: region, size: bounds.size) < 0.10,
              tag + " magnetic " + name + " keeps native glass free of black blocks")
        let quietDiff = difference(idle, rendered, rect: quiet, size: bounds.size)
        print("MAGNET-QUIET \(tag) \(name): \(quietDiff)")
        check(quietDiff <= nativeGlassPixelTolerance,
              tag + " magnetic " + name + " leaves neighboring cards visually stationary")
        check(difference(idle, rendered, rect: region, size: bounds.size) > 0.0001,
              tag + " magnetic " + name + " actually activates hover within the visible card edge")
        if let first {
            let diff = difference(first, rendered, rect: region, size: bounds.size)
            print("MAGNET-PIXELS \(tag) \(name): directional=\(diff) reduced=\(reduced)")
            check(reduced ? diff < 0.002 : diff > 0.0001,
                  tag + " magnetic " + name + (reduced ? " stays centered with reduced motion" : " responds to its pointer edge"))
        } else {
            first = rendered
        }
        hover(host, NSPoint(x: -20, y: 390))
        await settle(0.55)
    }
    let restored = bodyBitmap(host, name: tag + "-magnet-restored")
    check(difference(idle, restored, rect: region, size: bounds.size) < 0.002,
          tag + " all-edge magnetic sequence returns to the original single surface")
    check(host.bounds == bounds && panel.naturalContentSize == natural,
          tag + " all-edge magnetic sequence keeps layout and hit bounds fixed")
    // 最左缘仍接受真实点击；视觉向外拉动不能让原来的命中边缘失效。
    click(host, NSPoint(x: 16, y: 146))
    await settle()
    check(panel.naturalContentSize.height > natural.height + 40,
          tag + " magnetic card original edge still opens detail on click")
    click(host, NSPoint(x: 16, y: 146))
    await settle()
    check(abs(panel.naturalContentSize.height - natural.height) < 0.5,
          tag + " magnetic card edge click can collapse detail again")
}

@MainActor
private func verifyOverviewControls(_ tag: String, panel: PanelContentController, host: NSView) async {
    let bounds = host.bounds
    let natural = panel.naturalContentSize
    let footerY = bounds.height - 28.5
    let togglesY = bounds.height - 81
    hover(host, NSPoint(x: -20, y: 390))
    await settle(0.55)
    let idle = bodyBitmap(host, name: tag + "-overview-controls-idle")
    for (name, point, region) in [
        ("header", NSPoint(x: 248, y: 37), NSRect(x: 14, y: 14, width: 332, height: 56)),
        ("footer", NSPoint(x: 230, y: footerY), NSRect(x: 14, y: footerY - 14, width: 332, height: 28))
    ] {
        hover(host, point)
        await settle(0.5)
        let hovered = bodyBitmap(host, name: tag + "-" + name + "-blank-hover")
        check(difference(idle, hovered, rect: region, size: bounds.size) <= nativeGlassPixelTolerance,
              tag + " " + name + " blank space stays flat and still on hover")
    }

    let quiet = NSRect(x: 30, y: 160, width: 60, height: 34)
    await verifyHover(tag, "gear", at: NSPoint(x: 324, y: 43),
                      region: NSRect(x: 305, y: 24, width: 38, height: 38), quiet: quiet, host: host)
    await verifyHover(tag, "refresh", at: NSPoint(x: 77, y: footerY),
                      region: NSRect(x: 17, y: footerY - 12, width: 137, height: 24), quiet: quiet, host: host)
    await verifyHover(tag, "quit", at: NSPoint(x: 324, y: footerY),
                      region: NSRect(x: 292, y: footerY - 12, width: 54, height: 24), quiet: quiet, host: host)
    await verifyHover(tag, "menu-network", at: NSPoint(x: 89, y: togglesY),
                      region: NSRect(x: 62, y: togglesY - 11, width: 63, height: 22),
                      quiet: NSRect(x: 136, y: togglesY - 11, width: 61, height: 22), host: host)
    let wasShown = preferences.showNetwork
    click(host, NSPoint(x: 89, y: togglesY))
    await settle()
    check(preferences.showNetwork != wasShown, tag + " shared track network button changes its preference")
    click(host, NSPoint(x: 89, y: togglesY))
    await settle()
    check(preferences.showNetwork == wasShown, tag + " same button restores the preference")
    check(host.bounds == bounds && panel.naturalContentSize == natural,
          tag + " overview controls retain layout during hover and toggle")
}

@MainActor
private func detailFrames(_ name: String, panel: PanelContentController, host: NSView,
                          action: () -> Void) async -> [[String: Double]] {
    guard let window = host.window else { fail("detail animation without window") }
    var frames: [[String: Double]] = []
    func record() {
        frames.append(["body": panel.naturalContentSize.height, "window": window.frame.height,
                       "top": window.frame.maxY, "width": window.frame.width])
    }
    record()
    action()
    for _ in 0..<36 { await settle(0.01); record() }
    try! JSONSerialization.data(withJSONObject: frames, options: [.prettyPrinted, .sortedKeys])
        .write(to: output.appendingPathComponent(name + "-frames.json"))
    return frames
}

@MainActor
private func verifyDetailFrames(_ frames: [[String: Double]], name: String, reduced: Bool) {
    let start = frames.first!["window"]!
    let end = frames.last!["window"]!
    let low = min(start, end)
    let high = max(start, end)
    let interior = Set(frames.compactMap { frame -> Double? in
        let height = frame["window"]!
        return height > low + 1 && height < high - 1 ? height : nil
    })
    check(reduced ? interior.isEmpty : interior.count >= 3,
          name + (reduced ? " respects reduced motion without spatial interpolation" : " changes real native height through multiple intermediate frames"))
    // 原生 NSPopover 把半点正文高度取整为窗口尺寸，上沿最多相差 1pt。
    check(frames.allSatisfy { abs($0["top"]! - frames.first!["top"]!) <= 1 &&
                              abs($0["width"]! - frames.first!["width"]!) < 1 },
          name + " keeps the native arrow edge and width fixed")
    let direction = end > start ? 1.0 : -1.0
    check(zip(frames, frames.dropFirst()).allSatisfy { ($1["window"]! - $0["window"]!) * direction >= -0.5 },
          name + " moves continuously without a reverse height jump")
}

@MainActor
private func allViews(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(allViews) }

private func allLayers(_ layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(allLayers) }

@MainActor
private func bodyBitmap(_ view: NSView, name: String) -> NSBitmapImageRep {
    view.layoutSubtreeIfNeeded()
    guard CGPreflightScreenCaptureAccess(), let window = view.window else { fail("pixel verification requires WindowServer screen capture permission") }
    save(view, name: name + "-pixels-native")
    guard let data = try? Data(contentsOf: output.appendingPathComponent(name + "-pixels-native.png")),
          let image = NSBitmapImageRep(data: data), let cg = image.cgImage else { fail("WindowServer bitmap") }
    let rawFrame = window.frame
    let captureFrame = NSRect(x: CGFloat(Int(rawFrame.minX)), y: rawFrame.maxY - CGFloat(Int(rawFrame.height)),
                              width: CGFloat(Int(rawFrame.width)), height: CGFloat(Int(rawFrame.height)))
    let screenRect = window.convertToScreen(view.convert(view.bounds, to: nil))
    let sx = CGFloat(image.pixelsWide) / captureFrame.width
    let sy = CGFloat(image.pixelsHigh) / captureFrame.height
    let crop = CGRect(x: (screenRect.minX - captureFrame.minX) * sx,
                      y: (captureFrame.maxY - screenRect.maxY) * sy,
                      width: screenRect.width * sx, height: screenRect.height * sy).integral
    guard let cropped = cg.cropping(to: crop) else { fail("WindowServer body crop") }
    let bitmap = NSBitmapImageRep(cgImage: cropped)
    guard let png = bitmap.representation(using: .png, properties: [:]) else { fail("body crop PNG") }
    try! png.write(to: output.appendingPathComponent(name + "-body.png"))
    return bitmap
}

// 比较真实渲染内容的区域；不是对源码或布局常量作文本匹配。
private func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, rect: NSRect, size: NSSize) -> Double {
    guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return .infinity }
    let scaleX = CGFloat(a.pixelsWide) / size.width
    let scaleY = CGFloat(a.pixelsHigh) / size.height
    let x0 = max(0, Int(rect.minX * scaleX))
    let x1 = min(a.pixelsWide, Int(rect.maxX * scaleX))
    let y0 = max(0, Int(rect.minY * scaleY))
    let y1 = min(a.pixelsHigh, Int(rect.maxY * scaleY))
    var total = 0.0
    var count = 0
    guard x1 > x0, y1 > y0 else { fail("invalid pixel crop") }
    for y in stride(from: y0, to: y1, by: 2) {
        for x in stride(from: x0, to: x1, by: 2) {
            guard let ac = a.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                  let bc = b.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
            total += abs(ac.redComponent - bc.redComponent) + abs(ac.greenComponent - bc.greenComponent) + abs(ac.blueComponent - bc.blueComponent)
            count += 3
        }
    }
    return total / Double(max(count, 1))
}

// 只针对浅色面板的大面积黑块故障；正常文字/图标可以保留少量深色像素。
private func darkFraction(_ bitmap: NSBitmapImageRep, rect: NSRect, size: NSSize) -> Double {
    let sx = CGFloat(bitmap.pixelsWide) / size.width
    let sy = CGFloat(bitmap.pixelsHigh) / size.height
    var dark = 0
    var count = 0
    for y in stride(from: max(0, Int(rect.minY * sy)), to: min(bitmap.pixelsHigh, Int(rect.maxY * sy)), by: 2) {
        for x in stride(from: max(0, Int(rect.minX * sx)), to: min(bitmap.pixelsWide, Int(rect.maxX * sx)), by: 2) {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
            if max(color.redComponent, max(color.greenComponent, color.blueComponent)) < 0.20 { dark += 1 }
            count += 1
        }
    }
    return Double(dark) / Double(max(1, count))
}

@MainActor
private func state(_ name: String, panel: PanelContentController, host: NSView) {
    guard let window = host.window else { fail("state has no window") }
    let safe = panel.view.safeAreaInsets
    let record: [String: Any] = ["state": name,
        "bodyWidth": panel.naturalContentSize.width, "bodyHeight": panel.naturalContentSize.height,
        "hostingWidth": host.bounds.width, "hostingHeight": host.bounds.height,
        "windowWidth": window.frame.width, "windowHeight": window.frame.height,
        "safeWidth": window.frame.width - safe.left - safe.right,
        "safeHeight": window.frame.height - safe.top - safe.bottom]
    geometryRecords.append(record)
    print("GEOMETRY: \(record)")
    check(abs(panel.naturalContentSize.width - 360) < 0.01 && abs(host.bounds.width - 360) < 0.01, name + " real natural and hosting width 360")
    check(abs(window.frame.width - safe.left - safe.right - 360) < 1, name + " full window accounts for native horizontal insets")
    check(abs(window.frame.height - safe.top - safe.bottom - panel.naturalContentSize.height) < 1, name + " full window follows natural page height")
}

@MainActor
private func hostPanel(reduced: Bool, positions: RootJumpRecorder? = nil) async -> (PanelContentController, NSHostingController<AnyView>) {
    previewPopover.close()
    previewPopover.contentViewController = nil
    let measurement = PanelContentMeasurement()
    preferences.resetDisplaySettings()
    let dashboard = DashboardView(monitor: monitor, preferences: preferences, usesWindowSurface: true,
                                  naturalSizeDidChange: { measurement.receive($0) }, detailMotion: measurement.detailAnimation)
    let root: AnyView
    if let positions {
        root = AnyView(dashboard.overlay(alignment: .topLeading) {
            PanelRootMarker(positions: positions).frame(width: 1, height: 1)
        }.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { positions.geometry($0) })
    } else {
        root = AnyView(dashboard)
    }
    let host = NSHostingController(rootView: root)
    host.sizingOptions = .preferredContentSize
    host.safeAreaRegions = []
    host.preferredContentSize = host.sizeThatFits(in: NSSize(width: 360, height: 1200))
    guard let panel = PanelContentController(hosting: host, preferences: preferences),
          let button = previewItem?.button else { fail("native fixture initialization") }
    panel.didChangePresentationSize = { previewPopover.contentSize = $0 }
    previewPopover.contentViewController = panel
    measurement.attach(panel)
    previewPopover.contentSize = panel.preferredContentSize
    previewPopover.appearance = NSAppearance(named: .aqua)
    previewPopover.hasFullSizeContent = true
    app.activate(ignoringOtherApps: true)
    previewPopover.show(relativeTo: NSRect(x: button.bounds.midX - 0.5, y: 0, width: 1, height: button.bounds.height),
                        of: button, preferredEdge: .minY)
    panel.prepareFullSizeLayout()
    await settle()
    host.view.window?.makeKey()
    await settle(0.05)
    check(host.view.window?.isKeyWindow == true, "native fixture finishes key-window activation before input")
    return (panel, host)
}

private func reflected<T>(_ object: Any, _ name: String, as type: T.Type = T.self) -> T? {
    guard let value = Mirror(reflecting: object).children.first(where: { $0.label == name })?.value else { return nil }
    if let typed = value as? T { return typed }
    return Mirror(reflecting: value).children.first?.value as? T
}

private var presentationLatencyRecords: [[String: Any]] = []

@MainActor
private final class PresentationLatencyClock {
    var clickTimestamp: CFTimeInterval = 0
    var didShowTimes: [Double] = []
}

/// 只观察生产控制器；10ms 样本记录模型窗口状态，不强制布局、绘制或停止采样。
private func hasNeutralTransform(_ layer: CALayer) -> Bool {
    CATransform3DIsIdentity(layer.transform) &&
        CATransform3DIsIdentity(layer.presentation()?.transform ?? layer.transform)
}

@MainActor
private func measuredControllerOpening(_ name: String, controller: StatusItemController,
                                       button: NSStatusBarButton, popover: NSPopover,
                                       directAction: Bool = false) async -> [[String: Double]] {
    let clock = PresentationLatencyClock()
    let observer = NotificationCenter.default.addObserver(forName: NSPopover.didShowNotification,
                                                          object: popover, queue: .main) { _ in
        MainActor.assumeIsolated {
            clock.didShowTimes.append((CACurrentMediaTime() - clock.clickTimestamp) * 1000)
        }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    let contentWasReleased = popover.contentViewController == nil
    let sampler: SystemMonitor? = reflected(controller, "monitor")
    let metricTimer: Timer? = sampler.flatMap { reflected($0, "timer", as: Timer.self) }
    let effectTimer: Timer? = reflected(controller, "effectTimer")
    guard let glass: NSView = reflected(controller, "statusGlassView"), let menuLayer = glass.layer else {
        fail("production menu capsule layer")
    }
    let shared = Preferences.shared
    var samples: [[String: Double]] = [["milliseconds": 0, "shown": 0, "alpha": 0, "height": 0,
                                        "width": 0, "top": 0, "presentationActive": 0, "animating": 0,
                                        "menuTransformIsIdentity": hasNeutralTransform(menuLayer) ? 1 : 0]]
    var firstPositiveAlpha: Double?
    var firstNearOpaqueAlpha: Double?
    var firstActiveAnimation: Double?
    var finishedAnimation: Double?
    // 起点在 action 分发之前，包含 SwiftUI 建树和 AppKit show 的同步准备。
    clock.clickTimestamp = CACurrentMediaTime()
    if directAction {
        guard let action = button.action, app.sendAction(action, to: button.target, from: button) else {
            fail("latency status button action dispatch")
        }
    } else {
        button.performClick(nil)
    }
    let clickReturnTimestamp = CACurrentMediaTime()
    let clickReturnMs = (clickReturnTimestamp - clock.clickTimestamp) * 1000
    func sample() {
        let now = (CACurrentMediaTime() - clock.clickTimestamp) * 1000
        let window = popover.contentViewController?.view.window
        let shown = popover.isShown
        let alpha = window?.alphaValue ?? 0
        let animation: PanelPresentationAnimation? = reflected(controller, "presentationAnimation")
        let animating: Bool = reflected(controller, "isAnimating") ?? false
        if shown && alpha > 0 && firstPositiveAlpha == nil { firstPositiveAlpha = now }
        if shown && alpha >= 0.95 && firstNearOpaqueAlpha == nil { firstNearOpaqueAlpha = now }
        if animation != nil && firstActiveAnimation == nil { firstActiveAnimation = now }
        if shown && animation == nil && !animating && finishedAnimation == nil { finishedAnimation = now }
        samples.append(["milliseconds": now, "shown": shown ? 1 : 0, "alpha": alpha,
                        "height": window?.frame.height ?? 0, "width": window?.frame.width ?? 0,
                        "top": window?.frame.maxY ?? 0, "presentationActive": animation == nil ? 0 : 1,
                        "animating": animating ? 1 : 0,
                        "menuTransformIsIdentity": hasNeutralTransform(menuLayer) ? 1 : 0])
    }
    // 保留原来的 32 帧几何观察；只有未完成时才延长观察，超时只记录而不作时间断言。
    for _ in 0..<32 {
        sample()
        await settle(0.01)
    }
    while finishedAnimation == nil && CACurrentMediaTime() - clickReturnTimestamp < 2 {
        sample()
        await settle(0.01)
    }
    let intervals = zip(samples, samples.dropFirst()).map { $1["milliseconds"]! - $0["milliseconds"]! }
    let postReturnIntervals = zip(samples.dropFirst(), samples.dropFirst(2)).map {
        $1["milliseconds"]! - $0["milliseconds"]!
    }
    let opening = samples.filter { $0["shown"] == 1 }
    var record: [String: Any] = ["name": name, "reduceMotion": probeReducedMotion,
        "effect": shared.menuBarEffect.rawValue, "layout": shared.menuBarLayout.rawValue,
        "refreshIntervalSeconds": shared.refreshInterval, "contentReleasedBeforeClick": contentWasReleased,
        "metricTimerActiveBeforeClick": metricTimer?.isValid == true,
        "effectTimerActiveBeforeClick": effectTimer?.isValid == true,
        "clickMonotonicSeconds": clock.clickTimestamp, "dispatchMethod": directAction ? "sendAction" : "performClick",
        "dispatchReturnedMs": clickReturnMs,
        "didShowNotificationMs": clock.didShowTimes,
        "maximumSampleGapMs": intervals.max() ?? 0,
        "maximumPostReturnSampleGapMs": postReturnIntervals.max() ?? 0,
        "requestedSampleIntervalMs": 10, "sampleCount": samples.count,
        "windowHeightProgress": opening.map { ["milliseconds": $0["milliseconds"]!, "height": $0["height"]!] },
        "samples": samples,
        "timingSemantics": "All milliseconds start before dispatch. performClick can include simulated button-highlight delay; compare matching dispatch methods. Alpha and animation endpoints are observed model states at 10ms polling, not WindowServer first-pixel timestamps. The initial sample gap includes synchronous dispatch blocking."]
    record["performClickReturnedMs"] = directAction ? NSNull() : clickReturnMs as Any
    record["firstAlphaPositiveMs"] = firstPositiveAlpha.map { $0 as Any } ?? NSNull()
    record["firstAlphaAtLeast095Ms"] = firstNearOpaqueAlpha.map { $0 as Any } ?? NSNull()
    record["firstObservedPresentationActiveMs"] = firstActiveAnimation.map { $0 as Any } ?? NSNull()
    record["animationFinishedMs"] = finishedAnimation.map { $0 as Any } ?? NSNull()
    presentationLatencyRecords.append(record)
    try! JSONSerialization.data(withJSONObject: presentationLatencyRecords, options: [.prettyPrinted, .sortedKeys])
        .write(to: output.appendingPathComponent("controller-presentation-latency.json"))
    let metrics = ["dispatchReturnedMs", "firstAlphaPositiveMs", "firstAlphaAtLeast095Ms", "animationFinishedMs", "maximumSampleGapMs", "maximumPostReturnSampleGapMs"]
        .map { "\($0)=\(record[$0]!)" }.joined(separator: " ")
    print("PRESENTATION-LATENCY \(name): \(metrics) didShowMs=\(clock.didShowTimes)")
    fflush(stdout)
    return opening
}

@MainActor
private func controllerChecks() async {
    let originalAppearance = app.appearance
    app.appearance = NSAppearance(named: .darkAqua)
    defer { app.appearance = originalAppearance }
    // Preferences.shared uses runner's CFFIXED_USER_HOME, not the installed app's preferences.
    let shared = Preferences.shared
    shared.resetDisplaySettings()
    shared.menuBarEffect = .iridescent
    shared.menuBarLayout = .compact
    // This in-process probe drives target/action, not the menu bar's external mouse session.
    let controller = StatusItemController(useNativeExpandedInterface: false)
    guard let item: NSStatusItem = reflected(controller, "statusItem"),
          let popover: NSPopover = reflected(controller, "popover"), let button = item.button else { fail("inspect own controller native status item") }
    await settle(0.5)
    for reduced in [false, true] {
        probeReducedMotion = reduced
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        await settle(0.1)
        let opening = await measuredControllerOpening(reduced ? "reduce-motion-first-in-mode-sendAction" : "normal-cold-first-sendAction",
                                                       controller: controller, button: button, popover: popover,
                                                       directAction: true)
        check(popover.isShown, "production controller " + (reduced ? "reduced" : "normal") + " actual status action opens native popover")
        guard let panel = popover.contentViewController as? PanelContentController,
              let window = panel.view.window else { fail("production full-window content container") }
        check(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua &&
              panel.view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua,
              "production window material and hosted content use Aqua under a dark app appearance")
        check(popover.hasFullSizeContent && panel.view.subviews.contains(where: { $0 is NSHostingView<PanelWindowSurface> }),
              "production controller uses one full-size native window surface")
        check(abs(panel.naturalContentSize.width - 360) < 0.01 && abs(window.frame.width - 386) < 1,
              "production controller actual body and safe-area window widths")
        check(opening.allSatisfy { $0["menuTransformIsIdentity"] == 1 },
              "production opening keeps the menu capsule at its resting shape")
        if !reduced {
            check((opening.map { $0["height"]! }.min() ?? .infinity) < window.frame.height - 100,
                  "normal production opening changes real native window height")
            check((opening.map { $0["height"]! }.max() ?? 0) > window.frame.height + 1,
                  "normal production opening rebounds once past the natural window height")
            check((opening.map { $0["top"]! }.max() ?? 0) - (opening.map { $0["top"]! }.min() ?? 0) < 1,
                  "normal production opening stays pinned to top/menu anchor")
        } else {
            check((opening.map { $0["height"]! }.max() ?? 0) - (opening.map { $0["height"]! }.min() ?? 0) < 1,
                  "reduced production opening immediately uses final native window height")
        }
        save(panel.view, name: reduced ? "controller-reduced-open-native" : "controller-normal-open-native")
        let originalFrame = window.frame
        guard let document = panel.view.subviews.last, let documentLayer = document.layer else {
            fail("production document container")
        }
        let originalDocumentSize = document.frame.size
        var documentStaysRigid = true
        guard let glass: NSView = reflected(controller, "statusGlassView"), let menuLayer = glass.layer else {
            fail("production menu capsule layer")
        }
        button.performClick(nil)
        var closing: [[String: Double]] = []
        for _ in 0..<44 {
            closing.append(["width": window.frame.width, "height": window.frame.height, "alpha": window.alphaValue,
                            "menuTransformIsIdentity": hasNeutralTransform(menuLayer) ? 1 : 0])
            documentStaysRigid = documentStaysRigid && document.frame.size == originalDocumentSize &&
                CATransform3DIsIdentity(documentLayer.transform) &&
                CATransform3DIsIdentity(documentLayer.presentation()?.transform ?? documentLayer.transform)
            await settle(0.01)
        }
        check(documentStaysRigid, "production close keeps document at natural size without model or presentation deformation")
        check(!popover.isShown, "production controller " + (reduced ? "reduced" : "normal") + " closes native popover")
        check(closing.allSatisfy { $0["menuTransformIsIdentity"] == 1 },
              "production close keeps the menu capsule at its resting shape during and after closing")
        if !reduced {
            check((closing.map { $0["height"]! }.min() ?? .infinity) < originalFrame.height - 100,
                  "normal production close contracts actual native window height")
            check((closing.map { $0["width"]! }.min() ?? .infinity) < originalFrame.width - 20,
                  "normal production close contracts actual native window width")
            // 收束期间再次用原状态按钮触发重开，确认真实窗口可恢复。
            _ = await measuredControllerOpening("normal-repeated-1", controller: controller, button: button, popover: popover)
            button.performClick(nil)
            await settle(0.07)
            check(document.frame.size == originalDocumentSize && CATransform3DIsIdentity(documentLayer.transform),
                  "production interrupted close preserves rigid natural document geometry")
            button.performClick(nil)
            await settle(0.35)
            check(popover.isShown, "production close interrupted by status click reverses and reopens")
            if let reopened = popover.contentViewController?.view.window {
                check(abs(reopened.frame.height - originalFrame.height) < 1 && abs(reopened.frame.width - originalFrame.width) < 1,
                      "production interrupted close restores full natural window dimensions")
            } else { fail("reopened window") }
            button.performClick(nil)
            await settle(0.60)
        }
        try! JSONSerialization.data(withJSONObject: ["opening": opening, "closing": closing],
                                    options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent(reduced ? "controller-reduced-animation.json" : "controller-normal-animation.json"))
    }
    probeReducedMotion = false
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    await settle(0.1)
    for repetition in 2...3 {
        _ = await measuredControllerOpening("normal-repeated-\(repetition)-sendAction", controller: controller,
                                            button: button, popover: popover, directAction: true)
        button.performClick(nil)
        await settle(0.45)
    }
    guard let glass: NSView = reflected(controller, "statusGlassView") else { fail("production liquid star glass") }
    if let sampler: SystemMonitor = reflected(controller, "monitor"),
       let samplingTimer: Timer = reflected(sampler, "timer") { samplingTimer.invalidate() }
    await settle(0.05)
    let roots = allViews(glass).compactMap(\.layer)
    check(roots.flatMap(allLayers).allSatisfy { $0.shadowOpacity == 0 },
          "actual liquid star glass hierarchy has no active depth shadow")
    await verifyStatusHover(glass)
    shared.menuBarEffect = .off
    await settle(0.2)
    let disabled: NSView? = reflected(controller, "statusGlassView")
    check(disabled == nil && glass.superview == nil,
          "off removes the native liquid glass background and optical layers")
    NSStatusBar.system.removeStatusItem(item)
    shared.resetDisplaySettings()
}

@MainActor
private func verifyFilmDuringPresentation(_ name: String, controller: StatusItemController,
                                         button: NSStatusBarButton, popover: NSPopover,
                                         film: NSImageView, glyphs: NSImageView, interrupt: Bool = false) async {
    // 10ms asynchronous samples yield to the real display link and menu bar effect timer.
    // The isolated metric sampler is paused so the letter mask stays identical throughout.
    let initialGlyphs = glyphs.image
    let initialGlyphPixels = nativeGlyphPixels(initialGlyphs)
    let sampler: SystemMonitor? = reflected(controller, "monitor")
    let initialSnapshotTime = sampler?.snapshot.timestamp.timeIntervalSinceReferenceDate ?? -1
    let initialAppearance = button.effectiveAppearance.name.rawValue
    // Capture only image replacements: polling must not force background drawing itself.
    var previousImage = film.image
    var previousPixels = previousImage?.tiffRepresentation
    var samples: [[String: Any]] = []
    var updateTimes: [Double] = []
    var pixelUpdateTimes: [Double] = []
    var activeSamples = 0
    var firstActiveTime: Double?
    var interruptedAt: Double?
    var activeHeights: [CGFloat] = []
    button.performClick(nil)
    let start = CACurrentMediaTime()
    while CACurrentMediaTime() - start < 0.60 {
        let time = CACurrentMediaTime() - start
        let animation: PanelPresentationAnimation? = reflected(controller, "presentationAnimation")
        let active = animation != nil
        if active {
            activeSamples += 1
            if firstActiveTime == nil { firstActiveTime = time }
        }
        let image = film.image
        let replaced = image !== previousImage
        var pixelsChanged = false
        if replaced {
            let pixels = image?.tiffRepresentation
            pixelsChanged = pixels != nil && previousPixels != nil && pixels != previousPixels
            previousImage = image
            previousPixels = pixels
            // Ignore synchronous setup; the assertion concerns actual timed animation frames.
            if active && time > 0.02 {
                updateTimes.append(time)
                if pixelsChanged { pixelUpdateTimes.append(time) }
            }
        }
        let window = popover.contentViewController?.view.window
        if active, let window { activeHeights.append(window.frame.height) }
        let effectTime: Double = reflected(controller, "effectElapsed") ?? -1
        let currentSamplingTimer: Timer? = sampler.flatMap { reflected($0, "timer", as: Timer.self) }
        samples.append(["seconds": time, "presentationActive": active,
                        "foregroundCached": glyphs.image === initialGlyphs,
                        "foregroundPixelsUnchanged": glyphs.image === initialGlyphs || nativeGlyphPixels(glyphs.image) == initialGlyphPixels,
                        "snapshotTime": sampler?.snapshot.timestamp.timeIntervalSinceReferenceDate ?? -1,
                        "samplingTimerActive": currentSamplingTimer?.isValid == true,
                        "appearance": button.effectiveAppearance.name.rawValue,
                        "backgroundReplaced": replaced, "backgroundPixelsChanged": pixelsChanged,
                        "effectElapsed": effectTime, "windowHeight": window?.frame.height ?? 0,
                        "popoverShown": popover.isShown, "afterInterruption": interruptedAt != nil])
        if interrupt, interruptedAt == nil, let firstActiveTime, time - firstActiveTime >= 0.11 {
            interruptedAt = time
            button.performClick(nil)
        }
        await settle(0.01)
    }
    let intervals = zip(updateTimes, updateTimes.dropFirst()).map { $1 - $0 }
    let sampleIntervals = zip(samples, samples.dropFirst()).map {
        ($1["seconds"] as! Double) - ($0["seconds"] as! Double)
    }
    let report: [String: Any] = ["name": name, "samples": samples,
        "initialSnapshotTime": initialSnapshotTime, "initialAppearance": initialAppearance,
        "activeSamples": activeSamples, "activeBackgroundUpdates": updateTimes,
        "activePixelUpdates": pixelUpdateTimes, "activeUpdateIntervals": intervals,
        "maximumSampleGap": sampleIntervals.max() ?? 0,
        "interruptionSeconds": interruptedAt ?? -1]
    try! JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        .write(to: output.appendingPathComponent("iridescent-" + name + "-presentation-frames.json"))
    print("FILM-PRESENTATION \(name): activeSamples=\(activeSamples), updates=\(updateTimes), pixelUpdates=\(pixelUpdateTimes), maxSampleGap=\(sampleIntervals.max() ?? 0)")
    fflush(stdout)
    check(activeSamples >= 3 && (activeHeights.max() ?? 0) - (activeHeights.min() ?? 0) > 20,
          "iridescent \(name) exercises a real animated native-window transition")
    let effectTimer: Timer? = reflected(controller, "effectTimer")
    let minimumFrameSpan = (effectTimer?.timeInterval ?? 0.1) * 0.65
    let repeatedOpeningFrames = name != "open" || (pixelUpdateTimes.count >= 2 &&
        pixelUpdateTimes.last! - pixelUpdateTimes.first! >= minimumFrameSpan)
    // A short native close can span only one timer tick; opening must exclude one-off setup redraws.
    check(!updateTimes.isEmpty && !pixelUpdateTimes.isEmpty && repeatedOpeningFrames &&
          samples.filter { $0["presentationActive"] as! Bool }.allSatisfy { $0["foregroundCached"] as! Bool },
          "liquid star glass \(name) redraws drifting stars while keeping cached foreground during presentation")
    if interrupt {
        check(interruptedAt != nil && pixelUpdateTimes.contains { $0 > interruptedAt! },
              "iridescent \(name) continues visible film updates after mid-animation reversal")
    }
}

@MainActor
private func verifyStatusHover(_ glass: NSView, reduced: Bool = false) async {
    let bounds = glass.bounds
    guard let glyphs: NSImageView = reflected(glass, "imageView"),
          let film: NSImageView = reflected(glass, "backgroundImageView"),
          let content = glyphs.superview, let layer = content.layer,
          let window = glass.window else { fail("liquid star glass hover hierarchy") }
    let foreground = glyphs.image
    let tag = reduced ? "reduced liquid star glass" : "liquid star glass"
    let enabled: Bool = reflected(glass, "hoverEnabled") ?? false
    check(enabled && !glass.trackingAreas.isEmpty, tag + " installs active native mouse tracking")
    guard let reflection: CAGradientLayer = reflected(glass, "hoverReflection"),
          let edge: CAGradientLayer = reflected(glass, "hoverHighlight"),
          let mask = edge.mask as? CAShapeLayer,
          let restingBorder: CGPath = reflected(glass, "restingBorder") else { fail("menu edge geometry") }
    let resting = restingBorder.boundingBoxOfPath
    let capsule = glass.convert(content.bounds, from: content)
    nativeTrackingEvent(glass, NSPoint(x: capsule.minX + 1.5, y: capsule.midY))
    let left = mask.path!.boundingBoxOfPath
    let leftLight = edge.startPoint.x
    await settle(0.22)
    nativeTrackingEvent(glass, NSPoint(x: capsule.maxX - 1.5, y: capsule.midY))
    let right = mask.path!.boundingBoxOfPath
    var displayedRightEdges: [CGFloat] = []
    var bodyRemainsLevel = true
    for _ in 0..<34 {
        if let path = mask.presentation()?.path {
            displayedRightEdges.append(path.boundingBoxOfPath.maxX)
        }
        bodyRemainsLevel = bodyRemainsLevel && hasNeutralTransform(layer)
        await settle(0.01)
    }
    check(reflection.opacity == 1 && edge.opacity == 1,
          tag + " enables its native reflection and edge highlight on hover")
    check(bodyRemainsLevel, tag + " keeps the body and lettering level throughout a left-to-right sweep")
    check(reduced ? left == resting && right == resting && leftLight == edge.startPoint.x :
          left.minX < resting.minX - 1 && abs(left.maxX - resting.maxX) < 0.01 &&
          right.maxX > resting.maxX + 1 && abs(right.minX - resting.minX) < 0.01 &&
          leftLight < 0.15 && edge.startPoint.x > 0.85,
          tag + (reduced ? " keeps neutral edges and centered light" : " pulls only the edge nearest the pointer at each end"))
    if !reduced {
        let peak = displayedRightEdges.max() ?? 0
        let settled = displayedRightEdges.last ?? 0
        print("MENU-EDGE-SPRING resting=\(resting.maxX) target=\(right.maxX) peak=\(peak) settled=\(settled)")
        check(peak > right.maxX + 0.07 && abs(settled - right.maxX) < 0.10,
              tag + " visibly passes its edge target once and settles")
    }
    func submittedPixels(_ image: CGImage?) -> Data? {
        image.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }
    func submittedImage() -> CGImage? {
        guard let contents = film.layer?.contents,
              CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return nil }
        let image = contents as! CGImage
        return image
    }
    func matchesSubmittedFrame() -> Bool {
        guard let source = (film.image?.representations.first as? NSBitmapImageRep)?.cgImage,
              let submitted = submittedImage() else { return false }
        return source.width == submitted.width && source.height == submitted.height &&
            submittedPixels(source) == submittedPixels(submitted)
    }
    let frame = film.image
    let pixels = frame?.tiffRepresentation
    let firstSubmitted = submittedPixels(submittedImage())
    check(matchesSubmittedFrame(), tag + " submits the current source bitmap to the background layer")
    await settle(0.30)
    check(reduced ? film.image?.tiffRepresentation == pixels :
          film.image !== frame && pixels != nil && film.image?.tiffRepresentation != pixels,
          tag + (reduced ? " keeps the film static during hover" : " continues changing source star frames during held hover"))
    let secondSubmitted = submittedPixels(submittedImage())
    check(matchesSubmittedFrame() && firstSubmitted != nil && secondSubmitted != nil &&
          (reduced ? firstSubmitted == secondSubmitted : firstSubmitted != secondSubmitted),
          tag + (reduced ? " keeps submitted background pixels static across ticks" : " submits changed star pixels across multiple frame times"))
    check(hasNeutralTransform(layer) && mask.path!.boundingBoxOfPath == right && glyphs.image === foreground &&
          glass.bounds == bounds && glass.hitTest(NSPoint(x: bounds.midX, y: bounds.midY)) == nil,
          tag + " frame ticks preserve the held edge, cached foreground and native button hit geometry")
    let outside = glass.convert(NSPoint(x: bounds.midX, y: bounds.minY - 24), to: nil)
    guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: outside, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 1, clickCount: 0, pressure: 0) else { fail("hover exit event") }
    glass.mouseExited(with: event)
    await settle(0.40)
    check(hasNeutralTransform(layer) && mask.path!.boundingBoxOfPath == resting &&
          reflection.opacity == 0 && edge.opacity == 0,
          tag + " pointer exit restores neutral edges and removes highlights")
}

@MainActor
private func nativeGlyphPixels(_ image: NSImage?) -> Data? {
    guard let image else { return nil }
    let width = Int(ceil(image.size.width * 2))
    let height = Int(ceil(image.size.height * 2))
    guard width > 0, height > 0,
          let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                        isPlanar: false, colorSpaceName: .deviceRGB,
                                        bytesPerRow: width * 4, bitsPerPixel: 32),
          let pixels = bitmap.bitmapData,
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
    pixels.initialize(repeating: 0, count: bitmap.bytesPerRow * height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    image.draw(in: NSRect(x: 0, y: 0, width: width, height: height),
               from: .zero, operation: .copy, fraction: 1)
    context.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    return Data(bytes: pixels, count: bitmap.bytesPerRow * height)
}

@MainActor
private func verifyNativeBackgroundSwitching(controller: StatusItemController, button: NSStatusBarButton,
                                             initialGlass: NSView, initialGlyphs: NSImageView) async {
    let shared = Preferences.shared
    let originalBounds = button.bounds
    let originalGlyphSize = initialGlyphs.image!.size
    guard let originalGlyphPixels = nativeGlyphPixels(initialGlyphs.image) else { fail("background switch foreground raster") }
    var previousRoot = initialGlass
    var previousMode = MenuBarEffect.iridescent
    var legacyPixels: Data?
    var detachedRoots: [NSView] = []
    for mode in [MenuBarEffect.glow, .diffuse, .iridescent] {
        shared.menuBarEffect = mode
        await settle(0.25)
        guard let root: NSView = reflected(controller, "statusGlassView"),
              let glyphs: NSImageView = reflected(root, "imageView"),
              let background: NSImageView = reflected(root, "backgroundImageView"),
              let material: NSView = reflected(root, "materialView"),
              let content = glyphs.superview else { fail("native background switch \(mode)") }
        let usesGlass: Bool = reflected(root, "usesGlass") ?? false
        check(shared.menuBarEffect == mode && usesGlass == (mode == .iridescent),
              "native switching selects \(mode.rawValue) with the correct material path")
        if previousMode == .iridescent || mode == .iridescent {
            check(root !== previousRoot && previousRoot.superview == nil && root.superview === button,
                  "native switch \(previousMode.rawValue)-\(mode.rawValue) detaches the old material root")
            detachedRoots.append(previousRoot)
        } else {
            check(root === previousRoot && background === material,
                  "glow-to-diffuse reuses the plain image root while changing its background")
        }
        check(button.bounds == originalBounds && root.frame == button.bounds &&
              glyphs.image?.size == originalGlyphSize && glyphs.imageScaling == .scaleNone &&
              nativeGlyphPixels(glyphs.image) == originalGlyphPixels &&
              root.hitTest(NSPoint(x: root.bounds.midX, y: root.bounds.midY)) == nil,
              "switching to \(mode.rawValue) preserves readable glyph pixels and the native button hit geometry")
        let firstBackground = background.image
        let firstPixels = firstBackground?.tiffRepresentation
        func submittedFrameMatchesImage() -> Bool {
            guard let image = (background.image?.representations.first as? NSBitmapImageRep)?.cgImage,
                  let contents = background.layer?.contents,
                  CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return false }
            let frame = contents as! CGImage
            return frame.width == image.width && frame.height == image.height &&
                frame.dataProvider?.data == image.dataProvider?.data
        }
        check(submittedFrameMatchesImage(), "\(mode.rawValue) submits the prepared bitmap before the next frame")
        await settle(0.25)
        check(firstPixels != nil && background.image !== firstBackground && background.image?.tiffRepresentation != firstPixels,
              "\(mode.rawValue) native background visibly updates after switching")
        check(submittedFrameMatchesImage(), "\(mode.rawValue) submits the updated bitmap without rebuilding its view")
        if mode == .iridescent {
            check(background !== material && content.subviews.count == 3 &&
                  content.subviews[0] === material && content.subviews[1] === background && content.subviews[2] === glyphs,
                  "returning to liquid glass restores separate native material, masked stars and foreground layers")
            if #available(macOS 26.0, *) {
                check((material as? NSGlassEffectView)?.style == .clear &&
                      (material as? NSGlassEffectView)?.tintColor == nil,
                      "returning to liquid glass retains its clear untinted native material")
            }
            await verifyStatusHover(root)
        } else {
            check(background === material && content.subviews.count == 2 &&
                  content.subviews[0] === background && content.subviews[1] === glyphs,
                  "\(mode.rawValue) uses only its own background image and stable foreground without residual glass")
            if #available(macOS 26.0, *) {
                check(!(material is NSGlassEffectView), "\(mode.rawValue) does not retain liquid-glass material")
            }
            let enabled: Bool = reflected(root, "hoverEnabled") ?? false
            nativeTrackingEvent(root, NSPoint(x: root.bounds.width * 0.25, y: root.bounds.midY))
            await settle(0.20)
            let reflection: CAGradientLayer? = reflected(root, "hoverReflection")
            let edge: CAGradientLayer? = reflected(root, "hoverHighlight")
            let hasReflection = mode == .diffuse
            check(enabled && !root.trackingAreas.isEmpty &&
                  reflection?.opacity == (hasReflection ? 1 : 0) && edge?.opacity == 1,
                  "\(mode.rawValue) uses its selected hover lighting and retains tracking")
            if mode == .glow {
                let colors = edge?.colors as? [CGColor]
                check(colors?.count == 3 && colors?.dropFirst().allSatisfy { $0 == colors?.first } == true,
                      "glow hover keeps a uniform outline without a pointer-following highlight")
                if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let foreground = glyphs.image {
                    nativeTrackingEvent(root, NSPoint(x: root.bounds.width * 0.76, y: root.bounds.midY))
                    await settle(0.13)
                    let clock: Timer? = reflected(controller, "effectTimer")
                    let elapsed: Double? = reflected(controller, "effectElapsed")
                    let idleFrame = MenuBarImage.background(size: foreground.size, appearance: button.effectiveAppearance,
                        effect: .glow, elapsed: elapsed, foreground: foreground,
                        backingScale: button.window?.backingScaleFactor ?? 2, rasterize: true)
                    check(elapsed != nil && idleFrame?.tiffRepresentation != background.image?.tiffRepresentation &&
                          clock?.timeInterval == 1.0 / 30 && submittedFrameMatchesImage() &&
                          glyphs.image === foreground && CATransform3DIsIdentity(content.layer!.transform),
                          "glow: sweep submits a displaced particle frame at 30fps while glyphs stay level")
                    await settle(0.48)
                    let restingClock: Timer? = reflected(controller, "effectTimer")
                    check(restingClock?.timeInterval == 1.0 / 16, "glow: stationary pointer settles to the ambient frame rate")
                }
            }
            if mode == .diffuse {
                check(legacyPixels != nil && background.image?.tiffRepresentation != legacyPixels,
                      "diffuse replaces the glow background pixels on the reused root")
            }
            legacyPixels = background.image?.tiffRepresentation
        }
        previousRoot = root
        previousMode = mode
    }
    check(detachedRoots.allSatisfy { root in
        let reflection: CAGradientLayer? = reflected(root, "hoverReflection")
        let edge: CAGradientLayer? = reflected(root, "hoverHighlight")
        let glyphs: NSImageView? = reflected(root, "imageView")
        return root.superview == nil && root.trackingAreas.isEmpty &&
            (reflection?.opacity ?? 0) == 0 && (edge?.opacity ?? 0) == 0 &&
            CATransform3DIsIdentity(glyphs?.superview?.layer?.transform ?? CATransform3DIdentity)
    }, "returning to liquid glass leaves no active reflection or deformation on detached roots")
    shared.menuBarEffect = .off
    await settle(0.20)
    let disabled: NSView? = reflected(controller, "statusGlassView")
    let clock: Timer? = reflected(controller, "effectTimer")
    let offDiagnostic: [String: Any] = ["rootRemoved": disabled == nil,
        "oldRootDetached": previousRoot.superview == nil, "clockActive": clock?.isValid == true,
        "originalBounds": NSStringFromRect(originalBounds), "offBounds": NSStringFromRect(button.bounds),
        "originalGlyphSize": NSStringFromSize(originalGlyphSize), "offImageSize": NSStringFromSize(button.image?.size ?? .zero),
        "sameGlyphPixels": nativeGlyphPixels(button.image) == originalGlyphPixels]
    try! JSONSerialization.data(withJSONObject: offDiagnostic, options: [.prettyPrinted, .sortedKeys])
        .write(to: output.appendingPathComponent("native-background-switch-off-diagnostic.json"))
    print("BACKGROUND-OFF \(offDiagnostic)")
    fflush(stdout)
    check(disabled == nil && previousRoot.superview == nil && clock?.isValid != true &&
          button.bounds == originalBounds && button.image?.size == originalGlyphSize &&
          nativeGlyphPixels(button.image) == originalGlyphPixels,
          "off removes the custom background roots, stops the effect clock and restores unchanged direct glyphs")
}

@MainActor
private func verifyIridescentFilm() async {
    let shared = Preferences.shared
    shared.resetDisplaySettings()
    // Real installed status items may move while the probe runs; background choice is
    // independent of auto-density decisions, so hold that input fixed in this fixture.
    shared.menuBarLayout = .compact
    shared.menuBarEffect = .iridescent
    // This in-process probe drives target/action, not the menu bar's external mouse session.
    let controller = StatusItemController(useNativeExpandedInterface: false)
    guard let item: NSStatusItem = reflected(controller, "statusItem"),
          let popover: NSPopover = reflected(controller, "popover"),
          let button = item.button else { fail("film status item") }
    defer {
        popover.performClose(nil)
        NSStatusBar.system.removeStatusItem(item)
        shared.resetDisplaySettings()
    }
    await settle(0.65)
    guard let sampler: SystemMonitor = reflected(controller, "monitor"),
          let samplingTimer: Timer = reflected(sampler, "timer") else { fail("isolated metric sampler") }
    samplingTimer.invalidate()
    await settle(0.05)
    guard let glass: NSView = reflected(controller, "statusGlassView"),
          let glyphs: NSImageView = reflected(glass, "imageView"),
          let film: NSImageView = reflected(glass, "backgroundImageView"),
          let material: NSView = reflected(glass, "materialView"),
          let content = glyphs.superview else { fail("film native hierarchy") }
    let subviews = content.subviews
    check(film.superview === content && subviews.firstIndex(of: material)! < subviews.firstIndex(of: film)! &&
          subviews.firstIndex(of: film)! < subviews.firstIndex(of: glyphs)!,
          "iridescent film sits above native material and below readable glyphs")
    if #available(macOS 26.0, *) {
        check((material as? NSGlassEffectView)?.style == .clear &&
              (material as? NSGlassEffectView)?.tintColor == nil,
              "iridescent film preserves the native clear untinted glass material")
    }
    check(film.frame == content.bounds && film.image != nil && glyphs.imageScaling == .scaleNone,
          "film fills the glass while foreground glyphs retain intrinsic sizing")
    check(glass.hitTest(NSPoint(x: glass.bounds.midX, y: glass.bounds.midY)) == nil,
          "film overlay preserves the system status button hit target")
    let firstGlyph = glyphs.image
    let firstFilm = film.image
    let firstPixels = firstFilm?.tiffRepresentation
    let bounds = glass.bounds
    await settle(0.25)
    let particleTimer: Timer? = reflected(controller, "effectTimer")
    check(particleTimer?.isValid == true && glyphs.image === firstGlyph && film.image !== firstFilm &&
          firstPixels != nil && film.image?.tiffRepresentation != firstPixels,
          "particle clock redraws visibly drifting stars while reusing the same cached glyph image")
    check(glass.bounds == bounds && film.frame == content.bounds,
          "animated film leaves menu layout and hit bounds unchanged")
    await verifyFilmDuringPresentation("open", controller: controller, button: button, popover: popover, film: film, glyphs: glyphs)
    check(popover.isShown, "film continuity opening finishes with the production popover shown")
    let expandedFrame = popover.contentViewController!.view.window!.frame
    await verifyFilmDuringPresentation("close", controller: controller, button: button, popover: popover, film: film, glyphs: glyphs)
    check(!popover.isShown, "film continuity closing finishes with the production popover closed")
    await verifyFilmDuringPresentation("open-close", controller: controller, button: button, popover: popover,
                                     film: film, glyphs: glyphs, interrupt: true)
    check(!popover.isShown, "film continuity interrupted opening finishes at the closed endpoint")
    button.performClick(nil)
    await settle(0.40)
    check(popover.isShown, "film continuity reversal fixture begins from an expanded popover")
    await verifyFilmDuringPresentation("close-reopen", controller: controller, button: button, popover: popover,
                                     film: film, glyphs: glyphs, interrupt: true)
    check(popover.isShown && abs(popover.contentViewController!.view.window!.frame.height - expandedFrame.height) < 1,
          "film continuity interrupted closing restores the expanded native-window height")
    button.performClick(nil)
    await settle(0.35)
    if let currentSamplingTimer: Timer = reflected(sampler, "timer") { currentSamplingTimer.invalidate() }
    await settle(0.05)
    await verifyStatusHover(glass)
    probeReducedMotion = true
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    await settle(0.25)
    let staticFilm = film.image?.tiffRepresentation
    await settle(0.25)
    let expected = MenuBarImage.background(size: glyphs.image!.size, appearance: button.effectiveAppearance,
                                          effect: .iridescent, elapsed: 0, foreground: glyphs.image)?.tiffRepresentation
    check(staticFilm != nil && film.image?.tiffRepresentation == staticFilm && staticFilm == expected,
          "Reduce Motion retains a stable time-zero glass film across background clock ticks")
    await verifyStatusHover(glass, reduced: true)
    check(CATransform3DIsIdentity(content.layer!.transform),
          "Reduce Motion keeps the native glass level")
    probeReducedMotion = false
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    await settle(0.20)
    if let currentSamplingTimer: Timer = reflected(sampler, "timer") { currentSamplingTimer.invalidate() }
    await settle(0.05)
    await verifyNativeBackgroundSwitching(controller: controller, button: button,
                                         initialGlass: glass, initialGlyphs: glyphs)
    shared.menuBarEffect = .off
    await settle(0.2)
    let disabled: NSView? = reflected(controller, "statusGlassView")
    check(disabled == nil && glass.superview == nil,
          "off removes liquid glass and its drifting star background")
    probeReducedMotion = false
}

private final class RootMarkerView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct PanelRootMarker: NSViewRepresentable {
    let positions: RootJumpRecorder
    func makeNSView(context: Context) -> NSView {
        let view = RootMarkerView(frame: .zero)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        positions.marker = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { positions.marker = view }
}

/// 原生标记跟随整页内容，窗口通知还能记录同一次主队列里的暂时改尺寸。
private final class RootJumpRecorder: NSObject {
    weak var marker: NSView?
    private weak var window: NSWindow?
    private weak var host: NSView?
    private var link: CADisplayLink?
    private var observers: [NSObjectProtocol] = []
    private(set) var samples: [[String: Any]] = []
    private var recording = false

    func start(host: NSView) {
        self.host = host
        window = host.window
        samples = []
        recording = true
        record("start")
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                self?.record(note.name == NSWindow.didResizeNotification ? "resize" : "move")
            })
        }
        let link = window!.displayLink(target: self, selector: #selector(step(_:)))
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    func geometry(_ rect: CGRect) { if recording { record("geometry", geometry: rect) } }
    @objc private func step(_ link: CADisplayLink) { record("display") }

    private func record(_ event: String, geometry: CGRect? = nil) {
        guard let window, let marker, let host else { return }
        let localTop = NSPoint(x: 0, y: marker.isFlipped ? 0 : marker.bounds.maxY)
        let point = window.convertPoint(toScreen: marker.convert(localTop, to: nil))
        var row: [String: Any] = ["event": event, "time": CACurrentMediaTime(),
            "windowHeight": window.frame.height, "windowTop": window.frame.maxY,
            "contentTop": point.y, "topInset": window.frame.maxY - point.y,
            "hostingHeight": host.bounds.height]
        if let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(window.windowNumber)) as? [[String: Any]])?.first,
           let bounds = info[kCGWindowBounds as String] as? [String: Any] {
            row["serverY"] = bounds["Y"]
            row["serverHeight"] = bounds["Height"]
        }
        row["nativeGroupDuration"] = NSAnimationContext.current.duration
        if let geometry {
            row["rootY"] = geometry.minY
            row["rootHeight"] = geometry.height
        }
        samples.append(row)
    }

    @MainActor
    func stop(name: String) {
        record("end")
        recording = false
        link?.invalidate()
        link = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        try! JSONSerialization.data(withJSONObject: samples, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent(name + "-positions.json"))
        func values(_ key: String, in rows: [[String: Any]]) -> [Double] {
            rows.compactMap { ($0[key] as? NSNumber)?.doubleValue }
        }
        func spread(_ values: [Double]) -> Double { (values.max() ?? 0) - (values.min() ?? 0) }
        let serverY = values("serverY", in: samples)
        let insets = values("topInset", in: samples)
        let display = samples.filter { ["start", "display", "end"].contains($0["event"] as? String ?? "") }
        let displayTops = values("contentTop", in: display)
        let rootY = values("rootY", in: samples)
        print("ROOT-POSITION \(name): samples=\(samples.count) serverSpread=\(spread(serverY)) insetSpread=\(spread(insets)) displaySpread=\(spread(displayTops)) modelSpread=\(spread(values("contentTop", in: samples)))")
        check(serverY.count == samples.count && !serverY.isEmpty, name + " reads committed WindowServer bounds at every event")
        check(spread(serverY) <= 1, name + " never commits a temporary window-top jump")
        check(insets.count == samples.count && spread(insets) <= 1, name + " keeps real content top fixed within the window, including synchronous layout")
        check(displayTops.count >= 3 && spread(displayTops) <= 1, name + " keeps displayed content position fixed through both endpoints")
        check(!rootY.isEmpty && spread(rootY) <= 1, name + " prevents SwiftUI root recentering during size changes")
    }
}

/// 与实际显示刷新同步采样；不会在采样期间截图或触发布局。
@MainActor
private final class DetailCadenceRecorder: NSObject {
    private let panel: PanelContentController
    private let host: NSView
    private let window: NSWindow
    private var link: CADisplayLink?
    private var detailHost: NSView?
    private var tailHost: NSView?
    private(set) var frames: [[String: Double]] = []

    init(panel: PanelContentController, host: NSView) {
        self.panel = panel
        self.host = host
        window = host.window!
        super.init()
        let views = allViews(host)
        detailHost = views.first { $0.identifier?.rawValue == "panel.detail.host" }
        tailHost = views.first { $0.identifier?.rawValue == "panel.detail.tail.host" }
    }

    func start() {
        record(CACurrentMediaTime())
        let link = window.displayLink(target: self, selector: #selector(step(_:)))
        let rate = Float(max(window.screen?.maximumFramesPerSecond ?? 60, 60))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, rate), maximum: rate, preferred: rate)
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    func stop() { link?.invalidate(); link = nil }
    @objc private func step(_ link: CADisplayLink) { record(link.targetTimestamp) }
    private func record(_ time: Double) {
        frames.append(["time": time, "height": window.frame.height, "top": window.frame.maxY,
                       "width": window.frame.width, "bodyBounds": host.bounds.height,
                       "detailBounds": detailHost?.bounds.height ?? -1,
                       "tailBounds": tailHost?.bounds.height ?? -1])
    }
}

@MainActor
private func clickActualDetailClose(_ name: String, panel: PanelContentController, host: NSView) {
    guard let window = host.window,
          let detailHost = allViews(host).first(where: { $0.identifier?.rawValue == "panel.detail.host" }),
          let clip = allViews(host).first(where: { $0.identifier?.rawValue == "panel.detail.clip" }) else {
        fail(name + " actual native detail close hosts")
    }
    let axElements = accessibilityElements(window)
    let element = axElements.first(where: {
        accessibilityAttribute($0, "accessibilityLabel") as? String == "收起明细"
    }) as? NSAccessibilityProtocol
    let axFrame = element?.accessibilityFrame() ?? .zero
    let nativeButtonRect = NSRect(x: detailHost.bounds.maxX - 30,
                                  y: detailHost.isFlipped ? detailHost.bounds.minY + 10 : detailHost.bounds.maxY - 30,
                                  width: 20, height: 20)
    let screenFrame = axFrame.width > 0 && axFrame.height > 0 ? axFrame :
        window.convertToScreen(detailHost.convert(nativeButtonRect, to: nil))
    let screenPoint = NSPoint(x: screenFrame.midX, y: screenFrame.midY)
    let windowPoint = window.convertPoint(fromScreen: screenPoint)
    let localPoint = host.convert(windowPoint, from: nil)
    let actualHit = host.hitTest(host.convert(localPoint, to: host.superview))
    let legacyPoint = NSPoint(x: 326, y: 379.5)
    let legacyHit = host.hitTest(host.convert(legacyPoint, to: host.superview))
    let acceptsHits: Bool = reflected(clip, "acceptsHits") ?? false
    let hitInDetail = actualHit === detailHost || actualHit?.isDescendant(of: detailHost) == true
    let legacyInDetail = legacyHit === detailHost || legacyHit?.isDescendant(of: detailHost) == true
    let section = allViews(host).first { String(describing: type(of: $0)) == "PanelDetailSectionView" }
    let animation: PanelDetailAnimation? = section.flatMap { reflected($0, "animation", as: PanelDetailAnimation.self) }
    let targetExpanded: Bool = animation.flatMap { reflected($0, "targetExpanded", as: Bool.self) } ?? false
    let record: [String: Any] = ["name": name, "screenFrame": NSStringFromRect(screenFrame),
        "coordinateSource": axFrame.width > 0 && axFrame.height > 0 ? "accessibilityFrame" : "nativeDetailHostButtonFrame",
        "accessibilityLabels": axElements.compactMap { accessibilityAttribute($0, "accessibilityLabel") as? String },
        "detailHostFlipped": detailHost.isFlipped,
        "actualHostPoint": NSStringFromPoint(localPoint), "legacyHostPoint": NSStringFromPoint(legacyPoint),
        "detailHostFrame": NSStringFromRect(host.convert(detailHost.bounds, from: detailHost)),
        "clipFrame": NSStringFromRect(host.convert(clip.bounds, from: clip)),
        "clipAcceptsHits": acceptsHits, "clipHidden": clip.isHidden, "clipAlpha": clip.alphaValue,
        "targetExpanded": targetExpanded, "hitInDetail": hitInDetail, "legacyHitInDetail": legacyInDetail,
        "actualHitClass": actualHit.map { String(describing: type(of: $0)) } ?? "nil",
        "legacyHitClass": legacyHit.map { String(describing: type(of: $0)) } ?? "nil"]
    try! JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
        .write(to: output.appendingPathComponent(name + "-close-hit.json"))
    print("DETAIL-CLOSE-HIT \(record)")
    fflush(stdout)
    check(screenFrame.width > 0 && screenFrame.height > 0 && acceptsHits && !clip.isHidden &&
          clip.alphaValue > 0 && targetExpanded && hitInDetail,
          name + " actual close button center is enabled and hits the expanded native detail host")
    // 仍分发真实 mouseDown/up，不用 AX press 绕过原生 hitTest。
    click(host, localPoint)
}

@MainActor
private func focusedDetailTrace(_ name: String, reduced: Bool, panel: PanelContentController,
                                host: NSView, action: () -> Void) async {
    var sizeWrites = 0
    panel.didChangePresentationSize = { size in sizeWrites += 1; previewPopover.contentSize = size }
    let recorder = DetailCadenceRecorder(panel: panel, host: host)
    recorder.start()
    action()
    await settle(0.48)
    recorder.stop()
    let frames = recorder.frames
    let lo = min(frames.first!["height"]!, frames.last!["height"]!)
    let hi = max(frames.first!["height"]!, frames.last!["height"]!)
    let interior = frames.filter { $0["height"]! > lo + 2 && $0["height"]! < hi - 2 }
    let heights = Set(interior.map { $0["height"]! })
    var longestHold = 0.0
    var holdStart: Double?
    var heldHeight = -1.0
    for frame in interior {
        let height = frame["height"]!
        if height != heldHeight { heldHeight = height; holdStart = frame["time"]! }
        longestHold = max(longestHold, frame["time"]! - (holdStart ?? frame["time"]!))
    }
    try! JSONSerialization.data(withJSONObject: ["frames": frames, "sizeWrites": sizeWrites,
        "distinctInteriorHeights": heights.count, "longestHeightHold": longestHold], options: [.prettyPrinted, .sortedKeys])
        .write(to: output.appendingPathComponent(name + "-cadence.json"))
    let startHeight = frames.first!["height"]!
    let endHeight = frames.last!["height"]!
    print("CADENCE \(name): samples=\(frames.count) interior=\(heights.count) maxHold=\(longestHold) sizeWrites=\(sizeWrites) first=\(startHeight) last=\(endHeight) active=\(panel.isDetailAnimating)")
    check(sizeWrites <= 1, name + " publishes native target layout only once per transition")
    check(reduced ? heights.isEmpty : heights.count >= 10,
          name + (reduced ? " omits spatial motion" : " has display-rate native height progression"))
    check(reduced || longestHold < 0.04, name + " has no prolonged intermediate-height stall")
    check(frames.allSatisfy { abs($0["top"]! - frames.first!["top"]!) <= 1 &&
                              $0["width"] == frames.first!["width"] }, name + " keeps top and width anchored")
    check(frames.allSatisfy { $0["detailBounds"]! > 0 && $0["tailBounds"]! > 0 }, name + " samples both real native content hosts")
    check(Set(frames.map { $0["detailBounds"]! }).count <= 2 &&
          Set(frames.map { $0["tailBounds"]! }).count == 1, name + " measures changed card once and keeps tail hosting bounds fixed")
    if !reduced {
        check(Set(interior.map { $0["detailBounds"]! }).count == 1, name + " keeps detail hosting bounds fixed during motion")
        check(Set(interior.map { $0["bodyBounds"]! }).count == 1, name + " avoids full SwiftUI body relayout on animation ticks")
    }
}

@MainActor
private func verifyDetailHandoff(panel: PanelContentController, host: NSView, overview: CGFloat) async {
    guard let window = host.window,
          let opening = PanelPresentationAnimation(popover: previewPopover, window: window) else { fail("detail handoff fixture") }
    var finishedOpening = false
    panel.suspendSizeUpdates()
    opening.open {
        opening.restore()
        panel.restoreSizeUpdates()
        finishedOpening = true
    }
    await settle(0.12)
    click(host, NSPoint(x: 80, y: 120))
    await settle(0.04)
    check(abs(host.bounds.height - overview) < 0.5, "detail input during panel opening keeps the old body layout stable")
    await settle(0.6)
    check(finishedOpening && !panel.isDetailAnimating, "detail queued during opening finishes after the outer animation")
    check(panel.naturalContentSize.height > overview + 40, "CPU clicked during panel opening actually expands detail")
    state("detail-opening-handoff", panel: panel, host: host)
    click(host, NSPoint(x: 80, y: 120))
    await settle(0.4)
    click(host, NSPoint(x: 80, y: 120))
    await settle(0.08)
    panel.finishDetailAnimation()
    check(!panel.isDetailAnimating, "native window handoff cancels the detail display link")
    state("detail-finish-handoff", panel: panel, host: host)
    click(host, NSPoint(x: 80, y: 120))
    await settle(0.4)
    click(host, NSPoint(x: 80, y: 120))
    await settle(0.08)
    press("打开显示与外观设置", in: host)
    await settle(0.35)
    check(panel.naturalContentSize.height > 400 && panel.naturalContentSize.height < overview, "settings click during detail expansion yields native window ownership")
    press("返回指标面板", in: host)
    await settle(0.4)
    check(panel.naturalContentSize.height > overview + 40, "returning from settings preserves selected detail")
    state("detail-navigation-handoff", panel: panel, host: host)
    click(host, NSPoint(x: 80, y: 120))
    await settle(0.4)
    check(abs(panel.naturalContentSize.height - overview) < 0.5, "handoff sequences restore exact overview height")
}

/// 滑块定向检查使用真实窗口事件；AX 只读取语义，不代替鼠标或键盘操作。
@MainActor
private func sliderKey(_ host: NSView, right: Bool) {
    guard let window = host.window else { fail("slider key event without window") }
    let text = right ? "\u{F703}" : "\u{F702}"
    for type in [NSEvent.EventType.keyDown, .keyUp] {
        guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: right ? 124 : 123) else { fail("native slider arrow event") }
        app.sendEvent(event)
    }
}

@MainActor
private func sliderDrag(_ host: NSView, y: CGFloat) async -> [Double] {
    guard let window = host.window else { fail("slider drag without window") }
    var values: [Double] = []
    // 32pt 滑钮、332pt 轨道：有效中心范围 x30...330，分别经过20/40/60/80%。
    for (type, x) in [(NSEvent.EventType.leftMouseDown, CGFloat(90)),
                      (.leftMouseDragged, 150), (.leftMouseDragged, 210),
                      (.leftMouseDragged, 270), (.leftMouseUp, 270)] {
        guard let event = NSEvent.mouseEvent(with: type,
            location: host.convert(NSPoint(x: x, y: y), to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { fail("native slider drag event") }
        app.sendEvent(event)
        await settle(0.06)
        values.append(preferences.panelTransparency)
    }
    return values
}

@MainActor
private func verifyFastSliderDrag(_ tag: String, host: NSView, y: CGFloat) async {
    guard let window = host.window else { fail("fast slider drag without window") }
    func send(_ type: NSEvent.EventType, x: CGFloat) {
        guard let event = NSEvent.mouseEvent(with: type,
            location: host.convert(NSPoint(x: x, y: y), to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { fail("fast slider native mouse event") }
        app.sendEvent(event)
    }
    let positions: [CGFloat] = [282, 72, 300, 54, 246, 108, 270]
    send(.leftMouseDown, x: 180)
    await settle(0.02)
    for (index, x) in positions.enumerated() {
        send(.leftMouseDragged, x: x)
        await settle(0.02)
        let value = preferences.panelTransparency
        check(abs(value - Double((x - 30) / 300)) < 0.006,
              tag + " rapid reversal keeps value attached to pointer " + String(index))
        let bitmap = bodyBitmap(host, name: tag + "-fast-drag-" + String(index))
        let center = 30 + 300 * CGFloat(value)
        // 小块核心避开玻璃折射边缘；受控背景为中性浅色，漏入蓝紫或金色会显著提高色差。
        let rect = NSRect(x: center - 3, y: y - 6, width: 6, height: 4)
        let sx = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let sy = CGFloat(bitmap.pixelsHigh) / host.bounds.height
        var colored = 0
        var sampled = 0
        for py in Int(rect.minY * sy)..<Int(rect.maxY * sy) {
            for px in Int(rect.minX * sx)..<Int(rect.maxX * sx) {
                guard let color = bitmap.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB) else { continue }
                let components = [color.redComponent, color.greenComponent, color.blueComponent]
                if components.max()! - components.min()! > 0.20 { colored += 1 }
                sampled += 1
            }
        }
        print("SLIDER-FAST \(tag) \(index): value=\(value) colored-core=\(colored)/\(sampled)")
        check(sampled > 0 && Double(colored) / Double(sampled) < 0.08,
              tag + " rapid reversal keeps saturated fluid out of knob core " + String(index))
        sliderZoom(bitmap, region: NSRect(x: 10, y: y - 20, width: 340, height: 40),
                   size: host.bounds.size, name: tag + "-fast-drag-" + String(index))
    }
    send(.leftMouseUp, x: positions.last!)
    await settle(0.06)
    let released = bodyBitmap(host, name: tag + "-fast-release")
    sliderZoom(released, region: NSRect(x: 10, y: y - 20, width: 340, height: 40),
               size: host.bounds.size, name: tag + "-fast-release")
    await settle(0.45)
}

@MainActor
private func sliderZoom(_ bitmap: NSBitmapImageRep, region: NSRect, size: NSSize, name: String) {
    guard let cg = bitmap.cgImage else { fail("slider crop source") }
    let sx = CGFloat(bitmap.pixelsWide) / size.width
    let sy = CGFloat(bitmap.pixelsHigh) / size.height
    guard let cropped = cg.cropping(to: CGRect(x: region.minX * sx, y: region.minY * sy,
        width: region.width * sx, height: region.height * sy).integral),
        let zoom = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: cropped.width * 3,
            pixelsHigh: cropped.height * 3, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: zoom) else { fail("slider enlarged crop") }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.imageInterpolation = .none
    NSImage(cgImage: cropped, size: NSSize(width: CGFloat(cropped.width), height: CGFloat(cropped.height)))
        .draw(in: NSRect(x: 0, y: 0, width: CGFloat(zoom.pixelsWide), height: CGFloat(zoom.pixelsHigh)))
    NSGraphicsContext.restoreGraphicsState()
    guard let png = zoom.representation(using: .png, properties: [:]) else { fail("slider crop PNG") }
    try! png.write(to: output.appendingPathComponent(name + "-slider-zoom.png"))
}

@MainActor
private func verifySliderOnly(_ tag: String, reduced: Bool, opaque: Bool,
                              panel: PanelContentController, host: NSView) async {
    press("打开显示与外观设置", in: host)
    await settle(0.5)
    guard let window = host.window else { fail("slider settings fixture window") }
    window.makeKey()
    await settle(0.05)
    check(window.isKeyWindow, tag + " settings accepts native keyboard events")
    let originalBounds = host.bounds
    let originalSize = panel.naturalContentSize
    // 减少透明度的提示在滑条下方，点击位置与面板底部高度无关。
    let y: CGFloat = 299
    let region = NSRect(x: 10, y: y - 20, width: 340, height: 40)
    func sliderAX() -> NSObject? {
        accessibilityElements(window).first {
            accessibilityAttribute($0, "accessibilityIdentifier") as? String == "panel.transparency"
        }
    }
    let element = sliderAX()
    let initialAX = element.map { String(describing: accessibilityAttribute($0, "accessibilityValue") ?? "") } ?? "unavailable"
    if let element {
        check(accessibilityAttribute(element, "accessibilityLabel") as? String == "玻璃通透",
              tag + " publishes glass transparency accessibility label")
        check(!initialAX.isEmpty, tag + " publishes slider accessibility value")
    } else {
        print("SLIDER-NOTE \(tag): this probe does not expose the SwiftUI AX tree; AX runtime assertions skipped")
    }
    print("SLIDER-GEOMETRY \(tag): host=\(host.bounds) pointer center y=\(y) AX value=\(initialAX)")
    var clickValues: [Double] = []
    var axValues: [String] = []
    if opaque {
        let before = preferences.panelTransparency
        for x in [CGFloat(15), 180, 345] { click(host, NSPoint(x: x, y: y)); await settle(0.1) }
        let dragValues = await sliderDrag(host, y: y)
        sliderKey(host, right: true)
        await settle(0.1)
        check(preferences.panelTransparency == before && dragValues.allSatisfy { $0 == before },
              tag + " Reduce Transparency ignores click drag and keyboard without changing stored value")
        let bitmap = bodyBitmap(host, name: tag + "-disabled")
        sliderZoom(bitmap, region: region, size: host.bounds.size, name: tag + "-disabled")
    } else {
        for (name, x, target) in [("0", CGFloat(15), 0.0), ("50", CGFloat(180), 0.5), ("100", CGFloat(345), 1.0)] {
            click(host, NSPoint(x: x, y: y))
            await settle(0.4)
            let value = preferences.panelTransparency
            clickValues.append(value)
            check(abs(value - target) < 0.005, tag + " actual track click binds " + name + "%")
            if let currentAX = sliderAX() {
                let axValue = String(describing: accessibilityAttribute(currentAX, "accessibilityValue") ?? "")
                axValues.append(axValue)
                check(!axValue.isEmpty, tag + " AX retains value at " + name + "%")
            }
            hover(host, NSPoint(x: -20, y: y))
            await settle(0.4)
            let bitmap = bodyBitmap(host, name: tag + "-" + name)
            sliderZoom(bitmap, region: region, size: host.bounds.size, name: tag + "-" + name)
        }
        if element != nil {
            check(Set(axValues).count == 3, tag + " accessibility value follows 0 50 and 100 percent")
        }
        await verifyFastSliderDrag(tag, host: host, y: y)
        let dragged = await sliderDrag(host, y: y)
        print("SLIDER-DRAG \(tag): \(dragged)")
        check(dragged.count == 5 && dragged[1] > dragged[0] && dragged[2] > dragged[1] && dragged[3] > dragged[2],
              tag + " down drag up continuously changes actual binding")
        check(abs(preferences.panelTransparency - 0.8) < 0.01,
              tag + " real mouse drag releases at expected 80 percent")
        click(host, NSPoint(x: 180, y: y))
        await settle(0.1)
        let focused = preferences.panelTransparency
        sliderKey(host, right: true)
        await settle(0.1)
        check(abs(preferences.panelTransparency - focused - 0.01) < 0.005,
              tag + " focused right arrow increments exactly one percent")
        sliderKey(host, right: false)
        await settle(0.1)
        check(abs(preferences.panelTransparency - focused) < 0.005,
              tag + " focused left arrow decrements exactly one percent")
        hover(host, NSPoint(x: -20, y: y))
        await settle(0.5)
        let staticFirst = bodyBitmap(host, name: tag + "-static-first")
        await settle(0.25)
        let staticLast = bodyBitmap(host, name: tag + "-static-last")
        sliderZoom(staticLast, region: region, size: host.bounds.size, name: tag + "-static")
        if reduced {
            let delta = difference(staticFirst, staticLast, rect: region, size: host.bounds.size)
            print("SLIDER-STATIC \(tag): region difference=\(delta)")
            check(delta < 0.002, tag + " Reduce Motion leaves sparkle rendering stationary")
        }
    }
    check(host.bounds == originalBounds && panel.naturalContentSize == originalSize,
          tag + " slider input keeps settings layout fixed")
    try! JSONSerialization.data(withJSONObject: ["tag": tag, "centerY": Double(y),
        "clickValues": clickValues, "accessibilityValues": axValues, "accessibilityTreeAvailable": element != nil,
        "reduceMotion": reduced, "reduceTransparency": opaque,
        "limitation": "Glass samples the underlying content; screenshots document white sparkle fill and neutral material but cannot certify pure-color pixels or subjective texture."],
        options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent(tag + "-slider-results.json"))
}

@MainActor
private func verifyDetailIdle(panel: PanelContentController, host: NSView, overview: CGFloat) async {
    func expanded() -> Bool { panel.naturalContentSize.height > overview + 40 }
    hover(host, NSPoint(x: -20, y: 390))
    await settle(0.1)
    click(host, NSPoint(x: 80, y: 140))
    await settle(0.4)
    check(expanded(), "idle expiry fixture opens CPU detail")
    await settle(10.7)
    check(abs(panel.naturalContentSize.height - overview) < 0.5 && !panel.isDetailAnimating,
          "ten seconds idle automatically collapses detail through native animation")

    click(host, NSPoint(x: 80, y: 140))
    hover(host, NSPoint(x: 80, y: 140))
    await settle(10.7)
    check(expanded(), "hovering selected metric keeps detail open beyond idle timeout")
    hover(host, NSPoint(x: 180, y: 397))
    await settle(10.7)
    check(expanded(), "hovering detail keeps reading uninterrupted beyond idle timeout")
    hover(host, NSPoint(x: -20, y: 390))
    await settle(8.3)
    click(host, NSPoint(x: 255, y: 140))
    await settle(2.7)
    check(expanded(), "switching metric cancels old deadline and restarts a full idle period")

    press("打开显示与外观设置", in: host)
    await settle(0.4)
    check(panel.naturalContentSize.height < overview - 40, "idle fixture navigates to settings")
    await settle(10.7)
    press("返回指标面板", in: host)
    await settle(0.4)
    check(expanded(), "settings page cancels idle task and returning preserves selected detail")
    await settle(10.7)
    check(abs(panel.naturalContentSize.height - overview) < 0.5 && !panel.isDetailAnimating,
          "returning to overview restarts idle timer and restores exact collapsed geometry")
}

func runFocusedDetailChecks(completion: @escaping () -> Void) {
    Task { @MainActor in
        guard let original = class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("accessibilityDisplayShouldReduceMotion")),
              let replacement = class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.panelProbeReducedMotion)),
              let originalGlass = class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("accessibilityDisplayShouldReduceTransparency")),
              let replacementGlass = class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.panelProbeReducedTransparency)) else { fail("focused accessibility accessors") }
        method_exchangeImplementations(original, replacement)
        method_exchangeImplementations(originalGlass, replacementGlass)
        defer {
            method_exchangeImplementations(original, replacement)
            method_exchangeImplementations(originalGlass, replacementGlass)
        }
        if CommandLine.arguments.contains("--iridescent-film-only") {
            await verifyIridescentFilm()
            try! JSONSerialization.data(withJSONObject: ["passedAssertions": nativeChecks.count,
                "checks": nativeChecks], options: [.prettyPrinted, .sortedKeys])
                .write(to: output.appendingPathComponent("iridescent-film-results.json"))
            print("PASS: \(nativeChecks.count) focused iridescent film assertions")
            completion()
            return
        }
        if CommandLine.arguments.contains("--presentation-only") {
            await controllerChecks()
            try! JSONSerialization.data(withJSONObject: ["passedAssertions": nativeChecks.count,
                "checks": nativeChecks], options: [.prettyPrinted, .sortedKeys])
                .write(to: output.appendingPathComponent("presentation-results.json"))
            print("PASS: \(nativeChecks.count) focused presentation assertions")
            completion()
            return
        }
        for (tag, reduced, opaque) in [("detail-normal", false, false), ("detail-reduced", true, false), ("detail-opaque", true, true)] {
            probeReducedMotion = reduced
            probeReducedTransparency = opaque
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
            let positions = CommandLine.arguments.contains("--detail-jump-only") ? RootJumpRecorder() : nil
            let (panel, controller) = await hostPanel(reduced: reduced, positions: positions)
            let host = controller.view
            let overview = panel.naturalContentSize.height
            if CommandLine.arguments.contains("--detail-idle-only") {
                await verifyDetailIdle(panel: panel, host: host, overview: overview)
                previewPopover.close()
                try! JSONSerialization.data(withJSONObject: ["passedAssertions": nativeChecks.count,
                    "checks": nativeChecks], options: [.prettyPrinted, .sortedKeys])
                    .write(to: output.appendingPathComponent("detail-idle-results.json"))
                print("PASS: \(nativeChecks.count) focused detail idle assertions")
                completion()
                return
            }
            if CommandLine.arguments.contains("--slider-only") {
                await verifySliderOnly(tag.replacingOccurrences(of: "detail-", with: "slider-"),
                                       reduced: reduced, opaque: opaque, panel: panel, host: host)
                previewPopover.close()
                continue
            }
            if CommandLine.arguments.contains("--detail-close-hover-only") {
                click(host, NSPoint(x: 80, y: 120))
                await settle(0.5)
                guard panel.naturalContentSize.height > overview + 40,
                      let detailHost = allViews(host).first(where: { $0.identifier?.rawValue == "panel.detail.host" }) else {
                    fail(tag + " detail close hover fixture")
                }
                let point = host.convert(NSPoint(x: detailHost.bounds.maxX - 22,
                    y: detailHost.isFlipped ? detailHost.bounds.minY + 22 : detailHost.bounds.maxY - 22), from: detailHost)
                await verifyHover(tag, "detail-close", at: point,
                                  region: NSRect(x: point.x - 12, y: point.y - 12, width: 24, height: 24),
                                  quiet: NSRect(x: 42, y: point.y - 6, width: 100, height: 12), host: host)
                clickActualDetailClose(tag + "-hover", panel: panel, host: host)
                await settle(0.5)
                check(abs(panel.naturalContentSize.height - overview) < 0.5, tag + " close button restores collapsed detail")
                previewPopover.close()
                continue
            }
            if CommandLine.arguments.contains("--chrome-hover-only") {
                await verifyOverviewControls(tag, panel: panel, host: host)
                click(host, NSPoint(x: 324, y: 43))
                await settle()
                check(panel.naturalContentSize.height > 400 && panel.naturalContentSize.height < overview, tag + " overview gear opens settings")
                await verifyHover(tag, "back", at: NSPoint(x: 26, y: 26),
                                  region: NSRect(x: 12, y: 12, width: 28, height: 28),
                                  quiet: NSRect(x: 170, y: 70, width: 60, height: 30), host: host)
                press("返回指标面板", in: host)
                await settle()
                click(host, NSPoint(x: 120, y: host.bounds.height - 28.5))
                await settle()
                check(panel.naturalContentSize.height > 400 && panel.naturalContentSize.height < overview, tag + " overview refresh control opens settings")
                press("返回指标面板", in: host)
                await settle()
                check(abs(panel.naturalContentSize.height - overview) < 0.5, tag + " chrome navigation restores overview geometry")
                previewPopover.close()
                continue
            }
            if let positions {
                for (name, point) in [("cpu", NSPoint(x: 80, y: 120)), ("gpu", NSPoint(x: 255, y: 120)),
                                      ("memory", NSPoint(x: 80, y: 270)), ("network", NSPoint(x: 255, y: 270))] {
                    positions.start(host: host)
                    click(host, point)
                    await settle(0.5)
                    positions.stop(name: tag + "-" + name + "-open")
                    check(panel.naturalContentSize.height > overview + 40, tag + " " + name + " position trace actually opens detail")
                    positions.start(host: host)
                    click(host, point)
                    await settle(0.5)
                    positions.stop(name: tag + "-" + name + "-close")
                    check(abs(panel.naturalContentSize.height - overview) < 0.5, tag + " " + name + " position trace restores overview")
                }
                previewPopover.close()
                continue
            }
            if CommandLine.arguments.contains("--detail-handoff-only") {
                await verifyDetailHandoff(panel: panel, host: host, overview: overview)
                previewPopover.close()
                print("PASS: focused detail handoff checks")
                completion()
                return
            }
            if CommandLine.arguments.contains("--detail-mid-only") {
                click(host, NSPoint(x: 80, y: 120))
                await settle(0.14)
                let visible = panel.view.convert(NSRect(origin: .zero, size: host.window!.frame.size), from: nil)
                print("MIDPOINT window=\(host.window!.frame) viewport=\(panel.view.frame) bounds=\(panel.view.bounds) visible=\(visible) body=\(host.frame) insets=\(panel.view.safeAreaInsets)")
                for view in panel.view.subviews { print("MIDVIEW \(type(of: view)) frame=\(view.frame) bounds=\(view.bounds)") }
                var ancestor = panel.view.superview
                while let view = ancestor {
                    print("MIDANCESTOR \(type(of: view)) frame=\(view.frame) bounds=\(view.bounds) clips=\(view.clipsToBounds)")
                    ancestor = view.superview
                }
                save(host, name: "detail-mid-native", layout: false)
                await settle(0.4)
                previewPopover.close()
                completion()
                return
            }
            let cases = [("cpu", NSPoint(x: 80, y: 120)), ("gpu", NSPoint(x: 255, y: 120)),
                         ("memory", NSPoint(x: 80, y: 270)), ("network", NSPoint(x: 255, y: 270))]
            for (name, point) in reduced ? [cases[0], cases[2]] : cases {
                await focusedDetailTrace(tag + "-" + name + "-open", reduced: reduced, panel: panel, host: host) { click(host, point) }
                check(panel.naturalContentSize.height > overview + 40, tag + " " + name + " expands to actual natural detail size")
                state(tag + "-" + name + "-expanded", panel: panel, host: host)
                await focusedDetailTrace(tag + "-" + name + "-close", reduced: reduced, panel: panel, host: host) {
                    clickActualDetailClose(tag + "-" + name, panel: panel, host: host)
                }
                check(abs(panel.naturalContentSize.height - overview) < 0.5, tag + " close button restores exact overview size")
            }
            click(host, cases[0].1)
            await settle(0.4)
            for (_, point) in cases.dropFirst() {
                click(host, point)
                await settle(0.4)
                check(panel.naturalContentSize.height > overview + 40, tag + " metric switch keeps detail expanded")
            }
            click(host, cases[3].1)
            await settle(0.08)
            click(host, cases[0].1)
            await settle(0.08)
            click(host, cases[0].1)
            await settle(0.4)
            check(abs(panel.naturalContentSize.height - overview) < 0.5, tag + " interrupted close-open-close settles without residual height")
            if !reduced {
                click(host, cases[0].1)
                await settle(0.14)
                let insets = panel.view.safeAreaInsets
                print("MIDPOINT: window=\(host.window!.frame) viewport=\(panel.view.frame) body=\(host.frame) insets=\(insets)")
                for view in panel.view.subviews { print("MIDVIEW: \(type(of: view)) frame=\(view.frame)") }
                save(host, name: "detail-mid-native", layout: false)
                await settle(0.4)
                click(host, cases[0].1)
                await settle(0.4)
                // 下方机器信息保持原来的真实交互与状态，原生 hosting 不应随展开重建。
                for _ in 0..<6 { click(host, NSPoint(x: 175, y: 390)); await settle(0.13) }
                await settle(0.2)
                save(host, name: "detail-tail-state-native")
            }
        }
        previewPopover.close()
        let sliderOnly = CommandLine.arguments.contains("--slider-only")
        try! JSONSerialization.data(withJSONObject: ["passedAssertions": nativeChecks.count, "checks": nativeChecks,
            "geometry": geometryRecords], options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent(sliderOnly ? "slider-results.json" : "detail-results.json"))
        print("PASS: \(nativeChecks.count) focused \(sliderOnly ? "slider" : "detail animation") assertions; unrelated native checks skipped")
        completion()
    }
}

func runExtendedNativeChecks(completion: @escaping () -> Void) {
    Task { @MainActor in
        originalTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        probeReducedTransparency = originalTransparency
        originalMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        probeReducedMotion = originalMotion
        guard let original = class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("accessibilityDisplayShouldReduceMotion")),
              let replacement = class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.panelProbeReducedMotion)) else { fail("isolated Reduce Motion accessor") }
        method_exchangeImplementations(original, replacement)
        guard let originalGlass = class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("accessibilityDisplayShouldReduceTransparency")),
              let replacementGlass = class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.panelProbeReducedTransparency)) else { fail("isolated Reduce Transparency accessor") }
        method_exchangeImplementations(originalGlass, replacementGlass)
        defer {
            method_exchangeImplementations(original, replacement)
            method_exchangeImplementations(originalGlass, replacementGlass)
        }
        for (tag, reduced, opaque) in [("normal", false, false), ("reduced", true, false), ("opaque", true, true)] {
            probeReducedMotion = reduced
            probeReducedTransparency = opaque
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
            await settle(0.10)
            let positions = RootJumpRecorder()
            let (panel, controller) = await hostPanel(reduced: reduced, positions: positions)
            let host = controller.view
            let overview = panel.naturalContentSize.height
            state(tag + "-overview", panel: panel, host: host)
            save(host, name: tag + "-overview-native")
            await verifyOverviewControls(tag, panel: panel, host: host)
            await verifyHover(tag, "cpu", at: NSPoint(x: 30, y: 100),
                              region: NSRect(x: 14, y: 78, width: 162, height: 136),
                              quiet: NSRect(x: 200, y: 275, width: 60, height: 34), host: host)
            await verifyMagneticEdges(tag, reduced: reduced, panel: panel, host: host)
            let viewAX = accessibilityElements(host.window as Any).map { element in
                ["identifier": accessibilityAttribute(element, "accessibilityIdentifier") as? String ?? "",
                 "label": accessibilityAttribute(element, "accessibilityLabel") as? String ?? "",
                 "value": String(describing: accessibilityAttribute(element, "accessibilityValue") ?? "")]
            }
            try! JSONSerialization.data(withJSONObject: viewAX, options: [.prettyPrinted, .sortedKeys])
                .write(to: output.appendingPathComponent(tag + "-ax-tree.json"))

            press("打开显示与外观设置", in: host)
            await settle()
            let settingsHeight = panel.naturalContentSize.height
            check(settingsHeight > 400 && settingsHeight < overview, tag + " actual gear click switches to shorter settings")
            state(tag + "-settings", panel: panel, host: host)
            save(host, name: tag + "-settings-native")
            if opaque {
                let before = preferences.panelTransparency
                click(host, NSPoint(x: 337, y: 299))
                await settle()
                check(preferences.panelTransparency == before, "opaque native transparency slider is disabled")
            } else {
                await verifyHover(tag, "slider", at: NSPoint(x: 200, y: 299),
                                  region: NSRect(x: 10, y: 283, width: 340, height: 32),
                                  quiet: NSRect(x: 30, y: 260, width: 60, height: 30), host: host)
            }
            await verifyHover(tag, "restore", at: NSPoint(x: 36, y: host.bounds.height - 32),
                              region: NSRect(x: 14, y: host.bounds.height - 44, width: 332, height: 31),
                              quiet: NSRect(x: 30, y: 260, width: 60, height: 30), host: host)
            await verifyHover(tag, "login", at: NSPoint(x: 88, y: host.bounds.height - 73.5),
                              region: NSRect(x: 60, y: host.bounds.height - 90.5, width: 56, height: 34),
                              quiet: NSRect(x: 30, y: 260, width: 60, height: 30), host: host)
            for (x, interval) in [(57.0, 0.5), (139.0, 1.0), (222.0, 2.0), (304.0, 5.0)] {
                click(host, NSPoint(x: x, y: 91))
                await settle(0.10)
                check(preferences.refreshInterval == interval, tag + " refresh segment " + String(interval) + " binds through actual click")
            }
            for (x, layout) in [(57.0, MenuBarLayout.auto), (139.0, .full), (222.0, .compact), (304.0, .minimal)] {
                click(host, NSPoint(x: x, y: 160))
                await settle(0.10)
                check(preferences.menuBarLayout == layout, tag + " layout segment " + layout.rawValue + " binds through actual click")
            }
            let loginMock = SMAppService.mainApp
            let previousRegistrations = loginMock.registerCalls
            let previousUnregistrations = loginMock.unregisterCalls
            click(host, NSPoint(x: 88, y: host.bounds.height - 73.5))
            await settle(0.10)
            check(loginMock.registerCalls == previousRegistrations + 1, tag + " native login toggle invokes only mocked registration")
            click(host, NSPoint(x: 88, y: host.bounds.height - 73.5))
            await settle(0.10)
            check(loginMock.unregisterCalls == previousUnregistrations + 1, tag + " native login toggle invokes only mocked unregistration")
            press("恢复显示默认值", in: host)
            await settle(0.10)
            check(preferences.refreshInterval == Preferences.DisplayDefaults.refreshInterval &&
                  preferences.menuBarLayout == Preferences.DisplayDefaults.menuBarLayout &&
                  preferences.menuBarEffect == Preferences.DisplayDefaults.menuBarEffect &&
                  preferences.panelTransparency == Preferences.DisplayDefaults.panelTransparency,
                  tag + " isolated restore button resets native settings bindings")
            press("返回指标面板", in: host)
            await settle()
            check(abs(panel.naturalContentSize.height - overview) < 0.5, tag + " actual back click restores overview natural height")
            state(tag + "-overview-return", panel: panel, host: host)

            for (name, point) in [("cpu", NSPoint(x: 80, y: 120)), ("gpu", NSPoint(x: 255, y: 120)),
                                   ("memory", NSPoint(x: 80, y: 270)), ("network", NSPoint(x: 255, y: 270))] {
                positions.start(host: host)
                let opening = await detailFrames(tag + "-" + name + "-open", panel: panel, host: host) { click(host, point) }
                positions.stop(name: tag + "-" + name + "-open")
                verifyDetailFrames(opening, name: tag + " " + name + " detail opening", reduced: reduced)
                check(panel.naturalContentSize.height > overview + 40, tag + " " + name + " native metric click expands detail")
                state(tag + "-" + name + "-detail", panel: panel, host: host)
                save(host, name: tag + "-" + name + "-detail")
                positions.start(host: host)
                let closing = await detailFrames(tag + "-" + name + "-close", panel: panel, host: host) { click(host, point) }
                positions.stop(name: tag + "-" + name + "-close")
                verifyDetailFrames(closing, name: tag + " " + name + " detail closing", reduced: reduced)
                check(abs(panel.naturalContentSize.height - overview) < 0.5, tag + " " + name + " second click collapses detail")
            }

            click(host, NSPoint(x: 80, y: 120))
            await settle()
            for point in [NSPoint(x: 255, y: 120), NSPoint(x: 80, y: 270), NSPoint(x: 255, y: 270)] {
                let switching = await detailFrames(tag + "-detail-switch-\(Int(point.x))-\(Int(point.y))", panel: panel, host: host) { click(host, point) }
                check(switching.allSatisfy { $0["body"]! > overview + 40 }, tag + " changing metric keeps detail expanded")
            }
            let dismissing = await detailFrames(tag + "-detail-dismiss", panel: panel, host: host) { clickActualDetailClose(tag + "-detail-dismiss", panel: panel, host: host) }
            verifyDetailFrames(dismissing, name: tag + " detail close button", reduced: reduced)
            check(abs(panel.naturalContentSize.height - overview) < 0.5, tag + " close button restores overview height")
            click(host, NSPoint(x: 80, y: 120))
            await settle(0.08)
            click(host, NSPoint(x: 80, y: 120))
            await settle(0.06)
            click(host, NSPoint(x: 255, y: 120))
            await settle(0.36)
            check(panel.naturalContentSize.height > overview + 40, tag + " rapid reversal and metric switch settle expanded")
            clickActualDetailClose(tag + "-rapid-reversal", panel: panel, host: host)
            await settle()
            check(abs(panel.naturalContentSize.height - overview) < 0.5, tag + " rapid reversal leaves no detail height behind")

            // 鼠标实际进入机器信息栏。指标采样停止，不用变化的读数制造图像差异。
            hover(host, NSPoint(x: -20, y: 390))
            await settle()
            let neutral = bodyBitmap(host, name: tag + "-hover-neutral")
            hover(host, NSPoint(x: 32, y: 380))
            await settle(0.5)
            save(host, name: tag + "-hover-left-native")
            let left = bodyBitmap(host, name: tag + "-hover-left")
            hover(host, NSPoint(x: 327, y: 420))
            await settle(0.5)
            save(host, name: tag + "-hover-right-native")
            let right = bodyBitmap(host, name: tag + "-hover-right")
            let cardRect = NSRect(x: 14, y: 365, width: 332, height: 73)
            let activationDiff = difference(neutral, left, rect: cardRect, size: host.bounds.size)
            let directionDiff = difference(left, right, rect: cardRect, size: host.bounds.size)
            check(darkFraction(left, rect: cardRect, size: host.bounds.size) < 0.10 &&
                  darkFraction(right, rect: cardRect, size: host.bounds.size) < 0.10,
                  tag + " device glass has no black blocks at either pointer edge")
            print("PIXELS \(tag): hover activation=\(activationDiff), direction=\(directionDiff)")
            check(activationDiff > 0.0001, tag + " actual hover produces a rendered card change")
            if reduced {
                check(directionDiff < 0.002, "reduced hover remains centered instead of following pointer")
            } else {
                check(directionDiff > 0.0001, "normal reflection or perspective follows actual pointer position")
            }
            let shadowLayers = allViews(host).compactMap(\.layer).flatMap(allLayers).filter { $0.shadowOpacity > 0.001 }
            check(shadowLayers.isEmpty, tag + " live SwiftUI hosting hierarchy has no active custom layer shadow")
            check(panel.naturalContentSize.height == overview && host.bounds.width == 360, tag + " hover keeps natural geometry fixed")
            hover(host, NSPoint(x: -20, y: 390))
            await settle()
            let idle = bodyBitmap(host, name: tag + "-egg-idle")
            for _ in 0..<6 { click(host, NSPoint(x: 175, y: 390)); await settle(0.13) }
            await settle(0.20)
            save(host, name: tag + "-egg-celebration-native")
            let celebration = bodyBitmap(host, name: tag + "-egg-celebration")
            let textRect = NSRect(x: 47, y: 404, width: 270, height: 27)
            let celebrationDiff = difference(idle, celebration, rect: textRect, size: host.bounds.size)
            print("PIXELS \(tag): celebration text=\(celebrationDiff)")
            check(celebrationDiff > 0.003, tag + " six real clicks replace rendered memory row with celebration prompt")
            check(panel.naturalContentSize.height == overview && host.bounds.width == 360, tag + " celebration does not resize panel")
            await settle(1.95)
            let restored = bodyBitmap(host, name: tag + "-egg-restored")
            save(host, name: tag + "-egg-restored-native")
            let restoreDiff = difference(idle, restored, rect: textRect, size: host.bounds.size)
            print("PIXELS \(tag): restored text=\(restoreDiff)")
            check(restoreDiff < 0.002, tag + " celebration automatically restores exact rendered memory row")

            for _ in 0..<3 { click(host, NSPoint(x: 175, y: 390)); await settle(0.10) }
            await settle(1.5)
            for _ in 0..<3 { click(host, NSPoint(x: 175, y: 390)); await settle(0.10) }
            let partial = bodyBitmap(host, name: tag + "-egg-timeout-partial")
            check(difference(idle, partial, rect: textRect, size: host.bounds.size) < 0.002,
                  tag + " abandoned combo expires and next three clicks do not celebrate")
            press("打开显示与外观设置", in: host)
            await settle(0.30)
            press("返回指标面板", in: host)
            await settle(0.30)
            for _ in 0..<3 { click(host, NSPoint(x: 175, y: 390)); await settle(0.10) }
            let afterNavigation = bodyBitmap(host, name: tag + "-egg-cancelled-navigation")
            check(difference(idle, afterNavigation, rect: textRect, size: host.bounds.size) < 0.002,
                  tag + " page disappearance cancels previous partial combo")
            for _ in 0..<3 { click(host, NSPoint(x: 175, y: 390)); await settle(0.10) }
            press("打开显示与外观设置", in: host)
            await settle(0.30)
            press("返回指标面板", in: host)
            await settle(0.30)
            click(host, NSPoint(x: 175, y: 390))
            await settle(1.05)
            for _ in 0..<5 { click(host, NSPoint(x: 175, y: 390)); await settle(0.13) }
            await settle(0.20)
            let cancelled = bodyBitmap(host, name: tag + "-egg-cancelled-celebration-new-round")
            check(difference(idle, cancelled, rect: textRect, size: host.bounds.size) > 0.003,
                  tag + " old celebration task cancelled on navigation cannot clear a new six-click round")
            await settle(1.95)
            check(difference(idle, bodyBitmap(host, name: tag + "-egg-new-round-restored"), rect: textRect, size: host.bounds.size) < 0.002,
                  tag + " new celebration after cancellation also restores memory row")
            state(tag + "-final", panel: panel, host: host)
        }
        probeReducedTransparency = originalTransparency
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        previewPopover.close()
        await controllerChecks()
        await verifyIridescentFilm()
        probeReducedMotion = originalMotion
        nativeNotes.append("Reduce Transparency is exercised with a process-only NSWorkspace getter replacement; opaque screenshots and disabled slider are checked without changing system preferences.")
        nativeNotes.append("Reduce Motion uses an isolated process-only NSWorkspace getter replacement plus native accessibility-change notification; SwiftUI branch is verified by centered hover output. It does not change macOS settings and is not OS-setting end-to-end validation.")
        nativeNotes.append("Screenshots with '-native' are full WindowServer crops at exact native window frame, including arrow/glass; '-body' are WindowServer crops of only the SwiftUI body. A probe-only neutral backdrop prevents underlying conversations from appearing.")
        nativeNotes.append("Pixel checks establish hover rendering changes and celebration memory-row replacement/restoration; they do not certify typography sharpness or subjective glass quality.")
        nativeNotes.append("Native menu reflection was checked with synthesized local NSEvent tracking callbacks delivered to the probe-owned production glass view. CG pointer movement alone did not trigger that receiver here, so physical menu tracking is not certified. SwiftUI card hover was exercised with actual CG pointer movement and WindowServer pixel evidence.")
        nativeNotes.append("Star hover frame checks compare the source bitmap with submitted CALayer.contents PNG pixels at two frame times and preserve held model transforms/cached glyphs. They do not certify WindowServer presentation or multi-display replicant pixels.")
        nativeNotes.append("The in-process SwiftUI accessibility tree was unavailable here; fallback NSEvent mouse clicks verify real bindings, while AX semantic/value end-to-end checks are not certified.")
        nativeNotes.append("Frame geometry observations are not a 60Hz frame-time performance certification.")
        try! JSONSerialization.data(withJSONObject: ["passedAssertions": nativeChecks.count,
            "checks": nativeChecks, "geometryStateCount": geometryRecords.count,
            "geometry": geometryRecords, "limitations": nativeNotes], options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("native-results.json"))
        print("PASS: \(nativeChecks.count) substantive native assertions, \(geometryRecords.count) measured geometry states")
        completion()
    }
}
