import AppKit
import Foundation

/// 状态栏排版方式。
enum MenuBarLayout: String, CaseIterable {
    /// 自动：优先单行显示，空间不够时逐级换用更窄的两行样式
    case auto
    /// 单行：`↓2.9M  CPU 30  GPU 60  MEM 62`，所有指标挤在一行
    case full
    /// 两行：网速 + 内存 / CPU + GPU（两行宽度接近，比三个指标挤一行窄约 40pt）
    case compact
    /// 两行极简：下行速度 + 三个不带标签的百分比
    case minimal

    var title: String {
        switch self {
        case .auto: return "自动适应"
        case .full: return "单行（全部指标）"
        case .compact: return "两行（带标签）"
        case .minimal: return "两行（极简）"
        }
    }

    var detail: String? {
        switch self {
        case .auto: return "优先单行，不够自动变窄"
        case .full: return "约 215pt 宽"
        case .compact: return "约 110pt 宽"
        case .minimal: return "约 80pt 宽"
        }
    }
}

/// 实际绘制时采用的密度档位。
enum MenuBarDensity {
    case full
    case compact
    case minimal
}

/// 把指标画成状态栏图片。
///
/// 两个要点：
/// 1. 用自绘图片而不是 `attributedTitle`，因为状态栏项一旦跨过刘海区域就完全不会绘制，
///    自绘可以精确控制宽度；
/// 2. **每一段都按"最宽可能值"预留固定宽度**（例如百分比永远占 `C100` 的宽度），
///    这样数值变化时整条读数宽度恒定，状态栏里不会左右跳动。
enum MenuBarImage {
    /// 各槽位文字的排版宽度缓存（键含字号与字重）
    private static var slotWidthCache: [String: CGFloat] = [:]

    /// 一段内容。`slot` 是预留宽度所用的"最宽形态"，nil 表示按实际文字宽度。
    private struct Segment {
        let text: String
        let color: NSColor
        let weight: NSFont.Weight
        var slot: String?
    }

    static func render(
        snapshot: MetricsSnapshot,
        preferences: Preferences,
        appearance: NSAppearance?,
        density: MenuBarDensity,
        effect: MenuBarEffect = .off,
        effectElapsed: Double? = nil,
        includesBackground: Bool = true
    ) -> NSImage? {
        let rows = buildRows(snapshot: snapshot, preferences: preferences, density: density)
        guard !rows.isEmpty else {
            // 指标全被关掉时给一个占位图标：否则状态栏项会变成一块空白，
            // 虽然还能点开面板，但根本找不到它。
            let symbol = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "SysPulse")
            symbol?.size = NSSize(width: 15, height: 15)
            symbol?.isTemplate = true     // 交给系统按菜单栏明暗着色
            return symbol
        }

        let fontSize: CGFloat
        let lineHeight: CGFloat
        switch density {
        // 字号是排版的关键参数：调大一号（+1pt）会让每段文字变宽，
        // 整条图标也跟着变宽（实测单行 213→229pt），菜单栏放不下就会被折叠。
        // 试过 +1，观感"超距"（槽位之间空得明显），所以维持原值。
        case .full: fontSize = 11.5; lineHeight = 14.5
        case .compact: fontSize = 10.5; lineHeight = 13.5
        case .minimal: fontSize = 10.0; lineHeight = 13
        }
        let spacing: CGFloat = 4
        let horizontalPadding: CGFloat = 3

        // 字重缓存。⚠️ 原来写死成 medium / semibold 两档（`weight == .semibold ? … : …`），
        // 想试别的字重就得改结构；现在按字重缓存，任意档都能直接传。
        var fontCache: [NSFont.Weight: NSFont] = [:]
        func font(_ weight: NSFont.Weight) -> NSFont {
            if let cached = fontCache[weight] { return cached }
            let made = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: weight)
            fontCache[weight] = made
            return made
        }

        // ⚠️ **文字要够"实"，否则在浅色动效上看着发虚。**
        //
        // 用户反馈"文字不够锐利"后逐项量过，结论是**问题不在抗锯齿**：
        //   · 和系统时钟逐像素比：边缘上升都是 2px、中间调 11.3% vs 12.0% —— 一样锐利；
        //   · 也**不是**分数坐标造成的：macOS 本来就用亚像素定位渲染文字
        //     （实测各段落点偏离整数 0.2~1.0 设备像素，系统自己的时钟也一样）。
        // 真正的原因是**对比度与笔画粗细**：11.5pt 的白字压在 V79~82% 的粉彩上，
        // medium 字重的笔画太细，抗锯齿的过渡像素和底色糊在一起。
        //
        // 修法是**把字重比系统默认加重一档**（见 `buildRows` 里的 labelWeight / metricWeight）。
        // 实测（动效关闭、背景均匀，同一个文字区）：
        //   笔画核心占比 28.1% → 31.3%（+11%，笔画更实心）
        //   中间调占比   12.3% → 11.5%（发虚的过渡像素更少）
        //   文字宽       394px → 399px（+2.5pt，因为等宽数字的字宽不随字重变，可以忽略）
        //
        // ⚠️ **试过但没用**：给文字加一层暗色描边阴影（`NSShadow`，blur 0.7 / 黑 55%）。
        // 观感几乎无差别，字重加重之后叠阴影反而发闷发脏。所以没采用。
        // 如果哪天要把动效做得更亮、白字对比度进一步下降，**阴影是那时候该拿起来的第一张牌**
        // （比继续加字重干净）。

        // 槽位字符串是固定的一小撮，宽度量一次就够，没必要每秒重新排版
        func textWidth(_ text: String, _ weight: NSFont.Weight) -> CGFloat {
            let key = "\(fontSize)|\(weight.rawValue)|\(text)"
            if let cached = slotWidthCache[key] { return cached }
            let width = NSAttributedString(string: text, attributes: [.font: font(weight)]).size().width
            slotWidthCache[key] = width
            return width
        }

        // ⚠️ **文字阴影：给"浅色动效底"准备的杠杆**（2026-10-01 启用）。
        //
        // 起因：用户要"浅粉色 + 浅蓝色"，而底色越浅、白字越糊
        // （实测浅色底白字只有 2.2:1，流光那种中等明度底是 3.8:1）。
        // 阴影把字形**紧邻的一圈压暗**，等于在字和底之间加一道过渡，
        // 局部对比度上去了，白字就"拔"出来了 —— 而不用把整个动效压暗（那会丢掉"浅"）。
        //
        // 参数是量出来的：blur 越大会越糊（等于又制造一层灰），
        // 所以用**几乎没有模糊的紧贴阴影**，只压暗紧邻的一圈。
        let textShadowEnabled = true
        let textShadow: NSShadow? = {
            guard textShadowEnabled else { return nil }
            let sh = NSShadow()
            sh.shadowColor = NSColor.black.withAlphaComponent(0.45)
            sh.shadowBlurRadius = 0.8
            sh.shadowOffset = NSSize(width: 0, height: -0.6)
            return sh
        }()
        _ = textShadow

        // 逐段排布：每段占「最宽形态」的宽度，实际文字画在段内固定起点
        var laidOut: [[(segment: Segment, x: CGFloat)]] = []
        var maxWidth: CGFloat = 0
        for row in rows {
            var x: CGFloat = 0
            var items: [(Segment, CGFloat)] = []
            for segment in row {
                items.append((segment, x))
                // 槽位宽度一定不小于实际文字，所以直接按槽位排版，不用量实际值
                let reserved = segment.slot.map { textWidth($0, segment.weight) }
                    ?? textWidth(segment.text, segment.weight)
                x += reserved
            }
            maxWidth = max(maxWidth, x)
            laidOut.append(items)
        }

        let size = NSSize(
            width: ceil(maxWidth) + horizontalPadding * 2,
            height: CGFloat(laidOut.count) * lineHeight + (CGFloat(laidOut.count) - 1) + spacing
        )

        func draw() {
            for (rowIndex, items) in laidOut.enumerated() {
                let offset = CGFloat(laidOut.count - 1 - rowIndex) * (lineHeight + 1)
                for (segment, x) in items {
                    var attributes: [NSAttributedString.Key: Any] = [
                        .font: font(segment.weight),
                        .foregroundColor: segment.color
                    ]
                    if let textShadow { attributes[.shadow] = textShadow }
                    NSAttributedString(string: segment.text, attributes: attributes)
                        .draw(at: NSPoint(x: horizontalPadding + x, y: offset + spacing / 2))
                }
            }
        }

        func drawContent() {
            if includesBackground {
                let foreground = NSImage(size: size, flipped: false) { _ in
                    draw()
                    return true
                }
                drawEffect(size: size, appearance: appearance, effect: effect, elapsed: effectElapsed,
                           foreground: foreground)
            }
            draw()
        }
        let image = NSImage(size: size, flipped: false) { _ in
            if let appearance {
                appearance.performAsCurrentDrawingAppearance { drawContent() }
            } else {
                drawContent()
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    private struct FrozenStarKey: Equatable {
        let size: NSSize
        let appearance: String
        let foreground: ObjectIdentifier?
        let stars: Bool
        let silks: Bool
        let scale: CGFloat
    }
    private static var frozenStarKey: FrozenStarKey?
    private static var frozenStarImage: NSImage?
    private static var frozenStarForeground: NSImage?

    struct ParticleWake {
        let origin: CGPoint
        let direction: CGVector
        let amplitude: CGFloat
    }

    static func background(size: NSSize, appearance: NSAppearance?, effect: MenuBarEffect,
                           elapsed: Double?, foreground: NSImage? = nil, includesStars: Bool = true,
                           includesSilks: Bool = true, backingScale: CGFloat = 2,
                           rasterize: Bool = false, particleWakes: [ParticleWake] = []) -> NSImage? {
        guard effect != .off, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        if effect == .iridescent || rasterize {
            // 菜单栏正常合成与系统副本复用这张位图，不再各自执行绘图回调。
            let scale = backingScale.isFinite ? max(1, backingScale) : 2
            let time = elapsed.flatMap { $0.isFinite ? $0 : nil } ?? 0
            let frozenKey = effect == .iridescent && time == 0 ? FrozenStarKey(size: size,
                appearance: (appearance ?? NSAppearance.currentDrawing()).name.rawValue,
                foreground: foreground.map { ObjectIdentifier($0) },
                stars: includesStars, silks: includesSilks, scale: scale) : nil
            if let frozenKey, frozenStarKey == frozenKey, let frozenStarImage { return frozenStarImage }
            let width = Int(ceil(size.width * scale))
            let height = Int(ceil(size.height * scale))
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32),
                  let bytes = bitmap.bitmapData,
                  let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
            bytes.initialize(repeating: 0, count: width * height * 4)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.cgContext.scaleBy(x: scale, y: scale)
            // 像素对齐时直接写入最终帧，省掉一次底图分配和拷贝。
            let pixelAligned = scale <= 4 && size.width * scale == CGFloat(width) && size.height * scale == CGFloat(height)
            let draw = {
                if effect == .glow && pixelAligned {
                    drawGlow(size: size, appearance: appearance, elapsed: elapsed, foreground: foreground,
                             particleWakes: particleWakes, destination: (bytes, scale))
                } else {
                    drawEffect(size: size, appearance: appearance, effect: effect, elapsed: elapsed,
                               foreground: foreground, includesStars: includesStars, includesSilks: includesSilks,
                               particleWakes: particleWakes)
                }
            }
            if let appearance { appearance.performAsCurrentDrawingAppearance(draw) }
            else { draw() }
            context.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
            bitmap.size = size
            let image = NSImage(size: size)
            image.addRepresentation(bitmap)
            image.isTemplate = false
            if let frozenKey {
                frozenStarKey = frozenKey
                frozenStarImage = image
                frozenStarForeground = foreground
            }
            return image
        }
        let image = NSImage(size: size, flipped: false) { _ in
            let draw = {
                drawEffect(size: size, appearance: appearance, effect: effect, elapsed: elapsed,
                           foreground: foreground, includesStars: includesStars, includesSilks: includesSilks,
                           particleWakes: particleWakes)
            }
            if let appearance { appearance.performAsCurrentDrawingAppearance(draw) }
            else { draw() }
            return true
        }
        image.isTemplate = false
        return image
    }

    /// 各背景独立绘制；星点模式的水纹与微粒共用同一时间，水色与字面保持稳定。
    static func drawEffect(size: NSSize, appearance: NSAppearance? = nil,
                           effect: MenuBarEffect, elapsed: Double?, foreground: NSImage? = nil,
                           includesStars: Bool = true, includesSilks: Bool = true,
                           particleWakes: [ParticleWake] = []) {
        guard effect != .off, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return }
        if effect == .iridescent {
            drawLiquidStarGlass(size: size, appearance: appearance, elapsed: elapsed,
                                foreground: foreground, includesStars: includesStars, includesSilks: includesSilks)
            return
        }
        guard let elapsed, elapsed.isFinite else { return }
        switch effect {
        case .glow:
            drawGlow(size: size, appearance: appearance, elapsed: elapsed, foreground: foreground,
                     particleWakes: particleWakes)
        case .diffuse: drawDiffuse(size: size, elapsed: elapsed)
        case .off, .iridescent: return
        }
    }

    private static var cachedStarMaskSource: NSImage?
    private static var cachedStarMask: NSImage?

    private static func starMask(for foreground: NSImage?) -> NSImage? {
        guard let foreground else { return nil }
        if cachedStarMaskSource === foreground { return cachedStarMask }
        let width = Int(ceil(foreground.size.width * 2))
        let height = Int(ceil(foreground.size.height * 2))
        guard width > 0, height > 0,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                  colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32),
              let bytes = bitmap.bitmapData,
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        bytes.initialize(repeating: 0, count: width * height * 4)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        foreground.draw(in: NSRect(x: 0, y: 0, width: width, height: height),
                        from: .zero, operation: .copy, fraction: 1)
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        // 从有字面的像素向外扩一 pt（2px），而不是对每个背景像素搜索邻域。
        let blocked = Self.dilateStarMask(rgba: UnsafePointer(bytes), width: width, height: height)
        for index in blocked.indices {
            let value = blocked[index]
            let offset = index * 4
            bytes[offset] = value
            bytes[offset + 1] = value
            bytes[offset + 2] = value
            bytes[offset + 3] = value
        }
        bitmap.size = foreground.size
        let mask = NSImage(size: foreground.size)
        mask.addRepresentation(bitmap)
        cachedStarMaskSource = foreground
        cachedStarMask = mask
        return mask
    }

    /// 二值保护区：只扩张 alpha > 12 的字面像素。半径 2px 的圆在各行宽度为 1/3/5/3/1。
    static func dilateStarMask(rgba: UnsafePointer<UInt8>, width: Int, height: Int) -> [UInt8] {
        var blocked = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width where rgba[(row + x) * 4 + 3] > 12 {
                for dy in max(-2, -y)...min(2, height - 1 - y) {
                    let reach = 2 - abs(dy)
                    let destination = row + dy * width
                    for nx in max(0, x - reach)...min(width - 1, x + reach) {
                        blocked[destination + nx] = 255
                    }
                }
            }
        }
        return blocked
    }

    private struct LiquidStar {
        let speed: CGFloat
        let phase: Double
        let originX: Double
        let originY: Double
    }
    private struct LiquidStarGroup {
        let radius: CGFloat
        let color: CGColor
        var stars: [LiquidStar] = []
    }
    private static var cachedLiquidStarCount = 0
    private static var cachedLiquidStars: [LiquidStarGroup] = []

    private static func liquidStars(count: Int) -> [LiquidStarGroup] {
        if count == cachedLiquidStarCount { return cachedLiquidStars }
        func random(_ seed: Double) -> Double {
            let value = sin(seed * 127.1 + 311.7) * 43758.5453
            return value - floor(value)
        }
        let extraGoldCount = max(40, count / 6)
        let gold = NSColor(calibratedRed: 1, green: 0.84, blue: 0.50, alpha: 1)
        // 参数只随候选数变化，缓存限于当前排版，不累积历史尺寸。
        var groups = [(0.24, 0.43), (0.36, 0.55), (0.50, 0.68)].flatMap { (radius: CGFloat, alpha: CGFloat) in
            [NSColor.white, gold].map { LiquidStarGroup(radius: radius, color: $0.withAlphaComponent(alpha).cgColor) }
        }
        for index in 0..<(count + extraGoldCount) where index % 4 != 3 {
            let seed = Double(index)
            let size = index % 17 == 0 ? 2 : index % 5 == 0 ? 1 : 0
            let isGold = index >= count || random(seed + 911) < 0.22
            groups[size * 2 + (isGold ? 1 : 0)].stars.append(
                LiquidStar(speed: 7 + random(seed + 137) * 14,
                           phase: random(seed + 293) * .pi * 2,
                           originX: random(seed + 1), originY: random(seed + 71)))
        }
        cachedLiquidStarCount = count
        cachedLiquidStars = groups
        return cachedLiquidStars
    }

    /// 用同一个流场弯曲水纹和星点。两层波的传播速度不同，让水纹在前进时舒展。
    private static func liquidFlowOffset(x: CGFloat, phase: Double) -> CGFloat {
        1.5 * sin(x * 0.105 - phase) + 0.6 * sin(x * 0.19 + 2 * phase)
    }

    /// 让高光完全游出胶囊后再从另一端进入。先对时间取余，长时间运行也保留帧间精度。
    private static func liquidFlowPosition(origin: Double, span: CGFloat, speed: CGFloat, time: Double) -> CGFloat {
        let cycle = span / speed
        let progress = origin + time.truncatingRemainder(dividingBy: cycle) / cycle
        return (progress - floor(progress)) * span
    }

    private static func drawLiquidCurrent(in cg: CGContext, size: NSSize, time: Double, dark: Bool) {
        let phase = time.truncatingRemainder(dividingBy: 7) * (2 * .pi / 7)
        let lanes: [(origin: Double, y: CGFloat, speed: CGFloat, length: CGFloat)] = size.height > 25
            ? [(0.23, 0.87, 15, 29), (0.66, 0.50, 18, 34), (0.47, 0.13, 11, 25)]
            : [(0.24, 0.84, 15, 32), (0.70, 0.16, 12, 27), (0.54, 0.80, 20, 24)]
        let tint = dark ? NSColor(calibratedRed: 0.62, green: 0.91, blue: 1, alpha: 1)
                        : NSColor(calibratedRed: 0.12, green: 0.55, blue: 0.84, alpha: 1)
        let colors = [tint.withAlphaComponent(0), tint.withAlphaComponent(dark ? 0.43 : 0.28),
                      NSColor.white.withAlphaComponent(dark ? 0.70 : 0.69), tint.withAlphaComponent(0)]
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: colors.map { $0.cgColor } as CFArray, locations: [0, 0.34, 0.72, 1])
        for lane in lanes {
            let center = liquidFlowPosition(origin: lane.origin, span: size.width + 48, speed: lane.speed, time: time) - 24
            let length = min(lane.length, size.width * 0.32) * (0.88 + 0.12 * cos(phase + lane.origin * 6))
            let y = lane.y * size.height
            let startX = center - length * 0.58
            let endX = center + length * 0.42
            let start = CGPoint(x: startX, y: y + liquidFlowOffset(x: startX, phase: phase))
            let end = CGPoint(x: endX, y: y + liquidFlowOffset(x: endX, phase: phase))
            let left = CGPoint(x: startX + length * 0.30, y: y + liquidFlowOffset(x: startX + length * 0.30, phase: phase))
            let right = CGPoint(x: endX - length * 0.25, y: y + liquidFlowOffset(x: endX - length * 0.25, phase: phase))
            let crest = 1.05 + 0.35 * sin(phase + lane.origin * 6)
            let ripple = CGMutablePath()
            ripple.move(to: start)
            ripple.addCurve(to: end, control1: CGPoint(x: left.x, y: left.y + crest),
                           control2: CGPoint(x: right.x, y: right.y + crest * 2))
            ripple.addCurve(to: start, control1: CGPoint(x: right.x, y: right.y - crest * 1.6),
                           control2: CGPoint(x: left.x, y: left.y - crest * 0.45))
            ripple.closeSubpath()
            if let gradient {
                cg.saveGState()
                cg.addPath(ripple)
                cg.clip()
                cg.drawLinearGradient(gradient, start: CGPoint(x: startX, y: y),
                                      end: CGPoint(x: endX, y: y), options: [])
                cg.restoreGState()
            }
        }

        let count = max(240, Int(size.width * size.height / 5.6))
        // 同尺寸、同色的星点合成一条路径，每帧只需填充六次。
        for group in liquidStars(count: count) {
            let path = CGMutablePath()
            for star in group.stars {
                let x = liquidFlowPosition(origin: star.originX, span: size.width + 8, speed: star.speed, time: time) - 4
                let y = 2 + star.originY * max(1, size.height - 4)
                    + liquidFlowOffset(x: x, phase: phase) * sin(.pi * star.originY)
                let stretch = group.radius >= 0.36 ? 1.5 + 0.6 * sin(x * 0.105 - phase + star.phase) : 1
                let horizontalRadius = group.radius * stretch
                path.addEllipse(in: CGRect(x: x - horizontalRadius, y: y - group.radius,
                                           width: horizontalRadius * 2, height: group.radius * 2))
            }
            cg.setFillColor(group.color)
            cg.addPath(path)
            cg.fillPath()
        }
    }

    private enum LiquidSilkPalette {
        static let gold = NSColor(calibratedRed: 1, green: 0.84, blue: 0.50, alpha: 1)
        static let lilac = NSColor(calibratedRed: 0.68, green: 0.51, blue: 0.95, alpha: 1)
        static let cyan = NSColor(calibratedRed: 0.30, green: 0.84, blue: 0.96, alpha: 1)
        static let rose = NSColor(calibratedRed: 0.94, green: 0.57, blue: 0.76, alpha: 1)
        static let backgroundStops = [gold, lilac, cyan, rose].map { tint in
            let red = Double(tint.redComponent)
            let green = Double(tint.greenComponent)
            let blue = Double(tint.blueComponent)
            // 青蓝已经足够鲜明，避免和横光叠出更大片的亮斑。
            guard tint != cyan else { return (red: red, green: green, blue: blue) }
            let luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue
            let chromaGain = 1.30
            func enhance(_ channel: Double) -> Double {
                min(1, max(0, luminance + (channel - luminance) * chromaGain))
            }
            return (red: enhance(red), green: enhance(green), blue: enhance(blue))
        }
    }

    private struct LiquidSilkStroke {
        let start: CGPoint
        let end: CGPoint
        let path: CGPath
        let gradient: CGGradient
    }

    private static var cachedLiquidSilks: (size: NSSize, dark: Bool, intensity: CGFloat, strokes: [LiquidSilkStroke])?

    private static func liquidSilkStrokes(size: NSSize, dark: Bool, intensity: CGFloat) -> [LiquidSilkStroke] {
        if let cached = cachedLiquidSilks, cached.size == size, cached.dark == dark, cached.intensity == intensity {
            return cached.strokes
        }
        let middleY: CGFloat = size.height > 25 ? 0.48 : 0.88
        let upperY: CGFloat = size.height > 25 ? 0.93 : 0.91
        let strands: [(start: CGFloat, end: CGFloat, y: CGFloat, endY: CGFloat, tint: NSColor)] = [
            (0.02, 0.31, middleY, middleY - 0.02, LiquidSilkPalette.gold),
            (0.41, 0.73, upperY, upperY - 0.01, LiquidSilkPalette.gold),
            (0.17, 0.48, upperY - 0.02, upperY, LiquidSilkPalette.lilac),
            (0.57, 0.91, middleY - 0.01, middleY + 0.01, LiquidSilkPalette.cyan),
            (0.76, 1.03, upperY, upperY - 0.04, LiquidSilkPalette.rose)
        ]
        let alpha = (dark ? 0.48 : 0.40) * intensity
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let strokes = strands.compactMap { strand -> LiquidSilkStroke? in
            let start = CGPoint(x: size.width * strand.start, y: size.height * strand.y)
            let end = CGPoint(x: size.width * strand.end, y: size.height * strand.endY)
            let span = end.x - start.x
            let path = CGMutablePath()
            path.move(to: start)
            path.addCurve(to: end,
                          control1: CGPoint(x: start.x + span * 0.32, y: start.y - size.height * 0.06),
                          control2: CGPoint(x: start.x + span * 0.68, y: end.y + size.height * 0.06))
            let colors = [strand.tint.withAlphaComponent(0), strand.tint.withAlphaComponent(alpha),
                          strand.tint.withAlphaComponent(alpha * 0.88), strand.tint.withAlphaComponent(0)]
            guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors.map { $0.cgColor } as CFArray,
                                            locations: [0, 0.22, 0.76, 1]) else { return nil }
            return LiquidSilkStroke(start: start, end: end, path: path, gradient: gradient)
        }
        if strokes.count == strands.count {
            cachedLiquidSilks = (size, dark, intensity, strokes)
        }
        return strokes
    }

    /// 五缕短而细的挑染，端部自然淡出；不发光，也不做横向扫动。
    private static func drawLiquidSilks(in cg: CGContext, size: NSSize, dark: Bool,
                                       lineWidth: CGFloat = 0.35, intensity: CGFloat = 1) {
        for stroke in liquidSilkStrokes(size: size, dark: dark, intensity: intensity) {
            cg.saveGState()
            cg.setLineWidth(lineWidth)
            cg.setLineCap(.round)
            cg.addPath(stroke.path)
            cg.replacePathWithStrokedPath()
            cg.clip()
            cg.drawLinearGradient(stroke.gradient, start: stroke.start, end: stroke.end, options: [])
            cg.restoreGState()
        }
    }

    private static func drawLiquidStarGlass(size: NSSize, appearance: NSAppearance?, elapsed: Double?,
                                            foreground: NSImage?, includesStars: Bool, includesSilks: Bool) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let dark = (appearance ?? NSAppearance.currentDrawing()).bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let time = elapsed.flatMap { $0.isFinite ? $0 : nil } ?? 0
        let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.65, dy: 0.65)
        guard rect.width > 0, rect.height > 0 else { return }
        let radius = min(rect.width, rect.height) / 2
        let capsule = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let waterBlue = NSColor(calibratedRed: 0.06, green: 0.43, blue: 0.86, alpha: 1)
        let waterAqua = NSColor(calibratedRed: 0.12, green: 0.62, blue: 0.91, alpha: 1)
        let waterViolet = NSColor(calibratedRed: 0.44, green: 0.28, blue: 0.88, alpha: 1)
        let blue = dark ? waterBlue.blended(withFraction: 0.22, of: .black)! : waterBlue
        let aqua = dark ? waterAqua.blended(withFraction: 0.22, of: .black)! : waterAqua
        let violet = dark ? waterViolet.blended(withFraction: 0.22, of: .black)! : waterViolet
        let opacity: CGFloat = dark ? 0.18 : 0.15
        // 紫色融入更淡的水色渐变，让菜单栏背景更多透出来。
        let colors = [blue.withAlphaComponent(opacity), aqua.withAlphaComponent(opacity * 0.92),
                      violet.withAlphaComponent(opacity * 0.96)]
        cg.saveGState()
        cg.addPath(capsule)
        cg.clip()
        if let fill = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                 colors: colors.map { $0.cgColor } as CFArray, locations: [0, 0.57, 1]) {
            cg.drawLinearGradient(fill, start: .zero, end: CGPoint(x: size.width, y: size.height * 0.60),
                                  options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        // 一层同色系的弧面折射，让整个胶囊像灌满清水，而非几团叠加的色光。
        let fold = CGMutablePath()
        fold.move(to: CGPoint(x: -8, y: size.height * 0.30))
        fold.addCurve(to: CGPoint(x: size.width + 8, y: size.height * 0.58),
                      control1: CGPoint(x: size.width * 0.30, y: size.height * 0.95),
                      control2: CGPoint(x: size.width * 0.70, y: -size.height * 0.20))
        fold.addLine(to: CGPoint(x: size.width + 8, y: size.height + 8))
        fold.addLine(to: CGPoint(x: -8, y: size.height + 8))
        fold.closeSubpath()
        cg.setFillColor(aqua.withAlphaComponent(dark ? 0.04 : 0.03).cgColor)
        cg.addPath(fold)
        cg.fillPath()

        if includesStars || includesSilks {
            let exclusion = starMask(for: foreground)
            // 细丝、水纹与星点共用字面保护区，水色本身仍保持完整。
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
            if includesSilks { drawLiquidSilks(in: cg, size: size, dark: dark) }
            if includesStars { drawLiquidCurrent(in: cg, size: size, time: time, dark: dark) }
            if let exclusion {
                cg.setBlendMode(.destinationOut)
                exclusion.draw(in: NSRect(origin: .zero, size: size), from: .zero,
                               operation: .destinationOut, fraction: 1)
                cg.setBlendMode(.normal)
            }
            cg.endTransparencyLayer()
        }
        cg.restoreGState()
    }

    /// 流光与水波的时间基准；每个基准周期推进各自 turns / travel 个波长。
    /// 漫散射不用它 —— 它按每个光点自己的 `period` 走。
    static let effectGlowCycleSeconds: Double = 12

    /// 漫散射层：几个柔和的径向光斑**各自沿不同方向、以不同速度游走**，互相叠加。
    ///
    /// 和 `drawGlow` 的本质区别：流光只有一个相位、色带整体横向平移，所以是**规则的**；
    /// 这里每个光斑有自己的方向角、周期、半径、色相，叠加之后没有可预测的走向 ——
    /// 就是需求里要的"不拘于方向、像水汽漫散"。
    ///
    /// ⚠️⚠️ **2026-09-30 修掉的那个 bug（别再写回去）**：光斑半径曾经被**放大了一个
    /// 「宽高比」的倍数**（本机单行档 11.6 倍），于是每个"光斑"都不是光斑，而是一块
    /// 横跨整条 215pt 的平板 —— 三个平板叠起来，整条就是一层均匀的雾。
    /// 实测症状：24 个取样位置的 alpha 全程只落在 **0.55~0.84**，
    /// 而且 **24 个位置的峰值时刻有 22 个完全相同**（全挤在 14.5~15.0 秒），
    /// 正是用户说的"怎么是整条色带在整体变化？我想要的不是漫散射吗"。
    ///
    /// 根因是**归一化空间的各向异性**：
    /// `cg.scaleBy(x: size.width, y: size.height)` 把单位正方形映射到 size，
    /// 横竖缩放比是 `width / height`，所以单位空间里半径 r 的"圆"，落到屏幕上是
    /// 半轴 `(r · width · scaleX, r · height)` 的椭圆。当时的注释以为
    /// `scaleX = radiusX / radiusY` 就是扁率，**其实真实横向半轴比它大 `width/height` 倍**。
    /// 实测对照（单行档 215×18.5pt、radius 1.9）：单个光斑在**距中心 100pt 处 alpha 仍有 0.412**
    /// （等于覆盖整条），理论横向半轴 1.9×215×0.85 ≈ 347pt —— 与实测吻合。
    ///
    /// **现在的写法是在「点空间」里给半径**（见下面 `translateBy` + `scaleBy(radiusX, radiusY)`）：
    /// 单位空间就是"半径 = 1"，`radiusX / radiusY` 的含义就是 pt，与条宽高比无关，
    /// 不可能再被隐式放大。**改这里时不要再引入 `size.width` 参与的半径换算。**
    ///
    /// 📌 交接文档 `HANDOFF-漫散射未解决-2026-09-30.md` 里"因为 source-over 叠加饱和，
    /// 所以窄条上做不出各自漫散"的结论**是错的** —— 光斑从来就没有形状，谈不上饱和。
    ///
    /// ⚠️ **周期刻意取互不相同、且互不整除的值**（±10% 上下）。如果取成完全相同的周期，
    /// 所有光斑的**相位关系**就永远不变，整条每隔一个周期"重来一次"，规律感立刻回来；
    /// 差得太多（原来取的 9.3~15.1 秒差了 60%）又会让相位漂到同一处、偶尔集体变淡。
    ///
    /// 实现成本：每个光斑**一次** `NSGradient.draw`（径向），2~5 个光斑 = 2~5 次填充，
    /// 与 `drawGlow` 的 1 次横向渐变 + `drawRipple` 的 1 次同量级。
    /// 注意整条动效的真实开销不在绘制（实测 0.15ms/帧），而在"每帧换一张状态栏图片"
    /// 那笔系统开销 —— 文字层已改为复用缓存，见 `StatusItemController.textImage(for:density:appearance:)`。
    static func drawDiffuse(size: NSSize, elapsed: Double) {
        let rect = NSRect(origin: .zero, size: size)
        // 裁到圆角胶囊里：光斑半径比条高，中心也会游走出条外，
        // 不裁的话径向渐变的直角边缘会在胶囊圆角处露出来。
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                                xRadius: size.height / 2, yRadius: size.height / 2)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()

        // 光斑数量按**绝对宽度**定（每约 44pt 一个），不按宽高比。
        //
        // 这样三档排版下**光斑的实际尺寸基本一致**，观感强度不随档位变化 ——
        // 曾经用宽高比定数量，结果"同一效果单行档比双行档淡很多"（用户："明显色差严重"）。
        // 数量变了也没关系：半径是按 `spacing = width / count` 算的（见下），
        // 所以**"光斑/间距"这个比值在三档下恒定**，覆盖的形状是同一个，只有疏密不同。
        let count = max(2, min(5, Int((size.width / 44).rounded())))
        let spacing = size.width / CGFloat(count)

        // 每个光斑的"个性"，按序号直接取用（**不插值**）。
        //
        // ⚠️ 之前是在一张 6 项的基准表里按 `i / count * 6` 插值取样，看起来更"连续"，
        // 实际是个坑：count = 4 时取到的是 0 / 1.5 / 3 / 4.5，落点相邻，
        // **周期全挤在 11.9~12.7 秒**，"各走各的"根本没发生（设计值本来是 9.3~15.1）。
        // 直接按序号取用才能保证每个光斑真的拿到不同的参数。
        let variants: [(period: Double, angle: CGFloat, ampX: CGFloat, ampY: CGFloat, drift: CGFloat, phase: Double)] = [
            (12.7, 0.00, 0.033, 0.30,  1.0, 0.00),
            (11.7, 1.15, 0.042, 0.36, -1.0, 0.37),
            (12.9, 2.40, 0.027, 0.24,  1.0, 0.71),
            (11.3, 3.60, 0.039, 0.32, -1.0, 0.13),
            (13.4, 5.10, 0.030, 0.28,  1.0, 0.55),
            (12.1, 4.30, 0.036, 0.34, -1.0, 0.88),
        ]

        // 色相：**一段"窄而缓"的坡**（0.76 淡紫 274° → 0.95 淡粉 342°，跨约 68°），
        // 中间经过 308° 一带的藕粉，所以整条是"淡紫 → 藕粉 → 淡粉"的连续坡。
        //
        // ⚠️ 第一版取 0.50(青) → 0.82(粉红)，跨 115°，用户反馈"颜色配比不好看、有点突兀、
        // 东一块西一块、融合感不够"。量化后确实：相邻取样点**色相跳变均值 14.4~16.4°、
        // 峰值到 51°**，而流光只有 5.6~9.6° / 峰值 27.8°。现在这个坡就是为了对齐流光。
        //
        // ⚠️ **基调：淡紫 / 淡粉 / 藕粉，低饱和 + 高透明度，要"清新通透"。**
        // 参数是**扫描出来的**：固定色相扫 (alpha, saturation) 网格，看合成到深底后的 HSV，
        // 找"S 低（粉彩）+ V 够（看得见）"的甜点区 → alpha 0.30 / saturation 0.35 落在
        // S26% / V51%。但见下面这条**被测出来的物理冲突**。
        //
        // ⚠️⚠️ **本机菜单栏底色实测是 RGB(47,78,112) = H213°、饱和度已 58%**
        // —— 那是**壁纸透过菜单栏毛玻璃**的结果，不是中性深灰（换壁纸就会变：
        // 早先同一处量到的是 RGB(80,115,150)）。粉彩叠在这种蓝底上
        // **低浓度永远翻不过去**（实测 alpha 0.30 → 合成 H246° S21%，是"蓝灰"不是粉；
        // 要让 R 压过 B、看着像粉，alpha 得 ≥0.60）。
        // 所以"高透明度"和"看得出粉"在这台机器的这张壁纸上**不能同时满足**，
        // 现在的取值是折中（淡紫端可以淡、粉端得给够浓度）。
        // 参考：把菜单栏换成素色壁纸时底色接近中性，那时低浓度就能显色。
        //
        // 以下是按小米 HyperOS 启动图（8×8 网格实测：明度 90~100%、饱和度仅 7~18%、
        // 色相左上 320~328° 粉紫 → 右下 226~256° 蓝）校准时的记录，保留备查：
        // 那张图是**亮底**，而菜单栏是深色底 + 白字，照搬会把文字涂掉，
        // 所以按用户决定保留暗底、只取它的色相走向。另外用户手上只有**静态截图**，
        // 所以参考只覆盖配色与色相分布，**动感从未被参考到**。
        let hueStart: CGFloat = 0.944, hueEnd: CGFloat = 0.556

        // ⚠️ **脉动 = 每个光点自己的周期 + 各自的固定相位，然后减均值、再限幅。**
        //
        // 三个要求在互相拉扯，各自的对策是：
        //
        // 1. **"整条不许一起变"** → **减掉均值**。这样任意时刻 `Σ pulse ≈ 0`，
        //    整条的平均亮度与平均色相在数学上不可能漂移。这是用户那句
        //    "怎么是整条色带在整体变化"的根治办法。
        //    ⚠️ 光靠"给每个光点不同的周期"不够 —— 那只会让共模分量**缓慢**漂移，
        //    实测整条平均色相照样摆 30°+，用户仍然看得出"整条在变"。
        // 2. **"不许有方向感"** → 相位偏移**不能取 i/count 这种均匀递增**。
        //    均匀递增等价于"每个光点依次亮一遍"，那就是一道**行波**（有方向）。
        //    ⚠️ 也试过"两条周期不同的行波叠加"，形状会变，但两条都还是行波。
        //    现在用一张**不规则**的表（0.00 / 0.37 / 0.71 / 0.13 / 0.55 / 0.88），
        //    相邻光点的相位差正负交替，看不出"扫过"的方向。
        // 3. **"不许突然大幅跳色"** → 减完均值要**限幅到 ±1**。
        //    ⚠️ 脉动本身在 ±1 内，但**减均值会把它放大**：最坏情况（一个光点在峰值、
        //    其余都在谷值）放大到 `2(N-1)/N` 倍，N = 5 时是 1.6 倍。实测那会让相邻
        //    光点的色相差在极端时刻冲到 58°，正是"东一块西一块"那种突然跳色。
        //    限幅的代价是 `Σ pulse` 不再严格为 0，但泄漏很小（实测整条平均色相摆动
        //    仍在 16° 以内，比不限幅的 30°+ 好一个量级）。
        var pulses: [CGFloat] = []
        var centers: [(x: CGFloat, y: CGFloat)] = []
        for i in 0..<count {
            let v = variants[i % variants.count]
            // 位置：每个光点有自己的周期与方向角 → "不拘于方向"的游走
            let theta = 2 * .pi * CGFloat(elapsed / v.period) + v.angle
            let centerX = (Double(i) / Double(count) + 0.5 / Double(count)      // 等距铺满
                           + cos(theta) * v.ampX) * size.width
            let centerY = (0.50 + sin(theta * 1.31) * v.ampY) * size.height
            centers.append((centerX, centerY))

            // 脉动：自己的周期 + 自己的（不规则）相位。
            // 周期 11.3~13.4 秒：**互不相等、互不整除**，所以相位关系一直在缓慢变化，
            // 画面不会每隔一个周期回到原样；但也没有散得太开（曾经取 9.3~15.1 秒，
            // 差 60% 会让相位漂到同一处、整条偶尔集体变淡）。
            let selfPhase = elapsed / v.period + v.phase
            pulses.append(CGFloat(sin(2 * .pi * selfPhase)))
        }

        // 减均值 + 限幅，见上面第 1 / 3 条
        let meanPulse = pulses.reduce(0, +) / CGFloat(count)
        let mod: [CGFloat] = pulses.map { max(-1, min(1, $0 - meanPulse)) }

        for i in 0..<count {
            let v = variants[i % variants.count]
            let pulse = mod[i]
            let center = centers[i]

            // 半径、浓度、色相**共用同一个 pulse**，所以一个光点"涨起来"的时候
            // 它同时更亮、更正对、色相也正在偏离本色 —— 观感是"活的"。
            // 这就是"从内而外"的那一下：光点自己从中心涨大又缩回去。
            //
            // ⚠️ 半径的脉动幅度故意比浓度小（0.95±0.11 对 0.86±0.25）：
            // 半径收到 0.84×spacing 时相邻光斑之间就会开始出现暗缝，
            // 整条会从"连续漫散"变成"几个分离的光团"（用户要的是雾，不是光团）。
            // 实测下限：全程最小 alpha 0.39（>0 表示任何时刻整条都被覆盖，没有断口）。
            let radiusX = spacing * 0.88 * (0.95 + 0.11 * pulse)
            let radiusY = size.height * 1.25 * (0.95 + 0.11 * pulse)
            let peakAlpha = min(1, 1.05 * (0.86 + 0.25 * pulse))

            // 色相：围绕本色小幅呼吸（±0.03 × drift，约 ±11°）。
            // ⚠️ 幅度不能再大：实测 0.03→0.05 会让相邻取样点的色相跳变峰值
            // 从 22° 顶到 34°（流光是 27.8°），就是用户说的"东一块西一块"。
            var hue = hueStart + (hueEnd - hueStart) * CGFloat(i) / CGFloat(max(count - 1, 1))
            hue += 0.03 * v.drift * pulse
            hue = hue.truncatingRemainder(dividingBy: 1)
            if hue < 0 { hue += 1 }

            // 四段衰减：**尾段要够胖**（0.60 处还有 0.80）。
            // 尾部瘦的话，相邻光斑之间会露出底色 —— 而本机底色是蓝的，
            // 一露出来色相就被拉向蓝灰，整条立刻变成"东一块西一块"。
            // 实测把 (0.45, 0.484) 改成 (0.60, 0.80) 之后：
            // 全程最小 alpha 0.00 → 0.49，相邻色相跳变峰值 53.8° → 24°。
            let stops: [(CGFloat, CGFloat)] = [(0.00, 1.000), (0.60, 0.800), (0.85, 0.400), (1.00, 0.000)]
            let colors = stops.map {
                NSColor(hue: hue, saturation: 0.64, brightness: 0.95, alpha: $0.1 * peakAlpha)
            }
            let locations = stops.map { $0.0 }

            NSGraphicsContext.saveGraphicsState()
            if let cg = NSGraphicsContext.current?.cgContext {
                // ⚠️ **在点空间里给半径**（对比上面那段 bug 记录）：
                // 先平移到光斑中心（单位 = pt），再把 CTM 的两个轴分别缩放到 radiusX / radiusY，
                // 于是"半径 1"就等于 (radiusX, radiusY) pt。**不要再乘 size.width。**
                cg.translateBy(x: center.x, y: center.y)
                cg.scaleBy(x: radiusX, y: radiusY)
                NSGradient(colors: colors, atLocations: locations, colorSpace: .deviceRGB)?
                    .draw(fromCenter: .zero, radius: 0, toCenter: .zero, radius: 1, options: [])
            }
            NSGraphicsContext.restoreGraphicsState()
        }

        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: - 流彩（玻璃底、水纹与粒子，存储键 `.glow`）

    private static let causticLUTCount = 2048
    private static let causticLUTMask = 2047
    private static let causticQuarterLUT = causticLUTCount / 4
    private static let causticInvTwoPi = Double(causticLUTCount) / (2.0 * Double.pi)
    private static let causticSinLUT: [Double] = (0..<causticLUTCount).map {
        sin(Double($0) * (2.0 * Double.pi / Double(causticLUTCount)))
    }

    @inline(__always)
    private static func causticSin(_ rad: Double) -> Double {
        let pos = rad * causticInvTwoPi
        let base = floor(pos)
        let i0 = Int(base) & causticLUTMask
        let s0 = causticSinLUT[i0]
        let s1 = causticSinLUT[(i0 + 1) & causticLUTMask]
        return s0 + (s1 - s0) * (pos - base)
    }

    @inline(__always)
    private static func causticCos(_ rad: Double) -> Double {
        let pos = rad * causticInvTwoPi
        let base = floor(pos)
        let i0 = (Int(base) + causticQuarterLUT) & causticLUTMask
        let s0 = causticSinLUT[i0]
        let s1 = causticSinLUT[(i0 + 1) & causticLUTMask]
        return s0 + (s1 - s0) * (pos - base)
    }

    /// 柔和距离衰减字周保护区：避免硬二值 2px 方块在字符外沿造成糊暗残影。
    private static func softCausticTextMask(rgba: UnsafePointer<UInt8>, width: Int, height: Int) -> [UInt8] {
        var soft = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width where rgba[(row + x) * 4 + 3] > 12 {
                for dy in max(-2, -y)...min(2, height - 1 - y) {
                    let dstRow = (y + dy) * width
                    for dx in max(-2, -x)...min(2, width - 1 - x) {
                        let d2 = dx * dx + dy * dy
                        guard d2 <= 4 else { continue }
                        let value: UInt8 = d2 == 0 ? 255 : (d2 <= 1 ? 150 : 60)
                        let idx = dstRow + x + dx
                        if value > soft[idx] { soft[idx] = value }
                    }
                }
            }
        }
        return soft
    }

    private struct CausticLayoutKey: Equatable {
        let width: Int
        let height: Int
        let scale: CGFloat
        let dark: Bool
        let foregroundID: ObjectIdentifier?
    }

    private struct CausticRowSpan {
        let py: Int
        let xStart: Int
        let xEnd: Int
        let offset: Int
    }

    private struct CausticLayout {
        let width: Int
        let scale: Double
        let rows: [CausticRowSpan]
        let cov: [Double]
        let rim: [Double]
        let glyphAttenuation: [Double]
        let columns: [(phase: Double, red: Double, green: Double, blue: Double)]
    }

    private static var cachedCausticKey: CausticLayoutKey?
    private static var cachedCausticLayout: CausticLayout?
    private static var cachedCausticForeground: NSImage?

    private static func causticLayout(size: NSSize, scale: CGFloat, dark: Bool, foreground: NSImage?) -> CausticLayout {
        let w = max(1, Int(ceil(size.width * scale)))
        let h = max(1, Int(ceil(size.height * scale)))
        let key = CausticLayoutKey(
            width: w, height: h, scale: scale, dark: dark,
            foregroundID: foreground.map { ObjectIdentifier($0) }
        )
        if key == cachedCausticKey, let cached = cachedCausticLayout {
            return cached
        }

        // 只在排版或采样文字变化时重算一次字面保护区与胶囊 SDF 覆盖，动画帧直接复用。
        let maskFlat: [UInt8]? = {
            guard let foreground else { return nil }
            guard let fbmp = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32
            ),
                  let fbytes = fbmp.bitmapData,
                  let fctx = NSGraphicsContext(bitmapImageRep: fbmp) else { return nil }
            fbytes.initialize(repeating: 0, count: w * h * 4)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = fctx
            foreground.draw(in: NSRect(x: 0, y: 0, width: w, height: h), from: .zero, operation: .copy, fraction: 1)
            fctx.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
            return softCausticTextMask(rgba: UnsafePointer(fbytes), width: w, height: h)
        }()

        let sc = Double(scale)
        let invScale = 1.0 / sc
        let capW = Double(size.width) - 1.3
        let capH = Double(size.height) - 1.3
        let radius = min(capW, capH) * 0.5
        let cx = Double(size.width) * 0.5
        let cy = Double(size.height) * 0.5
        let halfInnerW = capW * 0.5 - radius
        let halfInnerH = capH * 0.5 - radius
        let sizeH = max(1.0, Double(size.height))
        let rimOpacity = dark ? 0.20 : 0.21

        var rows: [CausticRowSpan] = []
        rows.reserveCapacity(h)
        var covArr: [Double] = []
        var rimArr: [Double] = []
        var attenuationArr: [Double] = []
        let approx = w * h
        covArr.reserveCapacity(approx)
        rimArr.reserveCapacity(approx)
        attenuationArr.reserveCapacity(approx)

        for py in 0..<h {
            let y = (Double(py) + 0.5) * invScale
            let topness = 1.0 - y / sizeH
            let yMenFactor = 0.28 + 0.72 * topness
            let qy = abs(y - cy) - halfInnerH
            let qyPos = max(qy, 0)
            let qyPosSq = qyPos * qyPos
            var xStart = -1
            var xEnd = -1
            let startOffset = covArr.count

            for px in 0..<w {
                let x = (Double(px) + 0.5) * invScale
                let qx = abs(x - cx) - halfInnerW
                let qxPos = max(qx, 0)
                let dist = sqrt(qxPos * qxPos + qyPosSq) + min(max(qx, qy), 0) - radius
                let c = min(1.0, max(0.0, 0.5 - dist * 1.6))
                if c > 0 {
                    if xStart < 0 { xStart = px }
                    xEnd = px
                    covArr.append(c)
                    let innerDist = max(0.0, -dist)
                    // 紧贴 0.6pt 锐利晶边高光，代替原先较宽的漫雾边
                    rimArr.append(exp(-innerDist * 3.4) * yMenFactor * rimOpacity)
                    let blk = maskFlat.map { Double($0[py * w + px]) / 255.0 } ?? 0
                    attenuationArr.append(1.0 - 0.46 * blk)
                } else if xStart >= 0 {
                    break
                }
            }
            if xStart >= 0 {
                rows.append(CausticRowSpan(py: py, xStart: xStart, xEnd: xEnd, offset: startOffset))
            }
        }

        let stops = LiquidSilkPalette.backgroundStops
        let last = stops.count - 1
        let columns = (0..<w).map { px in
            let position = (Double(px) + 0.5) * invScale
            let x = min(1, position / Double(size.width)) * Double(last)
            let index = min(last - 1, Int(x))
            let fraction = x - Double(index)
            // 五次平滑插值让色区保留更多原色，交界仍连续过渡。
            let blend = fraction * fraction * fraction * (fraction * (fraction * 6 - 15) + 10)
            let start = stops[index]
            let end = stops[index + 1]
            return (phase: position * 0.115,
                    red: start.red + (end.red - start.red) * blend,
                    green: start.green + (end.green - start.green) * blend,
                    blue: start.blue + (end.blue - start.blue) * blend)
        }
        let layout = CausticLayout(
            width: w, scale: sc,
            rows: rows, cov: covArr, rim: rimArr, glyphAttenuation: attenuationArr, columns: columns
        )
        cachedCausticKey = key
        cachedCausticLayout = layout
        cachedCausticForeground = foreground
        return layout
    }

    private struct CausticSnowflake {
        let originX: Double
        let originY: Double
        let speed: Double
        let phase: Double
        let radius: CGFloat
    }

    private static let causticDensityLimit = 72
    private static let causticSnowLimit = causticDensityLimit * 3 / 10
    private static let causticVioletSnowLimit = 180
    private static let causticGoldSnowLimit = causticVioletSnowLimit * 2 / 3
    private static let causticColoredSnowLimit = causticVioletSnowLimit + causticGoldSnowLimit
    private static let causticSnowflakes: [CausticSnowflake] = (0..<(causticSnowLimit + causticColoredSnowLimit * 2)).map { index in
        func scatter(_ offset: Double) -> Double {
            let value = sin(Double(index) * 127.1 + offset) * 43758.5453
            return value - floor(value)
        }
        let speed = (1.2 + 5.1 * scatter(39)) * (scatter(103) < 0.5 ? -1 : 1)
        let radius = index.isMultiple(of: 4) ? 0.86 + 0.43 * scatter(83) : 0.33 + 0.22 * scatter(83)
        return CausticSnowflake(originX: scatter(11), originY: scatter(29), speed: speed,
                               phase: scatter(57) * 2 * .pi, radius: radius)
    }

    private static func causticRowPhase(y: Double, time: Double) -> Double {
        y * 0.165 - time * 1.08 + 0.35 * causticSin(time * 0.45 + y * 0.09)
    }

    private static func causticCrossPhase(x: Double, time: Double) -> Double {
        0.35 * causticCos(time * 0.38 + x * 0.05) + x * 0.088 + time * 0.92
    }

    private static func causticSecondaryPhase(x: Double, time: Double) -> Double {
        causticSin(x * 0.045 + time * 0.68) * 1.4 + x * 0.072 - time * 0.75
    }

    private static let causticGlintGradients: (light: CGGradient?, dark: CGGradient?) = {
        func gradient(tint: NSColor, core: NSColor) -> CGGradient? {
            let colors = [tint.withAlphaComponent(0), tint.withAlphaComponent(0.24),
                          core, tint.withAlphaComponent(0.19), tint.withAlphaComponent(0)]
            return CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: colors.map { $0.cgColor } as CFArray, locations: [0, 0.32, 0.66, 0.81, 1])
        }
        let cyan = NSColor(calibratedRed: 0.12, green: 0.59, blue: 0.80, alpha: 1)
        let ice = NSColor(calibratedRed: 0.64, green: 0.90, blue: 1, alpha: 1)
        return (gradient(tint: cyan, core: cyan.withAlphaComponent(0.58)),
                gradient(tint: ice, core: ice.withAlphaComponent(0.57)))
    }()

    /// 横光沿胶囊流动，短暂亮起后收回；亮度和水纹弯曲、悬停分开。
    private static func drawCausticGlints(in cg: CGContext, size: NSSize, elapsed: Double, dark: Bool) {
        guard let gradient = dark ? causticGlintGradients.dark : causticGlintGradients.light else { return }
        let middleLane: CGFloat = size.height > 25 ? 0.50 : 0.83
        let lanes: [(origin: Double, y: CGFloat, speed: CGFloat, length: CGFloat, period: Double)] = [
            (0.26, 0.87, 19, 29, 2.8),
            (0.63, 0.14, 16, 25, 3.7),
            (0.81, middleLane, 24, 20, 3.1)
        ]
        for lane in lanes {
            let phase = elapsed.truncatingRemainder(dividingBy: lane.period) * (2 * .pi / lane.period)
                + lane.origin * 7
            let pulse = 0.5 + 0.5 * cos(phase)
            let center = liquidFlowPosition(origin: lane.origin, span: size.width + 32,
                                            speed: lane.speed, time: elapsed) - 16
            let length = min(lane.length, size.width * 0.38) * (0.82 + 0.18 * pulse)
            let y = lane.y * size.height + 0.35 * sin(phase - 0.4)
            let start = CGPoint(x: center - length / 2, y: y)
            let end = CGPoint(x: center + length / 2, y: y)
            let shape = CGMutablePath()
            shape.move(to: start)
            shape.addQuadCurve(to: end, control: CGPoint(x: center + length * 0.11, y: y + 1.15))
            shape.addQuadCurve(to: start, control: CGPoint(x: center + length * 0.11, y: y - 1.15))
            shape.closeSubpath()

            cg.saveGState()
            cg.setAlpha(0.16 + 0.84 * pulse * pulse)
            cg.addPath(shape)
            cg.clip()
            cg.drawLinearGradient(gradient, start: start, end: end, options: [])
            cg.restoreGState()
        }
    }

    private static func addCausticStar(to path: CGMutablePath, center: CGPoint, radius: CGFloat) {
        let x = center.x
        let y = center.y
        let waist = radius * 0.22
        let horizontal = radius * 0.74
        path.addLines(between: [
            CGPoint(x: x, y: y + radius), CGPoint(x: x + waist, y: y + waist),
            CGPoint(x: x + horizontal, y: y), CGPoint(x: x + waist, y: y - waist),
            CGPoint(x: x, y: y - radius), CGPoint(x: x - waist, y: y - waist),
            CGPoint(x: x - horizontal, y: y), CGPoint(x: x - waist, y: y + waist)
        ])
        path.closeSubpath()
    }

    private struct CausticParticleColors {
        let fineStar: CGColor
        let grain: CGColor
        let crystal: CGColor
        let gold: CGColor
        let violet: CGColor
        let brightStar: CGColor

        init(dark: Bool) {
            let tint = dark ? NSColor(calibratedRed: 0.85, green: 0.96, blue: 1, alpha: 1)
                            : NSColor(calibratedRed: 0.26, green: 0.55, blue: 0.70, alpha: 1)
            grain = tint.withAlphaComponent(dark ? 0.48 : 0.46).cgColor
            crystal = tint.withAlphaComponent(dark ? 0.64 : 0.58).cgColor
            fineStar = (dark ? NSColor(calibratedRed: 0.88, green: 0.81, blue: 1, alpha: 0.55)
                             : NSColor(calibratedRed: 0.63, green: 0.37, blue: 0.70, alpha: 0.46)).cgColor
            gold = (dark ? NSColor(calibratedRed: 0.99, green: 0.72, blue: 0.31, alpha: 0.80)
                         : NSColor(calibratedRed: 0.72, green: 0.45, blue: 0.09, alpha: 0.74)).cgColor
            violet = (dark ? NSColor(calibratedRed: 0.76, green: 0.51, blue: 1, alpha: 0.83)
                           : NSColor(calibratedRed: 0.41, green: 0.17, blue: 0.77, alpha: 0.78)).cgColor
            brightStar = (dark ? NSColor(calibratedRed: 0.97, green: 0.92, blue: 1, alpha: 0.85)
                               : NSColor(calibratedRed: 0.69, green: 0.32, blue: 0.70, alpha: 0.80)).cgColor
        }
    }

    private static let causticParticleColors = (light: CausticParticleColors(dark: false),
                                                 dark: CausticParticleColors(dark: true))

    private static func drawCausticDetails(in cg: CGContext, size: NSSize, elapsed: Double, time: Double,
                                           dark: Bool, foreground: NSImage?, particleWakes: [ParticleWake]) {
        let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.65, dy: 0.65)
        guard rect.width > 0, rect.height > 0 else { return }
        let radius = min(rect.width, rect.height) / 2
        let density = min(causticDensityLimit, max(12, Int(rect.width * rect.height / 118)))
        let count = density * 3 / 10
        // 紧凑布局也保留足够的彩色雪点，读数附近由文字遮罩留白。
        let violetCount = max(60, density * causticVioletSnowLimit / causticDensityLimit)
        let goldCount = violetCount * 2 / 3
        let goldStart = count + violetCount
        let starCount = violetCount + goldCount
        let starStart = count + starCount
        let grains = CGMutablePath()
        let violetGrains = CGMutablePath()
        let goldGrains = CGMutablePath()
        let fineStars = CGMutablePath()
        let brightStars = CGMutablePath()
        let crystals = CGMutablePath()
        let inverseReachX = 1 / min(size.width * 0.40, 38)
        let inverseReachY = 1 / max(size.height * 0.70, 12)
        let maxPush = min(size.width * 0.11, 7)
        let maxLift = min(size.height * 0.11, 2)
        let driftSpan = size.width + 16
        for (index, flake) in causticSnowflakes.prefix(starStart + starCount).enumerated() {
            let driftPeriod = 4.2 + 6.4 * flake.originX
            let driftAngle = elapsed.truncatingRemainder(dividingBy: driftPeriod) * (2 * .pi / driftPeriod)
            let wandering = 3.9 * causticSin(driftAngle + flake.phase) + 1.5 * causticCos(2 * driftAngle - flake.phase)
            let x = liquidFlowPosition(origin: flake.originX + wandering / driftSpan, span: driftSpan,
                                       speed: flake.speed, time: elapsed) - 8
            // 位图的水纹从上向下计行。雪粒用同一坐标采样，再转回 CGContext 坐标。
            let y = size.height * (0.14 + 0.72 * flake.originY)
                + 1.55 * causticCos(driftAngle - flake.phase) + 0.65 * causticSin(2 * driftAngle + flake.phase)
            let primary = x * 0.115 + causticRowPhase(y: y, time: time)
            let cross = causticCrossPhase(x: x, time: time) - y * 0.205
            let secondary = causticSecondaryPhase(x: x, time: time) + y * 0.55 * 0.072
            let wave = primary + 0.52 * causticCos(cross)
            let eddy = secondary - 0.45 * causticSin(primary)
            let sweep = causticCos(wave)
            let curl = causticSin(eddy + flake.phase)
            var center = CGPoint(x: x + 2.0 * causticSin(wave) + 0.65 * curl,
                                 y: size.height - y - 1.28 * sweep - 0.67 * curl)
            if !particleWakes.isEmpty {
                var offset = CGVector.zero
                for wake in particleWakes {
                    let dx = (center.x - wake.origin.x) * inverseReachX
                    let dy = (center.y - wake.origin.y) * inverseReachY
                    let proximity = 1 - dx * dx - dy * dy
                    guard proximity > 0 else { continue }
                    let push = wake.amplitude * proximity * proximity
                    offset.dx += push * (wake.direction.dx + 0.32 * dx)
                    offset.dy += push * (0.18 * wake.direction.dy + 0.24 * dy + 0.09 * curl)
                }
                // 连续压低叠加的位移，让反复划动也只带起轻微扰动。
                let displacedX = center.x + maxPush * offset.dx / hypot(maxPush, offset.dx)
                let displacedY = center.y + maxLift * offset.dy / hypot(maxLift, offset.dy)
                // 扫到边缘的粒子从边界折回，横光和胶囊仍使用自己的坐标。
                center.x += min(displacedX, 2 * size.width - displacedX).magnitude
                    - min(center.x, 2 * size.width - center.x).magnitude
                center.y += min(displacedY, 2 * size.height - displacedY).magnitude
                    - min(center.y, 2 * size.height - center.y).magnitude
            }
            if index >= starStart {
                let pulse = 0.85 + 0.15 * causticCos(2 * driftAngle + flake.phase)
                if (index - starStart).isMultiple(of: 11) {
                    addCausticStar(to: brightStars, center: center, radius: (1.05 + 0.78 * flake.originY) * pulse)
                } else {
                    let pointRadius = (0.15 + 0.19 * flake.originY) * pulse
                    fineStars.addEllipse(in: CGRect(x: center.x - pointRadius, y: center.y - pointRadius,
                                                    width: pointRadius * 2, height: pointRadius * 2))
                }
                continue
            }
            if index >= count || flake.radius < 0.7 {
                let path: CGMutablePath
                let grainRadius: CGFloat
                if index >= goldStart {
                    path = goldGrains
                    grainRadius = min(0.62, max(0.44, flake.radius))
                } else if index >= count {
                    path = violetGrains
                    grainRadius = min(0.78, max(0.58, flake.radius * 1.18))
                } else {
                    path = grains
                    grainRadius = flake.radius
                }
                path.addEllipse(in: CGRect(x: center.x - grainRadius, y: center.y - grainRadius,
                                           width: grainRadius * 2, height: grainRadius * 2))
            } else {
                let rotation = flake.phase + 0.29 * sweep
                for axis in 0..<3 {
                    let angle = rotation + Double(axis) * .pi / 3
                    let dx = flake.radius * causticCos(angle)
                    let dy = flake.radius * causticSin(angle)
                    crystals.move(to: CGPoint(x: center.x - dx, y: center.y - dy))
                    crystals.addLine(to: CGPoint(x: center.x + dx, y: center.y + dy))
                }
            }
        }

        let exclusion = starMask(for: foreground)
        let colors = dark ? causticParticleColors.dark : causticParticleColors.light
        cg.saveGState()
        cg.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        cg.clip()
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        cg.addPath(fineStars)
        cg.setFillColor(colors.fineStar)
        cg.fillPath()
        cg.addPath(grains)
        cg.setFillColor(colors.grain)
        cg.fillPath()
        cg.addPath(crystals)
        cg.setStrokeColor(colors.crystal)
        cg.setLineCap(.round)
        cg.setLineWidth(0.34)
        cg.strokePath()
        cg.addPath(goldGrains)
        cg.setFillColor(colors.gold)
        cg.fillPath()
        cg.addPath(violetGrains)
        cg.setFillColor(colors.violet)
        cg.fillPath()
        cg.addPath(brightStars)
        cg.setFillColor(colors.brightStar)
        cg.fillPath()
        drawLiquidSilks(in: cg, size: size, dark: dark, lineWidth: 0.44, intensity: 0.82)
        drawCausticGlints(in: cg, size: size, elapsed: elapsed, dark: dark)
        if let exclusion {
            exclusion.draw(in: CGRect(origin: .zero, size: size), from: .zero, operation: .destinationOut, fraction: 1)
        }
        cg.endTransparencyLayer()
        cg.restoreGState()
    }

    private static func makeClearCausticsBitmap(size: NSSize, dark: Bool, time t: Double,
                                                foreground: NSImage?, scale: CGFloat) -> NSBitmapImageRep? {
        let w = max(1, Int(ceil(size.width * scale)))
        let h = max(1, Int(ceil(size.height * scale)))
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32
        ),
              let bytes = bitmap.bitmapData else { return nil }
        bytes.initialize(repeating: 0, count: w * h * 4)
        bitmap.size = size
        writeClearCausticsPixels(into: bytes, size: size, dark: dark, time: t, foreground: foreground, scale: scale)
        return bitmap
    }

    private static func writeClearCausticsPixels(into bytes: UnsafeMutablePointer<UInt8>, size: NSSize,
                                                 dark: Bool, time t: Double, foreground: NSImage?, scale: CGFloat) {
        let layout = causticLayout(size: size, scale: scale, dark: dark, foreground: foreground)
        let w = layout.width
        let invScale = layout.scale > 0 ? 1.0 / layout.scale : 0.5

        let colWave2 = (0..<w).map { px -> Double in
            let x = (Double(px) + 0.5) * invScale
            return causticCrossPhase(x: x, time: t)
        }
        let colWave3 = (0..<w).map { px -> Double in
            let x = (Double(px) + 0.5) * invScale
            return causticSecondaryPhase(x: x, time: t)
        }
        // 横条配色铺满胶囊，水纹和边缘只增加局部的颜色厚度。
        let baseAlpha = dark ? 0.39 : 0.36
        let rippleOpacity = dark ? 0.22 : 0.25

        for row in layout.rows {
            let py = row.py
            let y = (Double(py) + 0.5) * invScale
            let rowY1 = causticRowPhase(y: y, time: t)
            let rowY2 = y * 0.205
            let rowY3 = y * 0.55 * 0.072
            var k = row.offset
            let dstRow = py * w

            for px in row.xStart...row.xEnd {
                let column = layout.columns[px]
                let p1 = column.phase + rowY1
                let p2 = colWave2[px] - rowY2
                let p3 = colWave3[px] + rowY3
                let r1 = max(0.0, 1.0 - abs(causticSin(p1 + 0.52 * causticCos(p2))))
                let r3 = max(0.0, 1.0 - abs(causticCos(p3 - 0.45 * causticSin(p1))))
                let rippleSquared = r3 * r3
                var ripple = rippleSquared * rippleSquared * 0.86
                // r2 最大为 1。交汇纹的上限低于已有细纹时，可以跳过第二道采样。
                let crossingLimitSquared = r1 * r1
                if crossingLimitSquared * crossingLimitSquared > ripple {
                    let r2 = max(0.0, 1.0 - abs(causticSin(p2 + 0.52 * causticSin(p3))))
                    let crossing = r1 * r2
                    let crossingSquared = crossing * crossing
                    ripple = max(crossingSquared * crossingSquared, ripple)
                }
                let water = ripple * rippleOpacity * layout.glyphAttenuation[k]
                let rim = layout.rim[k]
                let alpha = (baseAlpha + (1 - baseAlpha) * max(water, rim)) * layout.cov[k]
                k += 1

                let index = (dstRow + px) * 4
                let alphaByte = alpha * 255.0
                bytes[index] = UInt8((column.red * alphaByte).rounded())
                bytes[index + 1] = UInt8((column.green * alphaByte).rounded())
                bytes[index + 2] = UInt8((column.blue * alphaByte).rounded())
                bytes[index + 3] = UInt8(alphaByte.rounded())
            }
        }
    }

    /// 流彩的水纹、细雪和星点共用流场。
    private static func drawGlow(size: NSSize, appearance: NSAppearance?, elapsed: Double?, foreground: NSImage?,
                                 particleWakes: [ParticleWake], destination: (pixels: UnsafeMutablePointer<UInt8>, scale: CGFloat)? = nil) {
        guard let elapsed, elapsed.isFinite, let cg = NSGraphicsContext.current?.cgContext else { return }
        let dark = (appearance ?? NSAppearance.currentDrawing()).bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        // 水纹和雪粒都使用有界相位，以免长时间运行后查表索引溢出。
        let time = (elapsed * 0.92).truncatingRemainder(dividingBy: 6283.185307179586)
        if let destination {
            writeClearCausticsPixels(into: destination.pixels, size: size, dark: dark, time: time,
                                     foreground: foreground, scale: destination.scale)
        } else {
            let probe = cg.convertToDeviceSpace(CGRect(x: 0, y: 0, width: 1, height: 1))
            let scale = max(1.0, min(4.0, abs(probe.width)))
            guard let bitmap = makeClearCausticsBitmap(size: size, dark: dark, time: time,
                                                       foreground: foreground, scale: scale),
                  let cgImage = bitmap.cgImage else { return }
            cg.saveGState()
            cg.interpolationQuality = .none
            cg.draw(cgImage, in: CGRect(origin: .zero, size: size))
            cg.restoreGState()
        }
        drawCausticDetails(in: cg, size: size, elapsed: elapsed, time: time, dark: dark,
                           foreground: foreground, particleWakes: particleWakes)
    }

    // MARK: - 各行内容

    private static func buildRows(
        snapshot: MetricsSnapshot,
        preferences: Preferences,
        density: MenuBarDensity
    ) -> [[Segment]] {
        // 固定宽度用的"最宽形态"：速度最长 4 字符（如 888M），百分比最长 3 位（100）
        let speedSlot = "888M"
        // 字重：比系统默认重一档（原因与实测见 render 里那段"文字要够实"的注释）
        let labelWeight: NSFont.Weight = .semibold
        let metricWeight: NSFont.Weight = .bold
        let percentSlot = "100"

        // 字段之间要有明确间隔：百分比占满槽位（100）时没有任何余量，
        // 不加间隔就会贴成 `GPU 100MEM 62`。
        let gap = Segment(text: " ", color: .clear, weight: labelWeight, slot: " ")

        // 只显示下行速度：上行速度放在悬停提示和下拉面板里
        var network: Segment?
        if preferences.showNetwork {
            network = Segment(
                text: "↓" + Format.compactSpeed(snapshot.downSpeed),
                color: .labelColor,
                weight: labelWeight,
                slot: "↓" + speedSlot
            )
        }

        /// 带标签指标统一使用的槽位前缀（如 `CPU `），用来跨行对齐
        let percentPrefix = density == .minimal ? "" : "CPU "

        func metric(_ label: String, _ value: Double, color: NSColor? = nil) -> Segment {
            let number = String(Int((min(max(value, 0), 1) * 100).rounded()))
            let prefix = density == .minimal ? "" : label + " "
            return Segment(
                text: prefix + number,
                color: color ?? StatusItemController.tint(for: value),
                weight: metricWeight,
                slot: prefix + percentSlot
            )
        }

        let cpu = preferences.showCPU ? metric("CPU", snapshot.cpuUsage) : nil
        let gpu = (preferences.showGPU ? snapshot.gpuUsage : nil).map {
            metric("GPU", $0 / 100, color: StatusItemController.gpuTint(for: $0 / 100))
        }
        let memory = preferences.showMemory ? metric("MEM", snapshot.memoryFraction,
                                                     color: StatusItemController.memoryTint(for: snapshot.memoryPressure)) : nil

        /// 用固定间隔把若干段拼成一行，空段自动跳过。
        /// `columnSlots` 可以给某一列指定统一的槽位宽度，用来让多行的同一列左右对齐。
        func line(_ segments: [Segment?], columnSlots: [String?] = []) -> [Segment] {
            var result: [Segment] = []
            for (index, segment) in segments.compactMap({ $0 }).enumerated() {
                var item = segment
                if index < columnSlots.count, let slot = columnSlots[index] {
                    item.slot = slot
                }
                if !result.isEmpty { result.append(gap) }
                result.append(item)
            }
            return result
        }

        let rows: [[Segment]]
        switch density {
        case .full:
            // 单行：网速 → CPU → GPU → 内存
            rows = [line([network, cpu, gpu, memory])]
        case .compact:
            // 两行：网速 + 内存 / CPU + GPU。
            // 这样两行宽度接近，比"三个指标挤一行"窄不少。
            // 第一列统一按 CPU/GPU 的槽位宽度（比 ↓888M 宽），第二列才能上下对齐。
            rows = [
                line([network, memory], columnSlots: [percentPrefix + percentSlot]),
                line([cpu, gpu], columnSlots: [percentPrefix + percentSlot])
            ]
        case .minimal:
            rows = [line([network]), line([cpu, gpu, memory])]
        }
        #if SYSPULSE_TEST_BUILD
        var visibleRows = rows.filter { !$0.isEmpty }
        if !visibleRows.isEmpty {
            visibleRows[0].insert(contentsOf: [Segment(text: "T", color: .labelColor, weight: .bold), gap], at: 0)
        }
        return visibleRows
        #else
        return rows.filter { !$0.isEmpty }
        #endif
    }

    /// 悬停提示，展示完整信息。
    static func tooltip(snapshot: MetricsSnapshot) -> String {
        var lines: [String] = []
        #if SYSPULSE_TEST_BUILD
        lines.append("SysPulse 性能测试版")
        #endif
        lines.append("网速  ↓\(Format.speed(snapshot.downSpeed))  ↑\(Format.speed(snapshot.upSpeed))")
        lines.append("CPU   \(Format.percent(snapshot.cpuUsage))（\(snapshot.cpuCores) 核）")
        lines.append("内存  \(Format.percent(snapshot.memoryFraction))  \(Format.bytes(snapshot.memoryUsed)) / \(Format.bytes(snapshot.memoryTotal))  压力：\(snapshot.memoryPressure.title)")
        if let gpu = snapshot.gpuUsage {
            lines.append("GPU   \(Format.percent(gpu / 100))")
        }
        return lines.joined(separator: "\n")
    }
}
