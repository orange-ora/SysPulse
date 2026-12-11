import AppKit
import Combine
import QuartzCore
import SwiftUI


/// 状态栏项 + 下拉面板的控制器。
///
/// 位置由系统统一排版（从右往左挤），右侧空间不足时会自动降级成更窄的档位。
///
/// 曾经尝试用自绘窗口把读数钉在刘海左侧以获得固定位置，但菜单栏层的自绘窗口
/// **收不到点击**（窗口在最前面、`ignoresMouseEvents = false`，仍然一个鼠标事件
/// 都收不到），会导致面板打不开，因此回到系统状态栏项方案。
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let statusItem: NSStatusItem
    private var statusGlassView: StatusItemGlassView?
    private var glassSizingImage: NSImage?
    private let popover = NSPopover()
    private let monitor = SystemMonitor()
    private let preferences = Preferences.shared
    private var cancellables = Set<AnyCancellable>()
    private var outsideClickMonitor: Any?
    private var expandedInterface: StatusItemExpandedInterface?
    /// 初次 show 的异步回调和自定义开合动画共用交互状态。
    private var isPanelOpen = false
    private var presentationAnimation: PanelPresentationAnimation?
    private var presentationGeneration = 0
    private var isWaitingForShow = false
    private weak var preparedPanelWindow: NSWindow?
    private var preparedPanelAlpha: CGFloat?
    private var suspendPanelSizing: (() -> Void)?
    private var restorePanelSizing: (() -> Void)?
    private var isClosingPresentation = false
    private weak var observedStatusWindow: NSWindow?
    private var statusWindowObservers: [NSObjectProtocol] = []
    private var anchorSyncScheduled = false
    /// 上一次看到的状态栏窗口 **x**。
    ///
    /// 为什么只认 x、不认整个 frame：系统换档时**分两段**改状态栏窗口——
    /// 先改**宽度**（x 不动），约 15ms 后才改 **x**。宽度变化只是排版中间态，
    /// 这一刻算出的锚点中心（旧 x + 新宽度/2）是错的；**x 变化才代表排版完成**。
    /// ⚠️ 踩过的坑：以前拿"frame 变了"当判据，于是在宽度刚变、x 还没跟上时就动手，
    /// 面板先被摆到错误位置、再跳回正确位置——用户看到的就是"箭头先反向跳一下"。
    /// 实测把所有 `show` 都关掉后系统**从不主动移动面板**，所以那一下确实是抢跑造成的。
    private var lastSeenStatusWindowX: CGFloat?
    /// 上一次**真正用于定位**的窗口 frame。
    private var lastStatusWindowFrame: NSRect?
    /// 正在跑的面板位移动画（nil = 没有）
    private var anchorAnimation: PanelAnchorAnimation?
    /// 横向位移与长条过渡统一为 0.14 秒，减少拖影和等待感。
    /// 前版 0.18 秒的实测数据仅作历史参考，不代表当前预览已经验收。
    private let anchorAnimationDuration: CFTimeInterval = 0.14
    /// 上一次渲染出来的图片宽度。换档时用它和新宽度求差，预测系统改完之后的窗口宽度。
    private var lastRenderedImageWidth: CGFloat?
    /// 文字层缓存的键与图片，见 `textImage(for:density:appearance:)`
    private var cachedTextImageKey: TextImageKey?
    private var cachedTextImage: NSImage?
    /// 上一次写进 `toolTip` 的采样时间戳；提示文字只由采样决定，同一份采样不必重设
    private var tooltipSnapshotTimestamp: Date?
    /// 引发内容宽度变化的快照身份；同一快照的多个回调仍可能看到窗口中间态。
    /// 只比较身份，不按时长等待；下一份采样到达后恢复正常升级判定。
    private var shapeChangeSnapshotTimestamp: Date?
    /// 动画进行中收到的点击先记账，等动画结束再补上，避免被系统忽略
    private var pendingToggle = false
    private var isAnimating = false

    /// 由宽到窄的档位顺序
    private let densityOrder: [MenuBarDensity] = [.full, .compact, .minimal]
    /// 实测得到的当前档位下标；nil 表示还没测量过，先按用户选择的上限渲染
    private var measuredDensityIndex: Int?
    /// 各档位实测过的最大图片宽度，用来判断"升档是否放得下"
    private var densityWidths: [CGFloat] = [0, 0, 0]
    /// 流彩平时以 16fps 漂移，扫动激起粒子时短暂提高帧率。
    private var effectFrameInterval: TimeInterval {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return 1.0 / 10
        }
        switch preferences.menuBarEffect {
        case .glow: return statusGlassView?.hasParticleWake == true ? 1.0 / 30 : 1.0 / 16
        case .iridescent: return 1.0 / 16
        case .diffuse, .off: return 1.0 / 10
        }
    }
    // 共用实际经过秒数，各效果在自己的绘制函数里换算周期。
    /// 所有背景效果共用的轻量定时器。
    private var effectTimer: Timer?
    /// 已经过的秒数（不是 0…1 相位）。按单调时钟推进，回调延迟不改变动画速度。
    private var effectElapsed: Double = 0
    private var effectStartedAt: CFTimeInterval = 0
    /// 屏幕不可见（休眠 / 锁屏 / 屏保）时挂起动效。挂起 != 关闭：
    /// 回来之后若用户开关仍为开，要自动续上。
    ///
    /// ⚠️ **必须按来源分别记账，不能用一个 Bool。** 这几个条件会**重叠**：
    /// 锁屏之后显示器再休眠 = 两次挂起，但唤醒时只会来一条恢复通知 ——
    /// 用单个 Bool 的话，那次恢复把标志清成 false 就以为没事了，可屏还锁着；
    /// 反过来（先休眠再锁屏、只来一条恢复）会永远卡在挂起。两种方向都错。
    /// 所以记成集合：**空了才算真的恢复**。
    private var effectSuspendReasons: Set<String> = []
    /// 挂在 `NSWorkspace` / `DistributedNotificationCenter` 上的观察者，deinit 时要摘掉
    private var effectObservers: [NSObjectProtocol] = []
    /// 最近几次采样到的状态栏项左边缘位置。
    ///
    /// 为什么需要它：系统在菜单栏拥挤时会把状态项**挪到极左的折叠区**，此时读到的
    /// `window.frame.minX` 会突然变得很小（实测在 956 与 513 之间跳，对应余量
    /// −31.5 与 −474.5）。如果直接用"这一次"的 minX 判断余量，就会把系统的过渡位置
    /// 当成"完全放不下"而误降档。用最近几次的最大值既保守又抗这种瞬时跳变。
    private var recentMinX: [CGFloat] = []
    /// 降档判据用的采样窗口（拍）：**变挤要连续两拍才算数**。
    ///
    /// 原先降档和升档共用"最近 5 拍取最大值"，抗瞬时跳变很稳，代价是**每次真的变挤都要等 5 拍**
    /// ——实测"空间已经不够"到"真的换档"隔了 **9.93 秒**（刷新周期 2 秒），用户看到的就是
    /// "该变双行了却半天不动"。改成 2 拍：任何**单拍**毛刺照样被吃掉（两拍取最大时，
    /// 那个尖峰会被上一拍的旧值压住，实测 440pt 级的折叠区跳变也压得住），但反应只延迟一拍。
    /// 升档仍用 5 拍（升上去放不下会被刘海整条吞掉，宁可保守）。
    private let downgradeWindowSamples = 2
    /// 三个档位的宽度是否已经用**完整数据**量过（见 `primeDensityWidths`）
    private var didPrimeDensityWidths = false
    /// 上次量宽度时的显示项组合：换显示项会改变各档宽度，要重新量
    private var primedMetricSet: [Bool] = []
    /// 上一次升降档的时间：切换后先冷却一段时间再重新判定，避免自激
    private var lastDensityChangeAt: Date?
    private let densityCooldown: TimeInterval = 2.0
    /// 升档需要多留的余量（pt）：必须明显大于"降档带来的余量增量"，否则会来回横跳
    private let densityUpgradeBuffer: CGFloat = 14

    init(useNativeExpandedInterface: Bool = true) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if useNativeExpandedInterface, #available(macOS 27.0, *) {
            expandedInterface = StatusItemExpandedInterface.install(on: statusItem,
                didBegin: { [weak self] in self?.openFromExpandedInterface() },
                didEnd: { [weak self] in self?.requestPanelClose() })
        }
        if expandedInterface == nil, let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
        }

        // 不能用 .transient：点状态栏图标时系统会先把弹窗当成"点了外部"自动关掉，
        // 紧接着按钮事件才到达，此时 isShown 已经是 false，于是又被重新打开——
        // 表现就是怎么点都关不上。改用 .applicationDefined 自己管外部点击，状态才可控。
        popover.behavior = .applicationDefined
        // 保留即时 show / close，原生窗口整体从菜单栏平滑展开与收回。
        popover.animates = false
        popover.delegate = self
        // 面板保留柔白玻璃，菜单栏图标仍按所在窗口的外观绘制。
        popover.appearance = NSAppearance(named: .aqua)
        effectObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
                self?.applyEffectState(redrawIfStopped: false)
            })

        // 点到别的 App / 桌面就收起。状态栏项窗口由系统持有，点击也走全局监听。
        var outsideEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        if expandedInterface != nil { outsideEvents.insert(.leftMouseUp) }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: outsideEvents) { [weak self] event in
            guard let self else { return }
            // 全局事件没有应用窗口，locationInWindow 即屏幕坐标（不读取稍后的鼠标位置）。
            let inside = self.isPointOnStatusItem(event.locationInWindow)
            if event.type == .leftMouseUp {
                if self.expandedInterface?.shouldCloseOnMouseUp(inside: inside) == true {
                    if self.isClosingPresentation {
                        self.reopenPresentation()
                    } else {
                        self.closePopoverIfShown()
                    }
                }
                return
            }
            if event.type == .leftMouseDown {
                self.expandedInterface?.recordMouseDown(inside: inside, at: event.timestamp)
            }
            guard self.popover.isShown, !inside else { return }
            self.closePopoverIfShown()
        }


        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        monitor.$snapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] snapshot in
                self?.updateStatusItem(with: snapshot)
            }
            .store(in: &cancellables)

        // 只有改变菜单栏内容/排版的偏好才触发重绘。
        // 面板通透度在拖动时连续发布，不能让这些变化进入状态栏的宽度/锚点状态机。
        let menuBarChanges: [AnyPublisher<Void, Never>] = [
            preferences.$showNetwork.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            preferences.$showCPU.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            preferences.$showGPU.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            preferences.$showMemory.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            preferences.$menuBarLayout.dropFirst().map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(menuBarChanges)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                DispatchQueue.main.async {
                    self.updateStatusItem(with: self.monitor.snapshot)
                }
            }
            .store(in: &cancellables)

        // 只有刷新频率变了才重启定时器。
        // 之前是"任何偏好变化都重启"，于是改一个显示项会在极短时间内把状态栏重画两次
        // （立刻一次 + 刚重启的定时器紧接着又一次），看起来就像闪了两下。
        preferences.$refreshInterval
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.monitor.restartTimer()
            }
            .store(in: &cancellables)

        monitor.start()

        // 玻璃内的微粒使用共用的轻量时钟；只更新背景，字面复用缓存。
        // 动效帧不参与排版档位决策，关闭后立刻停表。
        preferences.$menuBarEffect
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applyEffectState(redrawIfStopped: true)
            }
            .store(in: &cancellables)
        observeEffectSuspendConditions()
        applyEffectState(redrawIfStopped: false)
    }

    // MARK: - 背景动效

    /// 屏幕看不见的时候别烧 CPU。
    ///
    /// 动效空闲占用本来就不便宜（流光在帧率 15 时实测约 **14.8% CPU**），而显示器休眠、锁屏、
    /// 屏保这三种状态下**根本没人看得到菜单栏**，那部分算力是纯浪费 —— 在笔记本上直接
    /// 变成续航。所以这些条件里任意一个成立就停表，全都解除后自动续上。
    ///
    /// 为什么要监听这么多条：它们覆盖面不同且互不完全包含 ——
    /// `screensDidSleep` 只管显示器断电；锁屏时显示器可能还亮着；屏保又可能先于锁屏。
    /// 少听一条就会出现"锁着屏还在重画"。
    /// （实测 2026-09-30：挂起生效时 CPU 9.40% → 0.80%，恢复后 → 10.15%，可逆。
    ///  验证时是**合成投递** `com.apple.screensaver.didstart/didstop` 触发的。）
    private func observeEffectSuspendConditions() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distribute = DistributedNotificationCenter.default()

        // 每个来源用独立的 key 记账，互不覆盖（重叠场景见 effectSuspendReasons 注释）
        func watch(_ center: NotificationCenter, _ name: Notification.Name, key: String) {
            effectObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.effectSuspendReasons.insert(key)
                self.applyEffectState(redrawIfStopped: false)
            })
        }
        func watchResume(_ center: NotificationCenter, _ name: Notification.Name, key: String) {
            effectObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.effectSuspendReasons.remove(key)
                self.applyEffectState(redrawIfStopped: true)
            })
        }

        // 显示器休眠 / 唤醒
        watch(workspace, NSWorkspace.screensDidSleepNotification, key: "screens")
        watchResume(workspace, NSWorkspace.screensDidWakeNotification, key: "screens")
        // 锁屏 / 解锁（快速用户切换、切换登录会话也会走到这里）
        watch(workspace, NSWorkspace.sessionDidResignActiveNotification, key: "session")
        watchResume(workspace, NSWorkspace.sessionDidBecomeActiveNotification, key: "session")
        // 屏保起停
        watch(distribute, Notification.Name("com.apple.screensaver.didstart"), key: "screensaver")
        watchResume(distribute, Notification.Name("com.apple.screensaver.didstop"), key: "screensaver")
        // 锁屏状态的分布式通知（和上面的 session 通知互为补充）
        watch(distribute, Notification.Name("com.apple.screenIsLocked"), key: "lock")
        watchResume(distribute, Notification.Name("com.apple.screenIsUnlocked"), key: "lock")
    }

    /// 按「效果选择」× 「屏幕可见性」两个条件决定动效该不该跑。
    ///
    /// - Parameter redrawIfStopped: 停下来之后要不要立刻按当前相位补画一次。
    ///   用户手动切成「关闭」时需要（要立刻擦掉背景，见原逻辑）；睡眠/锁屏时不需要。
    private func applyEffectState(redrawIfStopped: Bool) {
        statusGlassView?.setHoverEnabled(preferences.menuBarEffect != .off &&
                                        effectSuspendReasons.isEmpty)
        if preferences.menuBarEffect != .off, effectSuspendReasons.isEmpty {
            startEffectTimer()
        } else {
            let wasRunning = effectTimer != nil
            stopEffectTimer()
            if redrawIfStopped, wasRunning || preferences.menuBarEffect == .off {
                updateStatusItem(with: monitor.snapshot)
            }
        }
    }

    private func startEffectTimer() {
        let interval = effectFrameInterval
        if let effectTimer {
            guard effectTimer.timeInterval != interval else { return }
            effectTimer.invalidate()
        } else {
            effectStartedAt = CACurrentMediaTime() - effectElapsed
        }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.effectElapsed = CACurrentMediaTime() - self.effectStartedAt
            // 背景与面板开合并行更新；复用文字缓存且不触发排版档位决策。
            autoreleasepool {
                self.updateStatusItem(with: self.monitor.snapshot, allowLayoutChange: false)
            }
            if self.preferences.menuBarEffect == .glow, self.effectTimer?.isValid == true {
                self.startEffectTimer()
            }
        }
        timer.tolerance = interval * 0.1
        RunLoop.main.add(timer, forMode: .common)
        effectTimer = timer
    }

    private func stopEffectTimer() {
        effectTimer?.invalidate()
        effectTimer = nil
        effectElapsed = 0
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        let workspace = NSWorkspace.shared.notificationCenter
        let distribute = DistributedNotificationCenter.default()
        for observer in effectObservers {
            workspace.removeObserver(observer)
            distribute.removeObserver(observer)
        }
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        for observer in statusWindowObservers { NotificationCenter.default.removeObserver(observer) }
        anchorAnimation?.cancel()
        presentationAnimation?.restore()
    }

    /// 判断某个屏幕坐标点是否落在状态栏图标上
    private func isPointOnStatusItem(_ point: NSPoint) -> Bool {
        guard let button = statusItem.button, let window = button.window else { return false }
        let frameInScreen = window.convertToScreen(button.convert(button.bounds, to: nil))
        return frameInScreen.contains(point)
    }

    private func menuAnchorRectInScreen() -> NSRect? {
        guard let button = statusItem.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    /// 收起面板（外部点击、菜单选项选完都走这里）。
    ///
    /// 注意：菜单项刚被点击时 `NSMenu` 还在收尾，直接 `performClose` **不会失效但也不会
    /// 立刻从屏幕消失**（实测 `isShown` 立刻变 false，窗口却还在），所以丢到下一个 runloop
    /// 再关，让菜单先收干净。
    func closePopoverIfShown() {
        DispatchQueue.main.async { [weak self] in
            // 原生菜单栏会话留到动画结束，在 popoverDidClose 中清理。
            self?.requestPanelClose()
        }
    }

    private func requestPanelClose() {
        // 外部点击或会话结束优先收起，清除先前的重新打开意图；重复关闭不重启动画。
        pendingToggle = false
        guard isPanelOpen else { return }
        if isWaitingForShow {
            pendingToggle = true
        } else {
            beginClosePresentation()
        }
    }

    private func openFromExpandedInterface() {
        // 会话回调表达的是目标状态，不是又一次 toggle。
        pendingToggle = false
        guard !isPanelOpen else { return }
        if isClosingPresentation {
            reopenPresentation()
        } else {
            applyToggle()
        }
    }

    private func beginClosePresentation() {
        guard isPanelOpen, !isClosingPresentation else { return }
        isPanelOpen = false
        isAnimating = true
        isClosingPresentation = true
        presentationGeneration += 1
        let generation = presentationGeneration
        anchorAnimation?.cancel()
        anchorAnimation = nil
        guard let window = popover.contentViewController?.view.window else {
            popover.performClose(nil)
            return
        }
        guard popover.contentViewController is PanelContentController,
              let animation = presentationAnimation ?? PanelPresentationAnimation(popover: popover, window: window, menuAnchor: menuAnchorRectInScreen()) else {
            popover.performClose(nil)
            return
        }
        window.ignoresMouseEvents = true
        suspendPanelSizing?()
        presentationAnimation = animation
        animation.close { [weak self] in
            guard let self, self.presentationGeneration == generation,
                  self.isClosingPresentation else { return }
            self.popover.performClose(nil)
        }
    }

    @objc private func screenParametersChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateStatusItem(with: self.monitor.snapshot)
        }
    }

    // MARK: - 交互

    @objc private func togglePopover(_ sender: Any?) {
        // 开合期间直接从当前状态反向；AppKit 尚未 show 时按净点击次数记账。
        guard !isAnimating else {
            if isClosingPresentation {
                pendingToggle = false
                reopenPresentation()
            } else if isPanelOpen, !isWaitingForShow {
                pendingToggle = false
                beginClosePresentation()
            } else {
                pendingToggle.toggle()
            }
            return
        }
        applyToggle()
    }

    private func applyToggle() {
        if isPanelOpen {
            beginClosePresentation()
            return
        }
        guard let button = statusItem.button else { return }

        // 面板内容按需创建：NSHostingController + 整个 SwiftUI 视图树（含窗口图层）
        // 实测要占 35MB 左右，而且关掉之后系统也不回收，还会每秒跟着数据重绘。
        // 所以关闭时释放，下次打开再建（历史曲线在 SystemMonitor 里，不受影响）。
        if popover.contentViewController == nil {
            // 设置页保留面板，允许连续调整；外部点击和状态栏按钮仍负责收起。
            popover.hasFullSizeContent = true
            let measurement = PanelContentMeasurement()
            let view = DashboardView(monitor: monitor, preferences: preferences, usesWindowSurface: true,
                naturalSizeDidChange: { size in measurement.receive(size) }, detailMotion: measurement.detailAnimation)
                .background(PanelWindowAttachment { [weak self] window in self?.preparePanelWindow(window) })
            let hosting = NSHostingController(rootView: view)
            hosting.safeAreaRegions = []
            hosting.sizingOptions = .preferredContentSize
            if let content = PanelContentController(hosting: hosting, preferences: preferences) {
                content.didChangePresentationSize = { [weak self, weak content] size in
                    guard let self, let content, self.popover.contentViewController === content,
                          self.popover.isShown else { return }
                    self.popover.contentSize = size
                }
                suspendPanelSizing = { [weak content] in content?.suspendSizeUpdates() }
                restorePanelSizing = { [weak content] in content?.restoreSizeUpdates() }
                popover.contentViewController = content
                measurement.attach(content)
            } else {
                suspendPanelSizing = nil
                restorePanelSizing = nil
                popover.hasFullSizeContent = false
                hosting.safeAreaRegions = .all
                hosting.rootView = DashboardView(monitor: monitor, preferences: preferences)
                    .background(PanelWindowAttachment { [weak self] window in self?.preparePanelWindow(window) })
                popover.contentViewController = hosting
            }
        }

        // 关键：先激活 App。状态栏 App 平时不是活动 App，否则面板里的第一次点击会被
        // 系统用去「激活 App + 让弹窗成为 key window」，这一次点击不会传给控件。
        isPanelOpen = true
        isAnimating = true
        isWaitingForShow = true
        isClosingPresentation = false
        presentationGeneration += 1
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: anchorRect(for: button), of: button, preferredEdge: .minY)
        // 初始定位用的是当前 frame：观测基准与定位基准一起记账，
        // 这样面板刚打开时不会被"误判成刚变化"而白等一次去抖。
        lastStatusWindowFrame = button.window?.frame
        lastSeenStatusWindowX = button.window?.frame.minX
        popover.contentViewController?.view.window?.makeKey()
    }

    /// 面板箭头锚定的矩形：**1pt 宽、居中在按钮中心**。
    ///
    /// 系统会把面板居中在这个矩形上、箭头对准矩形中心，所以 1pt 和整个 `button.bounds`
    /// 定位结果一样。⚠️ 但**不能用 `button.bounds`**：实测那会在状态栏窗口**变窄**时
    /// 让系统把面板重新摆一次 —— 存下来的定位矩形（229pt）比新窗口（184pt）宽，
    /// 被夹到新边界后中心正好落到「旧 x + 新宽度/2」那个中间态上（实测面板先向左跳 22pt）。
    /// 这个坑**只在刚打开面板时**出现：开面板那一句原本用的是整个 bounds，
    /// 而之后每次重新定位用的都是 1pt 矩形（不会越界，系统重算也还是同一个中心 → 不动）。
    private func anchorRect(for button: NSStatusBarButton) -> NSRect {
        NSRect(x: button.bounds.midX - 0.5, y: 0, width: 1, height: button.bounds.height)
    }

    /// 面板开着时，如果**系统把状态栏窗口的 x 挪了**，就把面板重新锚定到新的图标中心。
    ///
    /// - `NSPopover` **不会跟着锚点自己走**：图标宽度变了、窗口挪了，面板都停在原地
    ///   （实测偏差能到 +107.5pt，箭头直接指到图标边缘）。必须自己补一次 `show`。
    /// - ✅ **判据只看 x，不看整个 frame**（2026-09-16 用逐毫秒采样定的案）：
    ///   系统换档时**分两段**改状态栏窗口——先改**宽度**（x 不动），约 **15ms** 后才改 **x**：
    ///   ```
    ///   t=3.0102  win x=1102 w=121 → w=184   ← 只是中间态：宽度变了、x 还是旧的
    ///   t=3.0252  win x=1102 → 1039          ← x 就位，排版完成
    ///   ```
    ///   宽度变化时算出的锚点中心（旧 x + 新宽度/2）是**错的**。旧代码拿"frame 变了"当判据，
    ///   于是在第一段就动手，面板被摆到错误位置（用户看到的"反向跳一下"），x 就位后再跳回来。
    ///   **把代码里所有 `show` 关掉的对照实验证明：系统自己从不移动面板**，那一下就是抢跑。
    /// - 这个检查每次重绘都会跑（含动效的每一帧），没变化时只是一次数值比较，开销可忽略。
    ///   因为只在 x 变化时才动手，而 x 的**最后一次**变化必然就是排版完成，所以一次到位、
    ///   不需要去抖、预测或事后校正。
    /// - 唯一例外：w 与 x 是系统的两个属性、两次更新，极快连点（间隔 <20ms）时本拍可能读到
    ///   "新 x + 旧 w"，所以定位前**再读一次** frame。
    /// - 这里最终走 `showPanel` → `movePanel` → **`PanelAnchorAnimation`（180ms 缓出滑动）**。
    ///   ⚠️ 曾经这里写的是"不做位移动画、一帧到位"——那是**旧的 CVDisplayLink 版本**被回滚时的
    ///   状态，早就过时了。**位移动画是用户明确要求保留的**（"移动丝滑一点"），
    ///   回滚 Q 弹动画时刻意留了下来，别照着这句旧话把它删掉。
    private func syncPanelAnchor() {
        guard !isAnimating else { return }
        guard let button = statusItem.button, let win = button.window else { return }
        let frame = win.frame
        let xMoved = (lastSeenStatusWindowX != nil && lastSeenStatusWindowX != frame.minX)
        lastSeenStatusWindowX = frame.minX

        guard isPanelOpen, xMoved else { return }

        // x 变了：排版已落定。**重新读一次** frame 再用——w 和 x 是系统两个属性、
        // 两次更新，本拍可能读到"新 x + 旧 w"（极快连点时会遇到），直接用会算错中心。
        showPanel(at: button.window?.frame ?? frame, button: button)
    }


    /// 以给定的状态栏窗口 frame 为中心重新锚定面板（内部走 180ms 缓出滑动）。
    ///
    /// 只在 `syncPanelAnchor` 确认"系统排版已完成"之后调用，拿到的**目标**是最终值，
    /// 不需要预测、去抖或事后校正；但**到位过程**是逐帧插值的动画（见 `movePanel`）。
    private func showPanel(at frame: NSRect, button btn: NSStatusBarButton) {
        lastStatusWindowFrame = frame
        lastSeenStatusWindowX = frame.minX
        movePanel(arrowTo: frame.midX, button: btn)
    }

    /// 让面板的箭头对准屏幕横坐标 `screenX`（单次 `show`；平滑移动由 `movePanel` 逐帧驱动）。
    ///
    /// 锚点用一个 1pt 的矩形表达：系统把面板**居中在锚点矩形上**，所以矩形中心就是箭头位置。
    /// ⚠️ 矩形必须落在按钮范围内，否则系统的 `show` 会被**静默忽略**（2026-09-16 实测）。
    @discardableResult
    private func placePanel(arrowAt screenX: CGFloat, button: NSStatusBarButton) -> Bool {
        guard let window = button.window else { return false }
        let localX = screenX - window.frame.minX
        guard localX >= 0.5, localX <= button.bounds.width - 0.5 else { return false }
        let rect = NSRect(x: localX - 0.5, y: 0, width: 1, height: button.bounds.height)
        popover.show(relativeTo: rect, of: button, preferredEdge: .minY)
        return true
    }

    /// 平滑地把面板挪到新锚点（从面板**当前真实位置**起算，`anchorAnimationDuration` 秒 ease-out）。
    ///
    /// - 起点用面板当前的位置：换档时系统会先把面板按"旧 x + 新宽度"摆错一次，但那一帧
    ///   还没提交就被我们接管（见 `reanchorForPredictedResize`），所以起点仍是换档前那个
    ///   正确位置，不会出现"先跳一下再滑"；
    /// - 重复调用 = **重新定向**：取消旧动画、从当前位置起算新目标，不会和目标打架；
    /// - 已经在目标上（<0.5pt）就什么都不做，避免无意义的动画。
    private func movePanel(arrowTo screenX: CGFloat, button: NSStatusBarButton) {
        guard isPanelOpen, !isAnimating, let panelWindow = popover.contentViewController?.view.window else { return }
        let current = panelWindow.frame.midX
        guard abs(current - screenX) > 0.5 else { return }
        // 目标没变就别重启：换档时预测和"x 就位后的精确纠正"会先后提出**同一个**目标，
        // 重启会把 180ms 的缓出重新计时（实测总时长被拉长到 243ms），而且中途速度会顿一下。
        if let running = anchorAnimation, abs(running.target - screenX) <= 0.5 { return }
        (popover.contentViewController as? PanelContentController)?.finishDetailAnimation()
        anchorAnimation?.cancel()
        anchorAnimation = PanelAnchorAnimation(
            from: current,
            to: screenX,
            duration: anchorAnimationDuration,
            onFrame: { [weak self] x in
                guard let self, self.isPanelOpen, self.popover.isShown,
                      let btn = self.statusItem.button else { return }
                self.placePanel(arrowAt: x, button: btn)
            },
            onFinish: { [weak self] in self?.anchorAnimation = nil }
        )
        anchorAnimation?.start(in: panelWindow)
    }

    private func preparePanelWindow(_ window: NSWindow) {
        guard isWaitingForShow, preparedPanelWindow == nil,
              window === popover.contentViewController?.view.window else { return }
        preparedPanelWindow = window
        preparedPanelAlpha = window.alphaValue
        window.alphaValue = 0
    }

    private func restorePreparedPanelWindow() {
        if let alpha = preparedPanelAlpha { preparedPanelWindow?.alphaValue = alpha }
        preparedPanelWindow = nil
        preparedPanelAlpha = nil
    }

    func popoverDidShow(_ notification: Notification) {
        // 位移逐帧调用 show，不能因此重播开合或消费连点。
        guard isWaitingForShow, isPanelOpen else { return }
        isWaitingForShow = false
        if expandedInterface != nil, pendingToggle {
            pendingToggle = false
            popover.performClose(nil)
            return
        }
        guard let window = popover.contentViewController?.view.window else {
            restorePreparedPanelWindow()
            finishAnimation()
            return
        }
        window.ignoresMouseEvents = false
        if let content = popover.contentViewController as? PanelContentController {
            popover.contentSize = content.prepareFullSizeLayout()
        }
        let alpha = preparedPanelWindow === window ? preparedPanelAlpha : nil
        guard popover.contentViewController is PanelContentController,
              let animation = PanelPresentationAnimation(popover: popover, window: window, visibleAlpha: alpha, menuAnchor: menuAnchorRectInScreen()) else {
            restorePreparedPanelWindow()
            finishAnimation()
            return
        }
        preparedPanelWindow = nil
        preparedPanelAlpha = nil
        suspendPanelSizing?()
        presentationAnimation = animation
        let generation = presentationGeneration
        animation.open { [weak self] in self?.finishOpenPresentation(generation: generation) }
    }

    private func finishOpenPresentation(generation: Int) {
        guard presentationGeneration == generation, isPanelOpen else { return }
        presentationAnimation?.restore()
        presentationAnimation = nil
        restorePanelSizing?()
        finishAnimation()
    }

    private func reopenPresentation() {
        guard let animation = presentationAnimation else { pendingToggle.toggle(); return }
        isPanelOpen = true
        isClosingPresentation = false
        presentationGeneration += 1
        let generation = presentationGeneration
        popover.contentViewController?.view.window?.ignoresMouseEvents = false
        animation.reopen { [weak self] in self?.finishOpenPresentation(generation: generation) }
    }

    func popoverDidClose(_ notification: Notification) {
        isPanelOpen = false
        isWaitingForShow = false
        isClosingPresentation = false
        presentationGeneration += 1
        restorePreparedPanelWindow()
        popover.contentViewController?.view.window?.ignoresMouseEvents = false
        presentationAnimation?.restore()
        presentationAnimation = nil
        restorePanelSizing?()
        suspendPanelSizing = nil
        restorePanelSizing = nil
        anchorAnimation?.cancel()
        anchorAnimation = nil
        lastSeenStatusWindowX = nil
        lastStatusWindowFrame = nil
        // 先释放旧内容，再消费连点；否则会抹掉刚重新创建的内容控制器。
        popover.contentViewController = nil
        if !pendingToggle { expandedInterface?.cancel() }
        finishAnimation()
    }

    private func finishAnimation() {
        isAnimating = false
        guard pendingToggle else {
            syncPanelAnchor()
            return
        }
        pendingToggle = false
        applyToggle()
    }

    /// 仅观察当前系统状态栏窗口，不把窗口通知送入采样或排版档位判定。
    private func observeStatusWindow(_ window: NSWindow?) {
        guard observedStatusWindow !== window else { return }
        for observer in statusWindowObservers { NotificationCenter.default.removeObserver(observer) }
        statusWindowObservers.removeAll()
        observedStatusWindow = window
        guard let window else { return }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            let observer = NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                guard let self, !self.anchorSyncScheduled else { return }
                self.anchorSyncScheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.anchorSyncScheduled = false
                    self.statusGlassView?.syncScreenPosition()
                    // 沿用只认 x 的完成判据，宽度中间态不会抢跑面板定位。
                    self.syncPanelAnchor()
                }
            }
            statusWindowObservers.append(observer)
        }
    }

    // MARK: - 状态栏

    /// GPU 宽度状态与实际绘制段保持一致；未就绪时不能预估完整宽度。
    static func gpuWidthState(for snapshot: MetricsSnapshot, showGPU: Bool) -> (hasSegment: Bool, isTrustworthy: Bool) {
        let hasSegment = showGPU && snapshot.gpuUsage != nil
        return (hasSegment, !showGPU || hasSegment || snapshot.gpuUnavailable)
    }

    /// - Parameter allowLayoutChange: 是否允许在本次调用里重新决定排版档位。
    ///   动效的定时器每帧都会调用这里，**必须传 false**——否则升降档会以帧率（10Hz）反复触发，
    ///   测量值还没稳定就被下一次决策推翻，档位就会 full↔compact↔minimal 无限横跳。
    private func updateStatusItem(with snapshot: MetricsSnapshot, allowLayoutChange: Bool = true) {
        guard let button = statusItem.button else { return }
        observeStatusWindow(button.window)

        // 菜单栏外观跟着壁纸明暗走，状态栏项按钮是最可靠的取样点
        let appearance = button.effectiveAppearance
        // 宽度必须对应实际渲染的 GPU 段。gpuAvailable 包含“尚未拿到数据”，
        // 且与 gpuUnavailable 互为反值，不能用两者的或运算判断完整快照。
        let gpuWidth = Self.gpuWidthState(for: snapshot, showGPU: preferences.showGPU)
        let widthIsTrustworthy = gpuWidth.isTrustworthy
        let metricSet = [preferences.showNetwork, preferences.showCPU, preferences.showMemory,
                         preferences.showGPU, gpuWidth.hasSegment]
        // 先处理形状变化并量准各档，再让升档判据使用宽度；未就绪时丢弃旧缓存，
        // 仍可按位置降档，但不能用旧宽度或零宽度升级。
        if widthIsTrustworthy {
            if !didPrimeDensityWidths || metricSet != primedMetricSet {
                primeDensityWidths(with: snapshot, appearance: appearance, metricSet: metricSet)
            }
        } else {
            densityWidths = [0, 0, 0]
            didPrimeDensityWidths = false
            primedMetricSet = []
        }

        // ⚠️ **档位判定必须在取 `currentDensityIndex` 之前跑。**
        //
        // `adaptToAvailableSpace()` 改的是 `measuredDensityIndex`，而下面那句
        // `let index = currentDensityIndex` 才是**本次真正渲染**的档位。
        // 旧写法把它放在渲染之后，等于「这一拍做决策、下一拍才画出来」——
        // 而"下一拍"是什么取决于谁还会再调一次这里：
        //   · 动效开着 → 下一帧（DEVLOG 实测
        //     "决策 2.02s → 画出 2.08s"就是它，当时帧率更高所以间隔更短）
        //   · **动效关着（默认值）→ 只剩数据刷新定时器，要再等一整个刷新周期**
        //     2 秒刷新时就是白等 2 秒，加上判定本身需要的 2 拍，体感远不止文档记的 2.08 秒。
        //
        // 顺带解决第二个问题：这里读的是 `window.frame`。放在设 `button.image` **之前**读到的
        // 才是与**当前图标**一致的位置；放在之后读到的是系统改窗口宽度的**中间态**
        // —— 正是 `reanchorForPredictedResize` 花了一整份 DEVLOG 在防的那个值。
        //
        // 代价为零：`adaptToAvailableSpace()` 只读 `window.frame`（上一拍排版的结果）和偏好，
        // 不依赖 `image`，也不依赖 `button.image` 是否已经设置。
        //
        // 只有"数据真的刷新了"这一次才允许重算排版档位。
        // 动效的定时器每帧也会调用这里（allowLayoutChange: false）——如果让它也触发
        // 升降档判定，就会以 15Hz 反复决策：测量值还没稳定就被下一次推翻，档位在
        // full↔compact↔minimal 之间无限横跳（实测每秒一轮，菜单栏看起来像在"转"）。
        // 形状变化时窗口仍对应上一张图（例如极简缺 GPU 50pt → 有 GPU 74pt）。
        // 只在当前已显示宽度与新缓存一致时升级；不一致先渲染本档，下一拍再判断。
        let renderedWidthMatches = lastRenderedImageWidth.map {
            abs($0 - densityWidths[currentDensityIndex]) < 0.01
        } ?? false
        if lastRenderedImageWidth == nil ||
           (widthIsTrustworthy && didPrimeDensityWidths && !renderedWidthMatches) {
            shapeChangeSnapshotTimestamp = snapshot.timestamp
        }
        let isShapeChangeSnapshot = shapeChangeSnapshotTimestamp == snapshot.timestamp
        if allowLayoutChange {
            adaptToAvailableSpace(allowUpgrade: widthIsTrustworthy && didPrimeDensityWidths &&
                                  renderedWidthMatches && !isShapeChangeSnapshot)
        }
        if isShapeChangeSnapshot {
            // 首帧和形状改变时，同一快照的效果/偏好/布局回调可能仍读到旧窗口位置。
            // 数据帧已按原规则检查降档；直到下一份采样才收集新形状的几何历史。
            recentMinX.removeAll()
        }

        let index = currentDensityIndex

        let image = textImage(for: snapshot, density: densityOrder[index], appearance: appearance)
        // 当前档保留实测最大宽度，完整缓存已在上面的档位决策前建立。
        if widthIsTrustworthy, let width = image?.size.width {
            densityWidths[index] = max(densityWidths[index], width)
        }

        // 上一次的图片宽度要在换图**之前**取：换档预测靠它求宽度差
        let previousImageWidth = lastRenderedImageWidth
        lastRenderedImageWidth = image?.size.width
        applyMenuBarImage(image, to: button)
        if button.imagePosition != .imageOnly { button.imagePosition = .imageOnly }
        if tooltipSnapshotTimestamp != snapshot.timestamp {
            button.toolTip = MenuBarImage.tooltip(snapshot: snapshot)
            tooltipSnapshotTimestamp = snapshot.timestamp
        }

        // ⚠️ 档位判定已经在函数**开头**跑过了（原因见那里的长注释：放在渲染之后会白等一拍，
        // 动效关着时那一拍 = 一整个刷新周期）。这里**不要**再调用一次 `adaptToAvailableSpace()`。

        // 图标宽度/位置可能变了（切显示项、换排版档位、**启动时自动升档**）：
        // 只要当前锚点和上次对齐用的不一致，就把面板重新锚定一次。
        //
        // 关键：这一步**不放在 `allowLayoutChange` 里、也不依赖"是谁触发的"**。
        // 之前放在换档逻辑里，于是"启动时两行档自动升成单行"会漏掉——
        // 升档发生在渲染之后，那次检查时窗口还是旧位置，之后就再没机会对齐
        // （实测偏差停在 +107.5pt，正是用户看到的"箭头还留在两行档的中间"）。
        // 做成每次重绘都跑的幂等操作后，窗口无论什么时候挪到位，下一拍就追上。
        //
        // 顺序有讲究：**先按预测抢在系统摆错位置那一帧之前定位**（宽度刚变、x 还没就到），
        // 再走下面这套"等 x 变化后精确纠正"。反过来会被后者的中间态判据覆盖。
        reanchorForPredictedResize(
            previousImageWidth: previousImageWidth,
            newImageWidth: image?.size.width,
            button: button
        )
        syncPanelAnchor()
    }

    /// 文字层缓存的身份：同一份采样、同一档位、同一外观、同一组显示开关，画出来的字完全相同。
    private struct TextImageKey: Equatable {
        let timestamp: Date
        let density: MenuBarDensity
        let effect: MenuBarEffect
        let appearance: String?
        let showNetwork: Bool
        let showCPU: Bool
        let showMemory: Bool
        let showGPU: Bool
    }

    /// 文字层（不含背景）。它只取决于采样、档位、外观与显示开关，两次数据刷新之间
    /// 动效定时器每一拍拿到的都是同一份采样，所以直接复用上一张 `NSImage`。
    /// 每拍重画它会让 AppKit 重新光栅化文字、再排一次状态栏布局，而画出来的像素没有任何变化。
    ///
    /// 数值文字只随采样更新，水纹和星点由独立的背景层绘制。
    private func textImage(for snapshot: MetricsSnapshot, density: MenuBarDensity, appearance: NSAppearance?) -> NSImage? {
        let effect = preferences.menuBarEffect
        let render = {
            MenuBarImage.render(
                snapshot: snapshot,
                preferences: self.preferences,
                appearance: appearance,
                density: density,
                effect: effect,
                effectElapsed: effect != .off ? self.effectElapsed : nil,
                includesBackground: false
            )
        }
        // 液态玻璃与星点由独立背景承载，字面保持清晰。

        let key = TextImageKey(
            timestamp: snapshot.timestamp,
            density: density,
            effect: effect,
            appearance: appearance?.name.rawValue,
            showNetwork: preferences.showNetwork,
            showCPU: preferences.showCPU,
            showMemory: preferences.showMemory,
            showGPU: preferences.showGPU
        )
        if key == cachedTextImageKey, let cachedTextImage { return cachedTextImage }
        let image = render()
        cachedTextImageKey = key
        cachedTextImage = image
        return image
    }

    /// 保留系统按钮的图片尺寸与点击，非关闭光效共用内部的悬浮内容层。
    private func applyMenuBarImage(_ image: NSImage?, to button: NSStatusBarButton) {
        guard preferences.menuBarEffect != .off, let image, !image.isTemplate else {
            statusGlassView?.setHoverEnabled(false)
            statusGlassView?.removeFromSuperview()
            statusGlassView = nil
            glassSizingImage = nil
            if button.image !== image { button.image = image }
            return
        }
        if glassSizingImage?.size != image.size {
            let sizingImage = NSImage(size: image.size, flipped: false) { _ in true }
            sizingImage.isTemplate = false
            glassSizingImage = sizingImage
        }
        if button.image !== glassSizingImage { button.image = glassSizingImage }
        let usesGlass = preferences.menuBarEffect == .iridescent
        let glass: StatusItemGlassView
        if let existing = statusGlassView, existing.usesGlass == usesGlass {
            glass = existing
        } else {
            statusGlassView?.setHoverEnabled(false)
            statusGlassView?.removeFromSuperview()
            glass = StatusItemGlassView(frame: button.bounds, usesGlass: usesGlass)
            glass.autoresizingMask = [.width, .height]
            button.addSubview(glass)
            statusGlassView = glass
        }
        if glass.frame != button.bounds { glass.frame = button.bounds }
        let reduceMotionFrozen = (usesGlass || preferences.menuBarEffect == .glow)
            && NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let backgroundTime = reduceMotionFrozen ? 0 : effectElapsed
        glass.setParticleMotionEnabled(preferences.menuBarEffect == .glow && !reduceMotionFrozen && effectSuspendReasons.isEmpty)
        let background = MenuBarImage.background(size: image.size, appearance: button.effectiveAppearance,
                                                effect: preferences.menuBarEffect, elapsed: backgroundTime,
                                                foreground: image,
                                                backingScale: button.window?.backingScaleFactor ?? 2,
                                                rasterize: true, particleWakes: glass.particleWakes())
        glass.setImage(image, background: background)
        glass.setHoverShineEnabled(preferences.menuBarEffect != .glow)
        glass.setHoverEnabled(effectSuspendReasons.isEmpty)
        glass.updatePointerProximity()
    }

    /// 换档那一瞬间就按**预测的最终位置**把面板重新锚定好，抢在"系统用中间态摆错位置"
    /// 那一帧之前。
    ///
    /// 为什么需要它（2026-09-16 逐毫秒实测，数据见 `DEVLOG-面板跳动-2026-09-16.md` 第 7 节）：
    ///
    /// 系统改状态栏窗口宽度时会**当场**把这个面板按「**旧 x + 新宽度**」重摆一次
    /// （实测 `995 + 184/2 = 1087` → 面板被摆到 **903**），而窗口的 x 要再过 15~30ms
    /// 才挪到最终位置（真正的中心是 `1040 + 92 = 1132` → 面板该在 **948**）。
    /// 也就是说系统摆的那一下**差 45pt**，而且它是"宽的一侧"——因为面板右移时
    /// 系统却拿旧 x 算中心，于是**先向左跳**。
    ///
    /// 而只等 x 变化的旧逻辑要等到"看见 x 变化之后的下一拍重绘"才纠正：实测晚了
    /// **52ms**（当时动效帧 15fps 的粒度；**动效关掉时更是要等下一次数据刷新，最长 1 秒**），
    /// 那 45pt 的错误位置就被真真切切画出来了 —— 这就是用户看到的"反向跳一下"。
    ///
    /// 另一个方向（图标增加、窗口变宽）系统**根本不挪面板**（实测两次都没挪），
    /// 所以那里只有"箭头滞后"没有"跳"，用户看到的是正常的一次移动。
    ///
    /// **为什么敢预测**：状态栏项的**右边缘在换档前后守恒**（实测 `1224 → 1224`，
    /// 增加/减少两个方向、四次切换全部成立）。右边缘由菜单栏从右往左的排版决定，
    /// 本项自己变宽变窄不影响它。于是：
    ///
    /// ```
    /// 最终 x = 换档前的右边缘 − 新宽度
    /// ```
    ///
    /// ⚠️ 参考值必须是**上一次真正用于定位的 frame**（`lastStatusWindowFrame`），
    /// **不能现读 `button.window.frame`**——这一刻它正是中间态（旧 x + 新宽度），
    /// 拿它当参考就等于复刻系统的错误。万一预测没命中（右边缘真的动了），
    /// `syncPanelAnchor` 还会在 x 就位后再精确纠正一次，所以这里错一点也不会留疤。
    private func reanchorForPredictedResize(previousImageWidth: CGFloat?, newImageWidth: CGFloat?, button: NSStatusBarButton) {
        guard isPanelOpen, !isAnimating,
              let previousImageWidth, let newImageWidth,
              abs(newImageWidth - previousImageWidth) > 0.01,
              let reference = lastStatusWindowFrame,
              let window = button.window
        else { return }

        // 窗口宽度跟着图片宽度走（实测恒为「图片宽度 + 16」），所以宽度差可以直接搬到窗口上
        let predictedWidth = reference.width + (newImageWidth - previousImageWidth)
        let predicted = NSRect(
            x: reference.maxX - predictedWidth,
            y: reference.minY,
            width: predictedWidth,
            height: reference.height
        )

        // 锚点矩形取在**预测出来的中心**上。此刻窗口还是中间态，所以坐标要用它换算：
        // 预测中心在 button 坐标系里的位置 = 预测中心（屏幕）− 窗口当前 minX。
        // 无论系统有没有把新宽度应用上去，窗口的 x 都还是旧值，所以这个换算是对的。
        let localX = predicted.midX - window.frame.minX

        // ⚠️ 锚点必须落在按钮范围内，否则系统会**静默忽略**这次 show。
        // 实测：排版档位从「单行」跳到「极简」（窗口 229 → 88）时预测中心落在 localX=185，
        // 从极简跳回单行时落在 localX=−26.5，两次 `show` 都没生效（面板停在系统摆的位置）。
        // 判据 `旧宽度 > 1.5 × 新宽度` 时就会越界 —— 也就是说**只有"宽度缩到不足原来 2/3"
        // 的极端换档**（现实中只可能是排版档位变了，不是切显示项）会落到这里；
        // 那时交给 `syncPanelAnchor` 在 x 就位后兜底纠正，与改动前的行为一致。
        guard localX >= 0.5, localX <= button.bounds.width - 0.5 else { return }

        lastStatusWindowFrame = predicted
        movePanel(arrowTo: predicted.midX, button: button)
    }

    /// 用**一次完整快照**把三个档位的宽度一次性量准（只渲染取尺寸，不显示）。
    ///
    /// 为什么不能只靠"渲染到哪档量哪档"：启动第一次渲染时数据还没到位（GPU 段缺失 → 宽度偏小），
    /// 而升档判据必须先知道"更宽那档要多占多少"。量不准就会在放不下的时候升上去（见调用处注释）。
    /// 另外宽档不渲染就永远量不到（README.dev.md bug 3 的坑），所以这里**主动**把三档都渲一遍。
    private func primeDensityWidths(with snapshot: MetricsSnapshot, appearance: NSAppearance?, metricSet: [Bool]) {
        densityWidths = [0, 0, 0]
        for (index, density) in densityOrder.enumerated() {
            let image = MenuBarImage.render(
                snapshot: snapshot,
                preferences: preferences,
                appearance: appearance,
                density: density
            )
            guard let width = image?.size.width else { continue }
            densityWidths[index] = width
        }
        didPrimeDensityWidths = densityWidths.allSatisfy { $0 > 0 }
        primedMetricSet = metricSet
    }

    /// 用户选择的档位是「最宽上限」。「自动适应」从单行开始，放不下再逐级降。
    private var ceilingIndex: Int {
        switch preferences.menuBarLayout {
        case .auto, .full: return 0
        case .compact: return 1
        case .minimal: return 2
        }
    }

    /// 实际档位下标。
    ///
    /// 只有「自动适应」才会因为空间不足换用更窄的档位；用户明确选了某一档就一直用它，
    /// 空间不够时交给系统自己的收纳（菜单栏折叠箭头），这样单行样式不会被悄悄换掉。
    private var currentDensityIndex: Int {
        guard preferences.menuBarLayout == .auto else { return ceilingIndex }
        let measured = measuredDensityIndex ?? ceilingIndex
        return max(0, min(max(measured, ceilingIndex), densityOrder.count - 1))
    }

    /// 菜单栏项只要跨进刘海区域就完全不会被绘制，而右侧剩余宽度会随其他 App 的图标增减。
    ///
    /// 这里读取上一次布局后的实际横坐标来决定档位。关键是**升档必须确认"更宽的那一档
    /// 真的放得下"**：只按余量判断的话，降档后条目变窄、左边缘右移、余量又变大，
    /// 于是立刻升回宽档，宽档又放不下——就会每秒左右横跳，宽档那一秒还会被刘海吞掉。
    private func adaptToAvailableSpace(allowUpgrade: Bool) {
        guard preferences.menuBarLayout == .auto,
              let window = statusItem.button?.window,
              window.frame.width > 0
        else { return }

        // 被刘海吞掉的条目拿不到 window.screen，这里退回带刘海的那块屏幕，
        // 否则一旦被挤进去就再也降不了级，永远显示不出来。
        let screen = window.screen
            ?? NSScreen.screens.first { $0.auxiliaryTopRightArea != nil }
            ?? NSScreen.main
        guard let screen, let safeArea = screen.auxiliaryTopRightArea else { return }

        // 记录本次采样，并用**最近几次的最大 minX** 算余量（见 recentMinX 的注释）
        recentMinX.append(window.frame.minX)
        if recentMinX.count > 5 { recentMinX.removeFirst() }
        let effectiveMinX = recentMinX.max() ?? window.frame.minX

        // 实测：刘海右侧还要再留约 40pt 余量，太贴近边缘时系统不会绘制
        let margin = safeArea.minX + 40
        // 降档判据用**更短的窗口**（最近 2 拍）：单拍毛刺照样被吃掉（两拍取最大时尖峰会被
        // 上一拍的旧值压住），但真的变挤只延迟 1 拍。
        // 为什么不再用 5 拍：实测"空间已经不够"到"实际换档"整整隔了 **4~5 拍**
        // （刷新 2 秒时 8~10 秒），用户看到的就是"该变双行了却半天不动"。
        // 升档仍用 5 拍（`effectiveMinX`）——升上去放不下会被刘海整条吞掉，宁可保守。
        let downgradeSlack = (recentMinX.suffix(downgradeWindowSamples).max() ?? window.frame.minX) - margin


        // 刚切换过就等一会儿再判：切换会立刻改变图标宽度和左边缘，
        // 紧接着的那次测量是"切换中的过渡值"，拿它做决策必然自激。
        if let last = lastDensityChangeAt, Date().timeIntervalSince(last) < densityCooldown {
            return
        }

        // 从已实测档位出发决定目标档位（不用 currentDensityIndex——它会被 ceiling 夹住，
        // 用户换成固定档位时目标会算错）。
        func iconWidth(_ index: Int) -> CGFloat { densityWidths[min(max(index, 0), densityWidths.count - 1)] }

        var target = measuredDensityIndex ?? ceilingIndex


        // ① 太挤就降一级——**一次只降一级**，不要一路降到"放得下"为止。
        //    降级判断依赖"下一档的图标宽度"，而没渲染过的档位宽度是 0（未知）；
        //    一路降就会跳过中间档，导致那一档永远没被测量、之后再也升不回去
        //    （实测表现：冷启动后一路卡在极简档，两行档的宽度始终是 0）。
        if downgradeSlack < 0, target < densityOrder.count - 1 {
            target += 1
        }
        // ② 想升档：要求"当前档"与"更宽那一档"**都已测量**（未测量的宽度是 0，
        //    算出来的 gain 不会是正数，自然就不会升——留在当前档渲染一次，下轮就测到了），
        //    且余量要比两档宽度差再多留 `densityUpgradeBuffer`（吃掉测量噪声，
        //    否则会"升上去又放不下→再降"来回跳）。
        //    ⚠️ gain 的变量顺序写反过（得到负数），后果是升档分支永远进不去，
        //    表现为"自动档明明有空间却永远停在窄档"。
        if allowUpgrade, target > ceilingIndex {
            let wider = target - 1
            let widerWidth = iconWidth(wider)
            let currentWidth = iconWidth(target)
            let gain = widerWidth - currentWidth
            // 关键：不能用"当前档的余量"去判断能不能升档。
            // 升档会多占 gain 宽度，左边缘会相应**左移 gain**——必须看**升档后的左边缘**
            // 还满不满足"离安全区至少 40pt"。
            // 实测反例：两行档时 minX=1072（余量 84.5，看着够），但升到单行要多占 108，
            // 左边缘落到 964 —— 比要求的 988 还靠左 24pt，属于画不出来的区域。
            // 用旧写法（`slack > gain + buffer`）就会误升，结果单行整条被刘海吞掉。
            if widerWidth > 0, currentWidth > 0, gain > 0,
               effectiveMinX - gain >= margin + densityUpgradeBuffer {
                target = wider
            }
        }

        if target != (measuredDensityIndex ?? ceilingIndex) {
            measuredDensityIndex = target
            lastDensityChangeAt = Date()
        }

    }


    // MARK: -

    /// 内存按系统压力告警；正常与未知保留主色，不用占用率推断压力。
    static func memoryTint(for pressure: MemoryPressure) -> NSColor {
        switch pressure {
        case .normal, .unknown: return .labelColor
        case .warning: return .systemOrange
        case .critical: return .systemRed
        }
    }

    /// GPU 在 92% 开始黄警，97% 开始红警；平时适配系统菜单栏主色。
    static func gpuTint(for fraction: Double) -> NSColor {
        fraction >= 0.97 ? .systemRed : fraction >= 0.92 ? .systemYellow : .labelColor
    }

    /// CPU 占用越高颜色越警示，平时保持系统主色以适配浅色 / 深色菜单栏。
    static func tint(for fraction: Double) -> NSColor {
        switch fraction {
        case ..<0.80: return .labelColor
        case ..<0.92: return .systemOrange
        default: return .systemRed
        }
    }
}

/// macOS 27 的公开 AppKit API。按选择器桥接，让用旧 SDK 构建的二进制也能在 27 上使用它。
private final class StatusItemExpandedInterface: NSObject {
    private static let setter = NSSelectorFromString("setExpandedInterfaceDelegate:")
    private static let sessionGetter = NSSelectorFromString("expandedInterfaceSession")
    private static let cancelSelector = NSSelectorFromString("cancel")
    private weak var statusItem: NSStatusItem?
    private weak var pressedSession: NSObject?
    private var sessionBeganAt: TimeInterval = 0
    private let didBegin: () -> Void
    private let didEnd: () -> Void

    private init(statusItem: NSStatusItem, didBegin: @escaping () -> Void, didEnd: @escaping () -> Void) {
        self.statusItem = statusItem
        self.didBegin = didBegin
        self.didEnd = didEnd
    }

    static func install(on item: NSStatusItem, didBegin: @escaping () -> Void,
                        didEnd: @escaping () -> Void) -> StatusItemExpandedInterface? {
        guard item.responds(to: setter), item.responds(to: sessionGetter) else { return nil }
        let delegate = StatusItemExpandedInterface(statusItem: item, didBegin: didBegin, didEnd: didEnd)
        item.setValue(delegate, forKey: "expandedInterfaceDelegate")
        return delegate
    }

    private var activeSession: NSObject? {
        statusItem?.value(forKey: "expandedInterfaceSession") as? NSObject
    }

    func cancel() {
        guard let session = activeSession, session.responds(to: Self.cancelSelector),
              let method = session.method(for: Self.cancelSelector) else { return }
        // 公开 cancel 返回 void；不使用要求对象返回值的 perform(_:)，按 Objective-C 签名调用。
        typealias Cancel = @convention(c) (AnyObject, Selector) -> Void
        unsafeBitCast(method, to: Cancel.self)(session, Self.cancelSelector)
    }

    // macOS 27 在同一状态项上再次点击不会自动结束 expanded session。
    // 只接管在当前会话内按下、且在同一状态项内抬起的手势；首次打开仍完全由系统负责。
    func recordMouseDown(inside: Bool, at timestamp: TimeInterval) {
        pressedSession = inside && timestamp > sessionBeganAt ? activeSession : nil
    }

    func shouldCloseOnMouseUp(inside: Bool) -> Bool {
        defer { pressedSession = nil }
        guard let pressedSession else { return false }
        return inside && pressedSession === activeSession
    }

    @objc(statusItem:didBeginExpandedInterfaceSession:)
    private func sessionDidBegin(_ item: NSStatusItem, session: NSObject) {
        guard item === statusItem, activeSession === session else { return }
        sessionBeganAt = ProcessInfo.processInfo.systemUptime
        pressedSession = nil
        didBegin()
    }

    @objc(statusItemDidEndExpandedInterfaceSession:animated:)
    private func sessionDidEnd(_ item: NSStatusItem, animated: Bool) {
        // 迟到的结束回调不能关闭已经进入下一次会话的面板。
        guard item === statusItem, activeSession == nil else { return }
        pressedSession = nil
        didEnd()
    }
}

/// 动效帧是不可变位图；直接提交图层，不用 NSImageCell 重新使视图失效。
private final class StatusItemFrameImageView: NSImageView {
    private var frameImage: NSImage?
    private var frameContents: CGImage?

    override var image: NSImage? {
        get { frameImage }
        set {
            guard frameImage !== newValue else { return }
            frameImage = newValue
            frameContents = (newValue?.representations.first as? NSBitmapImageRep)?.cgImage
            if frameContents == nil, let newValue {
                frameContents = newValue.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
            updateLayer()
            // 多屏菜单栏由系统复制，仍通知 AppKit 更新副本；单屏只提交背景图层。
            if NSScreen.screens.count > 1 { needsDisplay = true }
        }
    }

    override var wantsUpdateLayer: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        frameImage?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
    }

    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = frameContents
        layer?.contentsGravity = .resize
        CATransaction.commit()
    }
}

/// 内容嵌在系统按钮内：星点使用玻璃，其他光效保留原图；追踪层不接管点击。
private final class StatusItemGlassView: NSView {
    let usesGlass: Bool
    private let imageView: NSImageView
    private let backgroundImageView: NSImageView
    private let materialView: NSView
    private let layoutMotionView = NSView(frame: .zero)
    private let contentView = NSView(frame: .zero)
    private var lastScreenOriginX: CGFloat?
    private let hoverReflection = CAGradientLayer()
    private let reflectionMask = CAShapeLayer()
    private let hoverHighlight = CAGradientLayer()
    private let highlightMask = CAShapeLayer()
    private var imageSize = NSSize.zero
    private var laidOutFrame = NSRect.zero
    private var hoverTrackingArea: NSTrackingArea?
    private var hoverEnabled = false
    private var hoverShineEnabled = true
    private var isHovered = false
    private var position = CGPoint.zero
    private let pointerReach: CGFloat = 10
    private let borderPadding: CGFloat = 3
    private let maximumBorderStretch: CGFloat = 2.35
    private var borderFocus = CGPoint.zero
    private var borderStretch: CGFloat = 0
    private var restingBorder: CGPath?
    private var accessibilityObserver: NSObjectProtocol?
    private struct ParticleStrike {
        let point: CGPoint
        let direction: CGVector
        let strength: CGFloat
        let time: TimeInterval
    }
    private static let particleWakeDuration: TimeInterval = 0.46
    private var particleMotionEnabled = false
    private var particlePointer: (point: CGPoint, time: TimeInterval)?
    private var particleStrikes: [ParticleStrike] = []

    override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, usesGlass: true)
    }

    init(frame frameRect: NSRect, usesGlass: Bool) {
        self.usesGlass = usesGlass
        let text = NSImageView(frame: .zero)
        text.imageScaling = .scaleNone
        text.imageAlignment = .alignCenter
        text.setAccessibilityElement(false)
        imageView = text
        let background = StatusItemFrameImageView(frame: .zero)
        background.imageScaling = .scaleAxesIndependently
        background.setAccessibilityElement(false)
        backgroundImageView = background
        if usesGlass {
            if #available(macOS 26.0, *) {
                let glass = NSGlassEffectView(frame: .zero)
                glass.style = .clear
                glass.tintColor = nil
                materialView = glass
            } else {
                let frost = NSVisualEffectView(frame: .zero)
                frost.material = .menu
                frost.blendingMode = .behindWindow
                frost.state = .active
                frost.wantsLayer = true
                frost.layer?.masksToBounds = true
                materialView = frost
            }
        } else {
            materialView = background
        }
        super.init(frame: frameRect)
        setAccessibilityElement(false)
        wantsLayer = true
        layer?.masksToBounds = false
        contentView.setAccessibilityElement(false)
        contentView.wantsLayer = true
        contentView.layer?.masksToBounds = false
        layoutMotionView.wantsLayer = true
        layoutMotionView.layer?.masksToBounds = false
        layoutMotionView.setAccessibilityElement(false)
        addSubview(layoutMotionView)
        layoutMotionView.addSubview(contentView)
        contentView.addSubview(materialView)
        materialView.wantsLayer = true
        if usesGlass {
            backgroundImageView.wantsLayer = true
            contentView.addSubview(backgroundImageView)
        }
        imageView.wantsLayer = true
        contentView.addSubview(imageView)

        // 反光位于字形下方，边缘亮线独立描画；不使用悬浮阴影或放大。
        hoverReflection.type = .radial
        hoverReflection.locations = [0, 0.45, 1]
        hoverReflection.opacity = 0
        reflectionMask.fillColor = NSColor.white.cgColor
        hoverReflection.mask = reflectionMask
        if let textLayer = imageView.layer {
            contentView.layer?.insertSublayer(hoverReflection, below: textLayer)
        }
        hoverHighlight.type = .radial
        updateHoverColors()
        hoverHighlight.locations = [0, 0.45, 1]
        hoverHighlight.opacity = 0
        highlightMask.fillColor = NSColor.clear.cgColor
        highlightMask.strokeColor = NSColor.white.cgColor
        highlightMask.lineWidth = 0.8
        hoverHighlight.mask = highlightMask
        contentView.layer?.addSublayer(hoverHighlight)
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
                self?.refreshHover(animated: false, duration: 0)
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    self?.resetLayoutMotion()
                }
            }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            resetHover()
            lastScreenOriginX = nil
        } else {
            lastScreenOriginX = convertToScreenOriginX()
        }
        updateTrackingAreas()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    func setImage(_ image: NSImage, background: NSImage?) {
        if imageSize != image.size {
            imageSize = image.size
            needsLayout = true
        }
        // 文字层在两次数据刷新之间是同一张图，重复赋值会让 NSImageView 整个重绘一遍
        if imageView.image !== image { imageView.image = image }
        if backgroundImageView.image !== background { backgroundImageView.image = background }
    }

    private func updateHoverColors() {
        let tint = usesGlass ? NSColor(calibratedRed: 0.79, green: 0.92, blue: 1, alpha: 1) : .white
        hoverReflection.colors = [tint.withAlphaComponent(usesGlass ? 0.10 : 0.12).cgColor,
                                  tint.withAlphaComponent(usesGlass ? 0.025 : 0.035).cgColor,
                                  NSColor.clear.cgColor]
        let outline = NSColor(calibratedRed: 0.35, green: 0.66, blue: 0.75, alpha: 0.18).cgColor
        hoverHighlight.colors = hoverShineEnabled
            ? [tint.withAlphaComponent(usesGlass ? 0.65 : 0.80).cgColor,
               tint.withAlphaComponent(0.08).cgColor, NSColor.clear.cgColor]
            : [outline, outline, outline]
    }

    func setHoverShineEnabled(_ enabled: Bool) {
        guard hoverShineEnabled != enabled else { return }
        hoverShineEnabled = enabled
        hoverReflection.removeAllAnimations()
        hoverHighlight.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateHoverColors()
        CATransaction.commit()
        refreshHover(animated: false, duration: 0)
    }

    func setHoverEnabled(_ enabled: Bool) {
        guard hoverEnabled != enabled else { return }
        hoverEnabled = enabled
        if !enabled { resetHover() }
        layoutSubtreeIfNeeded()
        updateTrackingAreas()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard hoverEnabled, window != nil else {
            if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
            hoverTrackingArea = nil
            return
        }
        if hoverTrackingArea == nil {
            let area = NSTrackingArea(rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways,
                          .inVisibleRect, .enabledDuringMouseDrag], owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverTrackingArea = area
        }
        reconcilePointer(animated: true)
    }

    override func mouseEntered(with event: NSEvent) { samplePointer(event) }
    override func mouseMoved(with event: NSEvent) { samplePointer(event) }
    override func mouseExited(with event: NSEvent) {
        guard hoverEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)
        recordParticlePointer(at: point, time: CACurrentMediaTime())
        particlePointer = nil
        setHovered(false, point: point, animated: true)
    }

    private func samplePointer(_ event: NSEvent) {
        guard hoverEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)
        recordParticlePointer(at: point, time: CACurrentMediaTime())
        updatePointer(at: point, animated: true)
    }

    func setParticleMotionEnabled(_ enabled: Bool) {
        guard enabled != particleMotionEnabled else { return }
        particleMotionEnabled = enabled
        resetParticleMotion()
    }

    var hasParticleWake: Bool {
        guard particleMotionEnabled, let last = particleStrikes.last else { return false }
        return CACurrentMediaTime() - last.time < Self.particleWakeDuration
    }

    func particleWakes(at time: TimeInterval = CACurrentMediaTime()) -> [MenuBarImage.ParticleWake] {
        guard particleMotionEnabled, !particleStrikes.isEmpty else { return [] }
        particleStrikes.removeAll { time - $0.time >= Self.particleWakeDuration }
        return particleStrikes.map { strike in
            let progress = max(0, (time - strike.time) / Self.particleWakeDuration)
            let remaining = 1 - progress
            let envelope = sin(.pi * progress) * remaining * remaining
            let amplitude = strike.strength * 2.4 * sin(2 * .pi * progress) * envelope
            return MenuBarImage.ParticleWake(origin: strike.point, direction: strike.direction, amplitude: amplitude)
        }
    }

    private func recordParticlePointer(at point: CGPoint, time: TimeInterval) {
        guard particleMotionEnabled, hoverEnabled, laidOutFrame.width > 0 else { return }
        let nearby = laidOutFrame.insetBy(dx: -5, dy: -5).contains(point)
        guard let previous = particlePointer else {
            if nearby { particlePointer = (point, time) }
            return
        }
        let elapsed = time - previous.time
        let dx = point.x - previous.point.x
        let dy = point.y - previous.point.y
        let distance = hypot(dx, dy)
        if !nearby || elapsed > 0.10 {
            particlePointer = nearby ? (point, time) : nil
        }
        guard distance >= 1.8, nearby || laidOutFrame.contains(previous.point),
              time - (particleStrikes.last?.time ?? -.infinity) >= 0.065 else { return }
        let speed = distance / min(max(elapsed, 0.012), 0.10)
        guard speed >= 22 else { return }
        particlePointer = nearby ? (point, time) : nil
        let origin = CGPoint(x: point.x - dx * 0.25 - laidOutFrame.minX,
                             y: point.y - dy * 0.25 - laidOutFrame.minY)
        let direction = CGVector(dx: -dx / distance, dy: -dy / distance)
        let strength = min(7.5, 1 + speed * 0.008)
        particleStrikes.removeAll { time - $0.time >= Self.particleWakeDuration }
        particleStrikes.append(ParticleStrike(point: origin, direction: direction, strength: strength, time: time))
    }

    private func resetParticleMotion() {
        particlePointer = nil
        particleStrikes.removeAll(keepingCapacity: true)
    }

    private func reconcilePointer(animated: Bool) {
        guard hoverEnabled, let window else { resetHover(); return }
        updatePointer(at: convert(window.mouseLocationOutsideOfEventStream, from: nil), animated: animated)
    }

    /// AppKit 只在状态项内发送追踪事件，外沿复用现有背景帧来读取指针。
    func updatePointerProximity() {
        guard hoverEnabled, !isHovered, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let window, window.isVisible else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let nearby = laidOutFrame.insetBy(dx: -pointerReach, dy: -pointerReach).contains(point)
        guard nearby || borderStretch > 0 else { return }
        updatePointer(at: point, animated: true)
    }

    private func updatePointer(at point: NSPoint, animated: Bool) {
        let local = CGPoint(x: point.x - laidOutFrame.minX, y: point.y - laidOutFrame.minY)
        let insideCapsule = visibleRect.contains(point) && reflectionMask.path?.contains(local) == true
        setHovered(insideCapsule, point: point, animated: animated)
    }

    private func setHovered(_ hovered: Bool, point: NSPoint, animated: Bool) {
        let previousHover = isHovered
        let previousPosition = position
        let previousFocus = borderFocus
        let previousStretch = borderStretch
        isHovered = hovered
        borderFocus = .zero
        borderStretch = 0
        if laidOutFrame.width > 0, laidOutFrame.height > 0 {
            // 找到胶囊轮廓上最靠近指针的点。
            let radius = min(laidOutFrame.width, laidOutFrame.height) / 2
            let axis = CGPoint(x: min(max(point.x, laidOutFrame.minX + radius), laidOutFrame.maxX - radius),
                               y: min(max(point.y, laidOutFrame.minY + radius), laidOutFrame.maxY - radius))
            let dx = point.x - axis.x
            let dy = point.y - axis.y
            let distance = hypot(dx, dy)
            let reach = hovered ? min(pointerReach, radius) : pointerReach
            if distance > 0, abs(distance - radius) < reach {
                // 从内侧中心移向任意一边时，拉伸也从零开始，越过中心线不会翻跳。
                let proximity = 1 - abs(distance - radius) / reach
                borderStretch = maximumBorderStretch * proximity * proximity * (3 - 2 * proximity)
                borderFocus = CGPoint(x: axis.x - laidOutFrame.minX + dx * radius / distance + borderPadding,
                                      y: axis.y - laidOutFrame.minY + dy * radius / distance + borderPadding)
            }
        }
        if hovered || borderStretch > 0 {
            // 反光与边缘共用胶囊的布局坐标。
            position = CGPoint(
                x: min(max((point.x - laidOutFrame.minX) / laidOutFrame.width, 0), 1) * 2 - 1,
                y: min(max((point.y - laidOutFrame.minY) / laidOutFrame.height, 0), 1) * 2 - 1)
        } else {
            position = .zero
        }
        if animated, previousHover == hovered, previousPosition == position,
           previousFocus == borderFocus, previousStretch == borderStretch { return }
        let duration = hovered ? (previousHover ? 0.12 : 0.18) : (borderStretch > 0 ? 0.12 : 0.24)
        refreshHover(animated: animated, duration: duration)
    }

    private func convertToScreenOriginX() -> CGFloat? {
        window?.convertToScreen(convert(bounds, to: nil)).minX
    }

    func syncScreenPosition() {
        guard let origin = convertToScreenOriginX() else { lastScreenOriginX = nil; return }
        let previous = lastScreenOriginX
        lastScreenOriginX = origin
        guard let previous, abs(previous - origin) > 0.5, hoverEnabled,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let layer = layoutMotionView.layer else { return }
        var from = layer.presentation()?.transform ?? layer.transform
        from.m41 += previous - origin
        animateLayoutMotion(from: from)
    }

    private func animateLayoutMotion(from: CATransform3D) {
        guard let layer = layoutMotionView.layer else { return }
        layer.removeAnimation(forKey: "layout.motion")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
        guard hoverEnabled, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = NSValue(caTransform3D: from)
        animation.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        animation.duration = 0.14
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(animation, forKey: "layout.motion")
    }

    private func resetLayoutMotion() {
        let geometryLayers: [CALayer?] = [layoutMotionView.layer, materialView.layer, backgroundImageView.layer, imageView.layer,
                                        contentView.layer, hoverReflection, reflectionMask,
                                        hoverHighlight, highlightMask]
        for layer in geometryLayers {
            for key in layer?.animationKeys() ?? [] where key.hasPrefix("layout.") {
                layer?.removeAnimation(forKey: key)
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutMotionView.layer?.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    private func resetHover() {
        resetLayoutMotion()
        resetParticleMotion()
        isHovered = false
        position = .zero
        borderFocus = .zero
        borderStretch = 0
        hoverReflection.removeAllAnimations()
        hoverHighlight.removeAllAnimations()
        refreshHover(animated: false, duration: 0)
    }

    private func refreshHover(animated: Bool, duration: CFTimeInterval) {
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let active = hoverEnabled && isHovered
        let pointer = reduced ? CGPoint.zero : position
        let animates = animated && !reduced
        let center = CGPoint(x: 0.5 + pointer.x * 0.5, y: 0.5 + pointer.y * 0.5)
        let stretches = hoverEnabled && !reduced && borderStretch > 0
        let border = stretches ? borderPath(in: highlightMask.bounds, focus: borderFocus, stretch: borderStretch) : restingBorder
        if let border { animate(highlightMask, keyPath: "path", to: border, animated: animates, duration: duration) }
        for highlight in [hoverReflection, hoverHighlight] {
            let isBorder = highlight === hoverHighlight
            var highlightCenter = center
            var highlightRadius = CGPoint(x: 0.28, y: 1)
            if isBorder, !reduced, highlight.bounds.width > 0, highlight.bounds.height > 0 {
                // 进出时保持同一个光斑宽度，亮边连续跟随指针。
                highlightCenter = CGPoint(x: (center.x * laidOutFrame.width + borderPadding) / highlight.bounds.width,
                                          y: (center.y * laidOutFrame.height + borderPadding) / highlight.bounds.height)
                highlightRadius = CGPoint(x: 30 / highlight.bounds.width, y: 16 / highlight.bounds.height)
            }
            let showsHighlight = isBorder || hoverShineEnabled
            let stretchOpacity = isBorder && stretches ? 0.85 * borderStretch / maximumBorderStretch : 0
            let opacity: CGFloat = active && showsHighlight ? 1 : stretchOpacity
            animate(highlight, keyPath: "startPoint", to: NSValue(point: highlightCenter),
                    animated: animates, duration: duration)
            animate(highlight, keyPath: "endPoint",
                    to: NSValue(point: CGPoint(x: highlightCenter.x + highlightRadius.x, y: highlightCenter.y + highlightRadius.y)),
                    animated: animates, duration: duration)
            animate(highlight, keyPath: "opacity", to: NSNumber(value: Double(opacity)),
                    animated: animates, duration: duration)
        }
    }

    // 两种轮廓使用同样的路径点，Core Animation 可以插值边缘形状。
    private func borderPath(in bounds: CGRect, focus: CGPoint = .zero, stretch: CGFloat = 0) -> CGPath {
        let rect = bounds.insetBy(dx: borderPadding + 0.4, dy: borderPadding + 0.4)
        let radius = min(rect.width, rect.height) / 2
        guard radius > 0 else { return CGMutablePath() }
        let centers = [CGPoint(x: rect.maxX - radius, y: rect.minY + radius),
                       CGPoint(x: rect.maxX - radius, y: rect.maxY - radius),
                       CGPoint(x: rect.minX + radius, y: rect.maxY - radius),
                       CGPoint(x: rect.minX + radius, y: rect.minY + radius)]
        let path = CGMutablePath()
        let normalX = focus.x - min(max(focus.x, rect.minX + radius), rect.maxX - radius)
        let normalY = focus.y - min(max(focus.y, rect.minY + radius), rect.maxY - radius)
        let normalLength = max(1, hypot(normalX, normalY))
        func add(_ point: CGPoint, normal: CGPoint) {
            var vertex = point
            if stretch > 0 {
                let distance = hypot(point.x - focus.x, point.y - focus.y) / 24
                let weight = max(0, 1 - distance * distance)
                let alignment = max(0, (normal.x * normalX + normal.y * normalY) / normalLength)
                let offset = stretch * weight * weight * alignment
                vertex = CGPoint(x: point.x + normal.x * offset, y: point.y + normal.y * offset)
            }
            if path.isEmpty { path.move(to: vertex) } else { path.addLine(to: vertex) }
        }
        let arcSteps = 12
        for index in centers.indices {
            let startAngle = CGFloat(index - 1) * .pi / 2
            let endAngle = startAngle + .pi / 2
            let center = centers[index]
            for step in 0...arcSteps {
                let angle = startAngle + (endAngle - startAngle) * CGFloat(step) / CGFloat(arcSteps)
                let normal = CGPoint(x: cos(angle), y: sin(angle))
                add(CGPoint(x: center.x + normal.x * radius, y: center.y + normal.y * radius), normal: normal)
            }
            let next = centers[(index + 1) % centers.count]
            let normal = CGPoint(x: cos(endAngle), y: sin(endAngle))
            let lineSteps = index.isMultiple(of: 2) ? 12 : 112
            for step in 1..<lineSteps {
                let fraction = CGFloat(step) / CGFloat(lineSteps)
                add(CGPoint(x: center.x + (next.x - center.x) * fraction + normal.x * radius,
                            y: center.y + (next.y - center.y) * fraction + normal.y * radius), normal: normal)
            }
        }
        path.closeSubpath()
        return path
    }

    /// 从当前显示值过渡到模型值；Core Animation 自行合成帧，不增加重画计时器。
    private func animate(_ layer: CALayer, keyPath: String, to value: Any,
                         animated: Bool, duration: CFTimeInterval) {
        if animated, let current = layer.value(forKeyPath: keyPath) as? NSObject, current.isEqual(value) { return }
        let from = layer.presentation()?.value(forKeyPath: keyPath) ?? layer.value(forKeyPath: keyPath)
        let animationKey = "pointer.\(keyPath)"
        layer.removeAnimation(forKey: animationKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(value, forKeyPath: keyPath)
        CATransaction.commit()
        if animated {
            let animation: CABasicAnimation
            if keyPath == "path" {
                // 轮廓在到位时多走一点再收住，文字和玻璃主体保持水平。
                let spring = CASpringAnimation(keyPath: keyPath)
                spring.mass = 1
                spring.stiffness = 670
                spring.damping = 29
                spring.duration = spring.settlingDuration
                animation = spring
            } else {
                animation = CABasicAnimation(keyPath: keyPath)
                animation.duration = duration
                animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            }
            animation.fromValue = from
            animation.toValue = value
            layer.add(animation, forKey: animationKey)
        }
    }

    private func updateBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        hoverReflection.contentsScale = scale
        reflectionMask.contentsScale = scale
        hoverHighlight.contentsScale = scale
        highlightMask.contentsScale = scale
    }

    private func animateGeometry(_ layer: CALayer?, keyPath: String, from: Any?, to: Any?) {
        guard let layer else { return }
        let key = "layout.\(keyPath)"
        layer.removeAnimation(forKey: key)
        guard hoverEnabled, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let from, let to else { return }
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = 0.14
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(animation, forKey: key)
    }

    override func layout() {
        super.layout()
        updateBackingScale()
        let width = min(imageSize.width, bounds.width)
        let height = min(imageSize.height, bounds.height)
        let frame = NSRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2,
                           width: width, height: height)
        guard laidOutFrame != frame || imageView.frame.size != imageSize else { return }
        let previousFrame = laidOutFrame
        let sourceMotion = layoutMotionView.layer?.presentation() ?? layoutMotionView.layer
        let sourceContent = contentView.layer?.presentation() ?? contentView.layer
        let motion = sourceMotion?.transform ?? CATransform3DIdentity
        let oldBounds = sourceMotion?.bounds ?? layoutMotionView.bounds
        let oldAnchor = oldBounds.minX + oldBounds.width * (sourceMotion?.anchorPoint.x ?? 0.5)
        let oldPosition = sourceMotion?.position.x ?? layoutMotionView.frame.midX
        let oldContentCenter = sourceContent?.position.x ?? previousFrame.midX
        let displayedCenter = oldPosition + oldContentCenter - oldAnchor + motion.m41
        let oldWidth = materialView.layer?.presentation()?.bounds.width ?? materialView.bounds.width
        // 悬浮只移除自己的键，反光和边缘拥有独立布局过渡。
        let pointerLayers = [hoverReflection, hoverHighlight, highlightMask]
        for layer in pointerLayers {
            for key in layer.animationKeys() ?? [] where key.hasPrefix("pointer.") {
                layer.removeAnimation(forKey: key)
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutMotionView.frame = bounds
        contentView.frame = frame
        materialView.frame = contentView.bounds
        if usesGlass { backgroundImageView.frame = contentView.bounds }
        if #available(macOS 26.0, *), let glass = materialView as? NSGlassEffectView {
            glass.cornerRadius = height / 2
        } else if usesGlass {
            materialView.layer?.cornerRadius = height / 2
        }
        // 字面用固有尺寸，只居中和平移；系统可裁切，但不把数字挤窄。
        imageView.frame = NSRect(x: (width - imageSize.width) / 2, y: (height - imageSize.height) / 2,
                                 width: imageSize.width, height: imageSize.height)
        hoverReflection.frame = contentView.bounds
        reflectionMask.frame = contentView.bounds
        hoverHighlight.frame = contentView.bounds.insetBy(dx: -borderPadding, dy: -borderPadding)
        highlightMask.frame = hoverHighlight.bounds
        if width > 0.8, height > 0.8 {
            reflectionMask.path = CGPath(roundedRect: contentView.bounds,
                                         cornerWidth: height / 2, cornerHeight: height / 2, transform: nil)
            restingBorder = borderPath(in: highlightMask.bounds)
            highlightMask.path = restingBorder
        } else {
            reflectionMask.path = nil
            restingBorder = nil
            highlightMask.path = nil
        }
        laidOutFrame = frame
        CATransaction.commit()
        if previousFrame.width > 0, oldWidth > 0.8, width > 0.8, height > 0.8,
           let motionLayer = layoutMotionView.layer {
            let anchor = motionLayer.bounds.minX + motionLayer.bounds.width * motionLayer.anchorPoint.x
            var from = CATransform3DIdentity
            from.m41 = displayedCenter - motionLayer.position.x - (frame.midX - anchor)
            animateLayoutMotion(from: from)
            let oldRect = NSRect(x: 0, y: 0, width: oldWidth, height: height)
            animateGeometry(materialView.layer, keyPath: "bounds", from: NSValue(rect: oldRect),
                            to: materialView.layer.map { NSValue(rect: $0.bounds) })
            if usesGlass {
                animateGeometry(backgroundImageView.layer, keyPath: "bounds", from: NSValue(rect: oldRect),
                                to: backgroundImageView.layer.map { NSValue(rect: $0.bounds) })
                animateGeometry(backgroundImageView.layer, keyPath: "position",
                                from: NSValue(point: NSPoint(x: oldWidth / 2, y: height / 2)),
                                to: backgroundImageView.layer.map { NSValue(point: $0.position) })
            }
            let oldHighlightRect = NSRect(x: 0, y: 0, width: oldWidth + 2 * borderPadding, height: height + 2 * borderPadding)
            animateGeometry(hoverHighlight, keyPath: "bounds", from: NSValue(rect: oldHighlightRect),
                            to: NSValue(rect: hoverHighlight.bounds))
            animateGeometry(highlightMask, keyPath: "bounds", from: NSValue(rect: oldHighlightRect),
                            to: NSValue(rect: highlightMask.bounds))
            animateGeometry(highlightMask, keyPath: "position",
                            from: NSValue(point: NSPoint(x: oldHighlightRect.midX, y: oldHighlightRect.midY)),
                            to: NSValue(point: highlightMask.position))
            let oldBorder = borderPath(in: oldHighlightRect)
            animateGeometry(highlightMask, keyPath: "path", from: oldBorder, to: highlightMask.path)
            animateGeometry(hoverReflection, keyPath: "bounds", from: NSValue(rect: oldRect),
                            to: NSValue(rect: hoverReflection.bounds))
            animateGeometry(reflectionMask, keyPath: "bounds", from: NSValue(rect: oldRect),
                            to: NSValue(rect: reflectionMask.bounds))
            animateGeometry(reflectionMask, keyPath: "position",
                            from: NSValue(point: NSPoint(x: oldWidth / 2, y: height / 2)),
                            to: NSValue(point: reflectionMask.position))
            let oldReflection = CGPath(roundedRect: oldRect, cornerWidth: height / 2,
                                       cornerHeight: height / 2, transform: nil)
            animateGeometry(reflectionMask, keyPath: "path", from: oldReflection, to: reflectionMask.path)
        }
        reconcilePointer(animated: false)
    }
}
