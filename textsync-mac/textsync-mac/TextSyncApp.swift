//
//  TextSyncApp.swift
//  TextSync
//
//  Created by hiauhong lau on 2026/3/22.
//

import SwiftUI
import AppKit
import Carbon
import Combine
import ApplicationServices
import ServiceManagement
import os

/// 同一时刻只允许跑一个实例。
///
/// 同一份代码在这台机器上可能有好几个副本（`/Applications` 里那个是开机自启拉起的，
/// Xcode Run 出来的是 DerivedData 里那个），它们的 **bundle id 一样**。两个一起跑就是
/// 两个状态栏图标、两个抢 8765 端口的监听，手机一连上还会各往焦点窗口塞一遍字。
///
/// 两道闸：
///  1. `flock` 抢沙盒容器里的锁文件。**进程一死锁自动释放**，不会留死锁；抢不到就说明
///     已经有实例在跑。用 flock 而不是「查一下有没有同名进程」，是为了躲开两个实例
///     同时启动的那个毫秒级窗口 —— 那个窗口里两边都会觉得自己是第一个。
///  2. 找那个实例，请它把主窗口开出来，然后自己退出。走 `openApplication` 而不是直接
///     `activate`：已运行的实例会因此收到 reopen 事件（见 `AppDelegate` 里那个回调），
///     而它的窗口可能早就被关掉了，需要重开一扇。退得早，状态栏图标都来不及建。
///
/// 锁放在容器里而不是 `/tmp`：沙盒容器按 bundle id 共享，几个副本看到的是同一个文件；
/// `/tmp` 也在本轮实测里被系统清理过（隔天就没了）。
enum SingleInstance {

    /// 锁 fd 要一直开着 —— 关掉就等于放锁。进程退出时内核自动释放。
    private static var lockFD: Int32 = -1
    private static let logger = Logger(subsystem: "com.hiauhong.textsync", category: "SingleInstance")

    static func yieldIfAnotherIsRunning() {
        guard let url = lockFileURL() else { return }

        let fd = open(url.path, O_CREAT | O_RDWR, 0o644)
        if fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 {
            lockFD = fd
            // 把 pid 写进去，排查时能直接看出「锁是谁拿着的」
            let pid = "\(ProcessInfo.processInfo.processIdentifier)\n"
            _ = pid.withCString { ftruncate(fd, 0); return write(fd, $0, strlen($0)) }
            logger.log("单实例：本进程抢到锁 \(url.path, privacy: .public)")
            return
        }
        if fd >= 0 { close(fd) }
        logger.log("单实例：已有实例在跑，本进程退出")
        handOffAndExit()
    }

    private static func lockFileURL() -> URL? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory,
                                                         in: .userDomainMask,
                                                         appropriateFor: nil, create: true) else { return nil }
        let dir = support.appendingPathComponent("TextSync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("single-instance.lock")
    }

    private static func handOffAndExit() {
        let me = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != me && !$0.isTerminated }

        if let other = others.first, let url = other.bundleURL {
            logger.log("单实例：把前台让给 \(url.path, privacy: .public)")
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in exit(0) }
            // 回调不保证回得来（实例可能在别的 Space、也可能没响应），兜个底
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(0) }
        } else {
            // 锁被人拿着却找不到那个进程（极罕见）。宁可什么都不做，也别起第二个。
            exit(0)
        }
    }
}

/// 这次启动是不是「登录项」拉起来的。
///
/// `SMAppService.mainApp` 不会给登录项传命令行参数，唯一的信号是启动时 AppKit 正在派发的
/// 那条 Apple Event：登录项拉起的 `kAEOpenApplication` 事件带
/// `keyAEPropData = keyAELaunchedAsLogInItem`，手动双击 / `open` 的没有。
///
/// **必须在这个事件还在派发时读**（`applicationDidFinishLaunching` 里）：之后再取
/// `currentAppleEvent` 要么是 nil、要么是别的交互事件，就判不出来了。
/// `--background` 是给脚本和调试用的显式等价开关（Windows 端的登录项命令也用这个名字）。
enum LaunchContext {
    static func isLoginItemLaunch() -> Bool {
        if ProcessInfo.processInfo.arguments.contains("--background") {
            return true
        }

        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEOpenApplication) else {
            return false
        }

        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
            == OSType(keyAELaunchedAsLogInItem)
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    /// 防止「清理菜单」这件事自己把自己再触发一遍
    private var pruneScheduled = false

    private let logger = Logger(subsystem: "com.hiauhong.textsync", category: "AppLaunch")


    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    /// 有人第二次启动本应用时（见 `SingleInstance`），它会把我们叫到前台，AppKit 随之发 reopen。
    /// 这时候要把主窗口开出来 —— 它可能早就被关掉了，`showMainWindow()` 会负责重开一扇。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        TextSyncServer.current?.showMainWindow()
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 菜单栏 app 走 Sparkle 标准流程：后台按 SUEnableAutomaticChecks 定时查，
        // 查到后弹窗让用户确认安装。
        UpdateService.shared.start()
        removeUnusedMenus()

        // 登录项拉起时不要显示主窗口，只留菜单栏图标。
        // 这个判断必须在这里做：登录项的启动 Apple Event 只在启动回调的派发过程中取得到。
        let launchedAsLoginItem = LaunchContext.isLoginItemLaunch()
        logger.log("启动方式：\(launchedAsLoginItem ? "登录项（不显示主窗口）" : "普通启动", privacy: .public)")
        if launchedAsLoginItem {
            hideMainWindowForLoginLaunch()
        }

        // 只盯「主菜单加了新项」这一件事，不要盯 didBecomeKey / didBecomeActive。
        // AppKit 会在第一扇窗口显示后把「窗口/显示/帮助」补回来，加项时清一次就够。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(menuBarNeedsPruning),
            name: NSMenu.didAddItemNotification,
            object: nil
        )

        // 兜底再清一次（有些项是窗口出现后才补的）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.removeUnusedMenus()
            AppAppearance.apply()
            self?.resyncWindowLayoutAfterLaunch()
        }
    }

    /// 登录项拉起时关掉主窗口，只留菜单栏图标。
    ///
    /// 用 `close` 而不是 `orderOut`：SwiftUI 的 WindowGroup 对「隐藏的窗口」和
    /// 「关掉的窗口」反应不一样 —— 隐藏着的窗口在收到 reopen（用户再双击一次 App）时，
    /// SwiftUI 会另开一扇新的，而 `showMainWindow()` 又把旧的叫出来，结果两扇主窗口并排。
    /// 关掉以后就回到本 App 早就验证过的「窗口被用户关掉」状态：点菜单栏图标 / 再启动一次，
    /// 走 `MainWindowOpener.open`（ContentView.onAppear 已注册）重开一扇，不会重复。
    ///
    /// SwiftUI 把首窗摆上来的时机可能排在启动回调之后，所以同步关一次、
    /// 下一轮 runloop 再关一次兜底。窗口从没真正显示过（实测 10ms 轮询没抓到），不会闪。
    private func hideMainWindowForLoginLaunch() {
        closeNormalWindowsAtLaunch()
        DispatchQueue.main.async { [weak self] in
            self?.closeNormalWindowsAtLaunch()
        }
    }

    private func closeNormalWindowsAtLaunch() {
        let windows = NSApp.windows.filter { !($0 is NSPanel) && $0.level == .normal }
        guard !windows.isEmpty else { return }
        for window in windows {
            window.close()
        }
        logger.log("登录项启动：关闭主窗口 \(windows.count) 扇；MainWindowOpener 已注册=\(MainWindowOpener.open != nil)")
    }

    /// ⚠️ 这里**必须**推到下一轮 runloop，不能在通知回调里同步改主菜单。
    ///
    /// `NSMenu.didAddItemNotification` 会在 AppKit **正在激活 App / 窗口正要变 key**
    /// 的过程中触发；此刻同步 `removeItem` 会引发菜单栏重建，反过来打断激活流程 ——
    /// 实测后果是**窗口永远拿不到 key**，于是所有按钮点击都被当成「激活点击」吃掉，
    /// 连左上角关闭按钮都要点两下。2026-09-13 排查了很久的「所有按钮点击没反应」就是它。
    @objc private func menuBarNeedsPruning() {
        guard !pruneScheduled else { return }
        pruneScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pruneScheduled = false
            self.removeUnusedMenus()
        }
    }

    /// 窗口刚出现时 SwiftUI 会先按一套多出约 141pt 上边距的布局摆一遍再收回来。
    /// settle 完之后强制整窗重排一次，让「画出来的」和「命中测试用的」落到同一套坐标。
    /// 故意位移 1pt：`setFrame` 传相同 frame 通常直接 return，不会触发重排。
    /// 从菜单栏里摘掉对本应用没有意义的顶级菜单：「显示」「窗口」「帮助」。
    ///
    /// 判断不只看标题（标题跟着系统语言变）：先按 AppKit 给的「窗口菜单」引用比对，
    /// 再按内容认（全屏幕 / 工具栏 / 边栏开关），最后才退回标题集合。
    /// **不**用「空菜单就删」这条通用规则 —— AppKit 可能先建菜单再填内容，
    /// 那样会在「编辑」菜单还没填好时把它误删，剪贴板就废了。
    private func removeUnusedMenus() {
        guard let mainMenu = NSApp.mainMenu else { return }

        let unwantedTitles: Set<String> = [
            "View", "显示", "檢視", "视图",
            "Window", "窗口", "視窗", "窗体",
            "Help", "帮助", "輔助說明", "說明",
        ]

        for item in mainMenu.items {
            guard let submenu = item.submenu else { continue }

            let isWindowsMenu = NSApp.windowsMenu.map { submenu === $0 } ?? false
            let looksLikeViewMenu = submenu.items.contains { entry in
                guard let action = entry.action else { return false }
                let name = NSStringFromSelector(action)
                return name == "toggleFullScreen:"
                    || name.contains("toggleToolbarShown")
                    || name.contains("toggleSidebar")
            }

            if isWindowsMenu || looksLikeViewMenu || unwantedTitles.contains(item.title) {
                mainMenu.removeItem(item)
            }
        }
    }

    private func resyncWindowLayoutAfterLaunch() {
        for window in NSApp.windows where !(window is NSPanel) {
            var frame = window.frame
            frame.origin.y -= 1
            window.setFrame(frame, display: true)
            frame.origin.y += 1
            window.setFrame(frame, display: true)
            window.contentView?.needsLayout = true
            window.displayIfNeeded()
        }
    }
}

@main
struct TextSyncApp: App {
    @StateObject private var server = TextSyncServer()
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    init() {
        // 第一件事：确认没有别的实例在跑（见 `SingleInstance`）。
        // 放在 App.init 里是为了**赶在 `TextSyncServer()` 之前** —— 那个 init 会建状态栏图标、
        // 抢 8765 端口；而 @StateObject 的值是在第一次读 body 时才构造的，比这里晚。
        SingleInstance.yieldIfAnotherIsRunning()
    }

    var body: some Scene {
        // 带 id 是为了能在窗口被关掉之后用 openWindow(id:) 重新开一扇
        WindowGroup(id: "main") {
            ContentView(server: server)
                .frame(minWidth: 420, minHeight: 700)
            // 外观（`.preferredColorScheme`）挂在 MainInterfaceView 上，
            // 它要同时看设置值和系统明暗，见 `AppAppearance` 那段注释。
        }
        .windowStyle(.hiddenTitleBar)
        // 窗口默认开成竖窗。**必须显式写**：不写的话 SwiftUI 用内容的 ideal 尺寸开窗，
        // 而这个界面横向全是弹性的（6 处 `maxWidth: .infinity` + 5 处 `Spacer`），
        // 实测会开成 900×732 的横窗（2026-09-14 实测：干净状态、macOS 26.2）。
        //
        // ⚠️ 改这个值**对已经跑过本应用的机器不生效**：SwiftUI 会把窗口 frame 持久化到
        // 容器偏好里（`~/Library/Containers/com.hiauhong.textsync/Data/Library/Preferences/`），
        // 启动时**已存的 frame 优先于 `.defaultSize`**。要么让用户手动拖一次窗口尺寸，
        // 要么删掉那个容器偏好文件。
        .defaultSize(width: 460, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) { }
        }
    }
}

struct ContentView: View {
    @ObservedObject var server: TextSyncServer
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MainInterfaceView(server: server)
            .onAppear {
                // 把 openWindow 存给 AppKit 那边：窗口关掉之后状态栏图标靠它把窗口重开
                MainWindowOpener.open = { openWindow(id: "main") }
            }
        // ⚠️ 屏幕底部的实时文字悬浮条**不挂在这里**，见 `FloatingOverlayController`。
        // 以前它是在这个视图的 `.onAppear` / `.onChange` 里建和显隐的，而本 app 平时是
        // 「菜单栏常驻、主窗口关着」—— 窗口一关（或本次启动压根没开窗，登录项拉起时
        // 很常见），手机照样发 draft、字照样上屏，底部这条却永远不出现；
        // 重开窗口还会再建一条，两条叠着。
    }
}

/// 屏幕底部的实时文字悬浮条（一块 `NSPanel` + 里面居下的玻璃胶囊）。
///
/// **必须由 app 级对象持有**（2026-10-02 改）：`TextSyncServer` 在它的 `init` 里
/// `attach(to:)`，于是这个面板的生命周期跟着 server 走，跟主窗口开不开完全无关。
/// 之前的实现挂在 `ContentView` 上，一旦主窗口被关掉，SwiftUI 就不再更新那棵视图树，
/// 面板既不建也不显 —— 表现就是「手机在听写、电脑有字上屏，但屏幕底部什么都不显示」。
@MainActor
final class FloatingOverlayController {

    static let shared = FloatingOverlayController()

    private var panel: NSPanel?
    private var cancellable: AnyCancellable?

    /// 上一次的实时文字是不是空的。只在「空 → 非空」时重新选屏。
    private var lastTextWasEmpty = true

    /// 当前胶囊量出来的高度（含内边距）。面板高度跟着它长，文字再多也不截断。
    private var capsuleHeight: CGFloat = 0

    /// 胶囊现在贴在哪块屏上。多屏时用来把窗口长在正确的位置。
    private var currentScreen: NSScreen?

    /// 已经排队了一次改窗口高度，避免一次布局里排好几条。
    private var resizeScheduled = false

    private init() {}

    /// 挂到 server 上。幂等：重复调只保留第一条订阅。
    func attach(to server: TextSyncServer) {
        guard cancellable == nil else { return }
        cancellable = server.$realTimeText.sink { [weak self] text in
            self?.apply(text: text, server: server)
        }
    }

    private func apply(text: String, server: TextSyncServer) {
        let shouldShow = !text.isEmpty

        // **推到下一轮 runloop 再动窗口**，两个原因：
        //  1. `@Published` 是在 willSet 里发值的，此刻 `server.realTimeText` 还是旧值，
        //     胶囊里的文字要等一轮才读得到新的；
        //  2. `orderFrontRegardless()` / `setFrame(_:display:)` 都会强制窗口重新布局，
        //     要是正好撞在别的视图布局过程里，AppKit 会报
        //     "It's not legal to call -layoutSubtreeIfNeeded on a view which is already being laid out."
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            if shouldShow {
                let panel = self.makePanelIfNeeded(server: server)
                // 只在「一段新的语音开始」时重新选屏（空 → 非空）。
                // 胶囊已经在显示时不要中途跳屏，否则用户正在读的字会跑走。
                if self.lastTextWasEmpty {
                    self.currentScreen = FocusedScreen.current()
                }
                self.layout(panel)
                panel.orderFrontRegardless()
            } else {
                // 没内容时不要常驻在屏幕底部。即使 `ignoresMouseEvents = true`，
                // 高层级透明窗口仍会让窗口层级排查变复杂，必要时还可能影响点击落点。
                self.panel?.orderOut(nil)
            }

            self.lastTextWasEmpty = !shouldShow
        }
    }

    /// 面板按需创建：一段语音都没有的时候，没必要在屏幕上多挂一个透明高层级窗口。
    private func makePanelIfNeeded(server: TextSyncServer) -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1920, height: FloatingOverlayMetrics.initialPanelHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(
            rootView: FloatingOverlay(server: server) { [weak self] height in
                self?.capsuleHeightChanged(height)
            }
        )
        panel.appearance = AppAppearance.nsAppearance(for: AppAppearance.stored)
        self.panel = panel

        // 建出来就先摆到当前那块屏，免得第一次显示时还停在初始 frame 上闪一下
        currentScreen = FocusedScreen.current()
        layout(panel)
        return panel
    }

    /// 胶囊量出来的高度变了。窗口得跟着长/缩，否则多出来的行会被窗口边缘裁掉。
    private func capsuleHeightChanged(_ height: CGFloat) {
        guard height > 0 else { return }
        // 高度没变（或只差零点几像素）就不折腾窗口。
        guard abs(height - capsuleHeight) > 0.5 else { return }
        capsuleHeight = height

        // 这个回调发生在 SwiftUI 的布局过程中。在这里同步 `setFrame` 会让 hosting view
        // 重新布局，正好撞进「正在布局」的状态；推到下一轮 runloop 再改窗口。
        guard !resizeScheduled else { return }
        resizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.resizeScheduled = false
            guard let panel = self.panel else { return }
            self.layout(panel)
        }
    }

    /// 把悬浮胶囊摆到「输入框当前所在那块屏幕」的底部，并让高度正好装下胶囊。
    ///
    /// 宽度仍是整屏宽（胶囊靠 `padding(.horizontal, screenMargin)` 收窄）；
    /// 高度 = 胶囊高度 + 底部留白 + 投影余量，**向上长、底边钉在屏幕底边**。
    /// 这样文字再多也只是胶囊变高，不会在窗口边缘被裁掉或收成省略号。
    /// 只有长到超过整屏（天文长度）时才封顶，避免窗口顶出屏幕。
    private func layout(_ panel: NSPanel) {
        guard let screen = currentScreen else { return }

        let needed = capsuleHeight
            + FloatingOverlayMetrics.bottomInset
            + FloatingOverlayMetrics.shadowSlack
        let height = min(
            max(needed, FloatingOverlayMetrics.initialPanelHeight),
            screen.frame.height
        )

        let target = NSRect(
            x: screen.frame.minX,
            y: screen.frame.minY,
            width: screen.frame.width,
            height: height
        )
        guard panel.frame != target else { return }
        panel.setFrame(target, display: true)
    }
}

/// 判断「用户此刻在往哪块屏幕上的输入框打字」。
enum FocusedScreen {

    static func current() -> NSScreen? {
        if let elementRect = focusedElementAXRect() {
            if let screen = screen(containing: cocoaRect(fromAXRect: elementRect)) {
                return screen
            }
        }

        // 拿不到辅助功能权限时退化成「鼠标在哪块屏」——
        // 人一般看着自己正在输入的那块屏。
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return screen
        }

        return NSScreen.main ?? NSScreen.screens.first
    }

    /// 焦点元素在辅助功能坐标系里的矩形；取不到就返回 nil。
    private static func focusedElementAXRect() -> CGRect? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef else { return nil }
        let element = unsafeBitCast(focusedRef, to: AXUIElement.self)

        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionRef, let sizeRef,
              CFGetTypeID(positionRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(positionRef, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeBitCast(sizeRef, to: AXValue.self), .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }

        return CGRect(origin: origin, size: size)
    }

    /// 辅助功能坐标是「主屏顶边为 y=0、向下为正」，NSScreen 是「左下角为原点、向上为正」，
    /// 必须在垂直方向翻转一次，否则会选到完全错误的屏幕。
    private static func cocoaRect(fromAXRect rect: CGRect) -> CGRect {
        guard let primary = NSScreen.screens.first else { return rect }
        return CGRect(
            x: rect.minX,
            y: primary.frame.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// 元素中心落在哪块屏上；跨屏或被裁切时取交集面积最大的那块。
    private static func screen(containing rect: CGRect) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return screen
        }

        return NSScreen.screens
            .compactMap { screen -> (screen: NSScreen, area: CGFloat)? in
                let overlap = screen.frame.intersection(rect)
                guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { return nil }
                return (screen, overlap.width * overlap.height)
            }
            .max { $0.area < $1.area }?
            .screen
    }
}

/// 悬浮胶囊的尺寸常量。视图和面板控制器共用一份：窗口高度 = 胶囊高度 + 底部留白 + 投影余量，
/// 两边算的必须是同一个数，不要各写一份。
enum FloatingOverlayMetrics {
    /// 胶囊离屏幕左右边缘至少留出的边距。面板是整屏宽，所以这就是实打实的「离屏幕边多远」。
    static let screenMargin: CGFloat = 48

    /// 胶囊底边离屏幕底边的距离。
    static let bottomInset: CGFloat = 80

    /// 胶囊投影超出自身 bounds 的余量（radius 18 + 向下偏移 8）。
    static let shadowSlack: CGFloat = 32

    /// 还没量到胶囊高度时面板的初始高度，避免第一段语音出现前窗口是 0 高。
    static let initialPanelHeight: CGFloat = 250

    /// 胶囊内文字四周的内边距。
    static let pillHorizontalPadding: CGFloat = 30
    static let pillVerticalPadding: CGFloat = 18
}

struct FloatingOverlay: View {
    @ObservedObject var server: TextSyncServer

    /// 胶囊高度变化时回调（含内边距的真实高度）。
    /// 面板控制器靠它把窗口长到正好装下胶囊；文字再多也不截断。
    var onPillHeightChange: (CGFloat) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if !server.realTimeText.isEmpty {
                // 只放文字，不加装饰图标。
                //
                // 宽度**不设固定上限**（原来是 520，一句长一点的话就折行）：
                // 文字有多宽胶囊就多宽，只有宽度超过「屏幕宽 − 两侧边距」时才换行。
                // 上限靠外层 `.padding(.horizontal, screenMargin)` 把可用宽度收窄来实现，
                // 胶囊本身仍然是自适应宽度 —— 短句不会被撑成整条。
                //
                // **行数也不设上限**（原来 `.lineLimit(3)` 会让第 4 行起变成省略号）：
                // 临时上屏要显示完整的识别结果，有几行就显示几行。胶囊变高后
                // `onPillHeightChange` 会让面板同步长高，底边仍钉在屏幕底边。
                Text(server.realTimeText)
                    .font(.system(size: 26, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, FloatingOverlayMetrics.pillHorizontalPadding)
                    .padding(.vertical, FloatingOverlayMetrics.pillVerticalPadding)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .shadow(color: .black.opacity(0.28), radius: 18, y: 8)
                    // 量的是胶囊（文字 + 内边距）的高度，不含下面的底部留白：
                    // 窗口高度按胶囊算，留白由控制器再加。
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: FloatingPillHeightKey.self,
                                value: proxy.size.height
                            )
                        }
                    }
                    .padding(.bottom, FloatingOverlayMetrics.bottomInset)
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal: .opacity.animation(.easeOut(duration: 0.2))
                    ))
            }
        }
        .padding(.horizontal, FloatingOverlayMetrics.screenMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onPreferenceChange(FloatingPillHeightKey.self) { onPillHeightChange($0) }
        // 只在「出现 / 消失」时做弹簧动画。文字逐字增长时窗口尺寸要跟着变，
        // 给尺寸加弹簧会让窗口每帧变一次、又抖又没必要。
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: server.realTimeText.isEmpty)
    }
}

private struct FloatingPillHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 一块看不见但真实可命中的按钮区域。
/// 历史记录行：点击复制，带指针悬停反馈与“已复制”确认。
private struct HistoryRow: View {
    let item: String
    let isCopied: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isCopied ? "checkmark.circle.fill" : "doc.on.doc")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(isCopied ? Color.green : Color.accentColor)
                    .padding(.top, 2)

                Text(item)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .hairline(cornerRadius: 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("点击复制到剪贴板")
    }
}

struct MainInterfaceView: View {
    @ObservedObject var server: TextSyncServer
    @State private var copiedItem: String?

    /// 设置面板与里面的端口草稿（只在点「应用」时才写回服务端）
    @State private var showSettings = false
    @State private var portDraft = ""

    /// 开机自动启动（开关状态以系统为准，不吃本地副本）+ 出错/待批准时的提示
    @State private var launchAtLogin = false
    @State private var launchAtLoginNote: String?
    @State private var isSyncingLaunchAtLogin = false




    /// 外观模式：system / light / dark。默认跟随系统。
    /// 深色是一套中性黑底（不再用图标里的深蓝），见 `windowBase`。
    @AppStorage("macAppearance") private var appearance: String = "system"

    /// 系统明暗（"跟随系统"时用它解析出具体深浅）。系统换外观会推着我们重算。
    @StateObject private var systemAppearance = SystemAppearanceModel.shared

    /// 当前是否深色：设置值是唯一真相，"跟随系统"时由 `systemAppearance` 解析。
    /// 不用 `colorScheme` 环境值——那正是会"要等失焦才更新"的那个东西。
    private var isDarkAppearance: Bool {
        AppAppearance.resolvedDark(AppAppearance.Mode(rawValue: appearance) ?? .system,
                                   systemIsDark: systemAppearance.isDark)
    }

    /// 鼠标是否悬在「退出应用」按钮上（用来点亮它）
    @State private var isQuitHovering = false

    private var isConnected: Bool { !server.connectedDevices.isEmpty }

    /// 统一的左右内容边距。顶部/底部玻璃条和内容卡片必须用同一个值，
    /// 否则两边的竖向边缘会差几 pt，看起来就像没对齐。
    private let contentMargin: CGFloat = 20

    /// 是否显示诊断与日志（设置面板里的开关，调试用，默认关）。
    ///
    /// 语义是"**要不要看**"，不是"展开没展开"：打开就直接是展开的样子，没有收起这一步。
    /// 所以界面上没有箭头、没有"收起"按钮，
    /// 唯一的控制就是设置里这个开关。键名沿用老的 `macShowDiagnostics`。
    @AppStorage("macShowDiagnostics") private var showDiagnostics = false

    /// 预览文字的自然高度（用来给预览区一个"内容高度、下限 104、上限 220"的框）
    @State private var previewTextHeight: CGFloat = 104


    var body: some View {
        ZStack {
            // 底层材质决定「通透」：必须用更透的一档，桌面才真的透得上来。
            // `.underWindowBackground` 是最不透明的中性档（职责是当窗口底），
            // 用它时不管上层怎么调都只是"平灰"——2026-09-14 就是在这个点上绕了两圈。
            VisualEffectView(material: .sidebar, blendingMode: .behindWindow)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            // 光感层：**纯白**的纵向光 + 左上柔光，只负责"光从上方来"的层次，不带任何色相。
            // 通透交给下面的材质，质感交给这层白光，两者都不引入颜色。
            // ⚠️ 用按比例填充的渐变，不要用固定尺寸的形状——后者放大窗口会露出方形色斑。
            windowBase
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                // 顶栏下面不画通栏分隔线：顶栏本身是一张玻璃卡，
                // 有自己的边界，再加一条线只会把界面切碎——跟诊断段去掉两条线是同一个理由。
                headerBar
                contentScrollView
                // 开关打开才显示，而且是**直接展开的样子**（没有收起/展开那一步）。
                // 关掉时整段都不在，内容区把空间全吃回去。
                //
                // 这段上下**不画分隔线**：日志本身是一个玻璃卡片，
                // 有它自己的边界，再加两条通栏线只会把界面切得很碎。
                if showDiagnostics {
                    diagnosticsSection
                }
                footerBar
            }
        }
        // 关键：**给具体值，不给 nil**。macOS 上 `preferredColorScheme(nil)` 不会让
        // SwiftUI 重新求值，界面会一直停在旧外观，直到窗口失焦（见 `AppAppearance`）。
        .preferredColorScheme(isDarkAppearance ? .dark : .light)
        .onAppear {
            // 模型是在视图初始化时读的系统外观，极早期可能还没读到，这里补一次
            systemAppearance.refresh()
            AppAppearance.apply()
            // 开关开着的话，一进来就把诊断刷上（不然要等那个每秒的定时器）
            server.diagnosticsVisible = showDiagnostics
        }
        .onChange(of: showDiagnostics) { _, isOn in
            // `diagnosticsVisible` 的 didSet 会立刻刷新一次诊断
            server.diagnosticsVisible = isOn
        }
        // AppStorage 一变就立刻写进 NSWindow，不等失焦。
        .onChange(of: appearance) { _, newValue in
            AppAppearance.apply(AppAppearance.Mode(rawValue: newValue) ?? .system)
        }
        // 系统明暗变了（且当前是「跟随系统」）→ 把 AppKit 那层也对齐
        .onChange(of: systemAppearance.isDark) { _, _ in
            AppAppearance.apply()
        }
    }

    private var diagnosticsSection: some View {
        DiagnosticsSection(lines: server.diagnostics)
    }

    /// 窗口底色：浅色接近纯白，深色是中性黑；两者都只带一点左上柔光。
    ///
    /// 为什么不是"中性材质"：材质（`.sidebar` / `.underWindowBackground`）压出来的是中灰，
    /// 没有色相去提亮它时，整个窗口就是"灰"的——试了四种材质/色层组合都是这个结论。
    /// 用户喜欢的那版浅蓝，本质是**顶部已经很接近白**（#F2F7FE），所以真正起作用的是"亮"，不是"蓝"。
    ///
    /// 深色在 2026-10-26 由"图标同款深蓝（#1E3054 → #080E1C + 蓝色辉光）"改成中性黑：
    /// 用户觉得整窗深蓝太突兀。现在只有黑灰渐变 + 极淡白光，不带色相；
    /// 玻璃卡片、强调色仍是系统那套，不会显得"换了个主题"。
    ///
    /// 于是这里反过来：底色自己给白/黑，只留 ~6% 透明度让桌面以极弱的方式透出来（保住通透感）。
    /// 旋钮：两处 `.opacity(0.94)`（调低更透、调高更实）+ 左上柔光强度。
    private var windowBase: some View {
        ZStack {
            LinearGradient(
                colors: isDarkAppearance
                    ? [Color(red: 0.110, green: 0.110, blue: 0.118).opacity(0.94),   // #1C1C1E
                       Color.black.opacity(0.94)]                                     // #000000
                    : [Color.white.opacity(0.94),                                    // #FFFFFF
                       Color(red: 0.960, green: 0.960, blue: 0.969).opacity(0.94)],  // #F5F5F7
                startPoint: .top,
                endPoint: .bottom
            )

            // 左上角柔光，只负责"光从上方来"的层次，**不带色相**。
            // 浅色是白光；深色压到很低的白，原来是图标里的蓝色辉光（#4B8CFF 0.45），
            // 放在黑底上仍会透出一片蓝，所以一起去掉了。
            // 径向渐变是连续衰减，窗口放大不会出现方块边。
            RadialGradient(
                colors: isDarkAppearance
                    ? [Color.white.opacity(0.08), .clear]
                    : [Color.white.opacity(0.40), .clear],
                center: isDarkAppearance ? UnitPoint(x: 0.28, y: 0.10)
                                             : UnitPoint(x: 0.16, y: -0.05),
                startRadius: 0,
                endRadius: 560
            )
        }
    }

    // MARK: - 顶部状态条（交互层 + 不接鼠标的玻璃背景）

    private var headerBar: some View {
        HStack(spacing: 12) {
            // 这里原本有个 waveform 装饰图标，去掉了：Windows 端顶栏本来就没有，
            // 两端顶栏保持一致。
            VStack(alignment: .leading, spacing: 2) {
                Text("TextSync Server")
                    .font(.headline)

                HStack(spacing: 6) {
                    StatusDot(isConnected: isConnected)

                    Text(isConnected ? "已连接: \(server.connectedDevices.first ?? "")" : "等待手机连接…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if !server.localIpAddress.isEmpty {
                Text("\(server.localIpAddress):\(String(server.port))")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.quaternary, in: Capsule())
                    .textSelection(.enabled)
                    .help("手机端手动连接时填这个地址")
            }

            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // 齿轮是窗口里第一个可聚焦控件，窗口一打开它就拿到焦点、被画上蓝色焦点环。
            // 这里只是要它「不画」那个环，不影响键盘可达性。
            .focusEffectDisabled()
            .help("设置")
            .popover(isPresented: $showSettings) { settingsPopover }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .hairline(cornerRadius: 20)
        .padding(.horizontal, contentMargin)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: isConnected)
    }

    // MARK: - 预览与历史

    private var contentScrollView: some View {
        // ⚠️ 这里**不能用外层 ScrollView 包住整块内容**：ScrollView 给子视图的高度提议是 nil，
        // 于是 `.frame(minHeight: proxy.size.height)` 只把"外框"撑高，里面的 VStack 仍是内容高度，
        // 弹性子视图（历史区）吃不到剩余空间——实测历史卡只有 131pt，下面空一大截（2026-09-14）。
        // 换成普通 VStack：父级 VStack 会给一个**具体**的剩余高度，弹性子视图才真的被拉长。
        // 代价是整块内容不再整体滚动，所以预览卡改成内部可滚动（见 previewCard）。
        VStack(alignment: .leading, spacing: 22) {
            previewCard
            historySection
        }
        .padding(contentMargin)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(title: "当前输入预览", systemImage: "waveform", isLive: isPreviewLive)

            // 预览文字区：**内容多高就多高**（下限 104），超过 220 才在内部滚动。
            // 不能直接用 ScrollView + maxHeight：ScrollView 是贪心的，会永远占满 220，
            // 短文案时预览卡就白白胖一大截、把历史区挤小。所以量出文字自然高度再钉住。
            ScrollView {
                Text(server.realTimeText.isEmpty ? "等待语音输入…" : server.realTimeText)
                    .font(.system(size: 24, weight: .medium, design: .rounded))
                    .foregroundStyle(server.realTimeText.isEmpty ? .tertiary : .primary)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .textSelection(.enabled)
                    .background(GeometryReader { proxy in
                        Color.clear.preference(key: PreviewTextHeightKey.self, value: proxy.size.height)
                    })
            }
            // 下限 104 → 88：为常驻诊断段腾出余量。这几个最小值（预览下限、空状态上下留白）
            // 决定了"窗口最小时还塞不塞得下"，直接关系到最下面那行有没有边距。
            .frame(height: min(max(previewTextHeight, 88), 220))
            .onPreferenceChange(PreviewTextHeightKey.self) { previewTextHeight = $0 }
            .animation(.easeOut(duration: 0.15), value: server.realTimeText)
        }
        .padding(18)
        // 有实时文字时玻璃带一层很淡的强调色：一眼就知道「现在正在进字」，
        // 又不至于跟历史卡抢视线。没有文字时回到素玻璃。
        .glassEffect(isPreviewLive ? .regular.tint(Color.accentColor.opacity(0.12)) : .regular,
                     in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .hairline(cornerRadius: 22)
        .animation(.easeOut(duration: 0.25), value: isPreviewLive)
    }

    private var isPreviewLive: Bool { !server.realTimeText.isEmpty }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                SectionTitle(title: "历史记录", systemImage: "clock.arrow.circlepath")

                Spacer(minLength: 0)

                if !server.syncedHistory.isEmpty {
                    Text("点击复制")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Group {
                if server.syncedHistory.isEmpty {
                    emptyHistory
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(server.syncedHistory, id: \.self) { item in
                                HistoryRow(item: item, isCopied: copiedItem == item) {
                                    copyToPasteboard(item)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            // 原来的固定上限 240 去掉了：由外层可视高度决定历史区多高，一直顶到「诊断与日志」。
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var emptyHistory: some View {
        VStack(spacing: 8) {
            Image(systemName: "text.bubble")
                .font(.system(size: 24))
                .foregroundStyle(.tertiary)

            Text("还没有同步记录")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)

            Text("手机端同步过来的内容会出现在这里")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        // 上下都给弹性：玻璃卡本体要跟着历史区一起长到「诊断与日志」上面，
        // 只给外层容器弹性的话卡片仍是内容高度、底下留空。
        // 内容（图标+两行字）默认居中，卡片拉高后视觉上仍然居中。
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 上下 30pt 太奢侈：加上常驻的诊断段后，整个窗口会"刚好等于最小高度"（一点余量都没有），
        // 于是底部那行被压得没边距。缩到 8pt，给布局留出真实余量。
        .padding(.vertical, 8)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .hairline(cornerRadius: 16)
    }

    private func copyToPasteboard(_ item: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(item, forType: .string)

        withAnimation(.snappy(duration: 0.2)) { copiedItem = item }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation(.easeOut(duration: 0.2)) {
                if copiedItem == item { copiedItem = nil }
            }
        }
    }

    // MARK: - 诊断日志（默认收起）

    // MARK: - 底部操作条（交互层 + 不接鼠标的玻璃背景）

    private var footerBar: some View {
        // 文字照原样排版，但**不接点击**（`allowsHitTesting(false)`）：
        // 这样「文字位置」和「可点范围」互不牵制。之前想靠给文字加 padding 去凑命中区，
        // 结果文字自己被推走了 28/18pt（它在右对齐的 HStack 里）。
        HStack(spacing: 12) {
            // 左侧只做状态展示：不再是按钮，避免"看着像标签、其实能点"
            HStack(spacing: 6) {
                Image(systemName: server.accessibilityEnabled ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                Text(server.accessibilityEnabled ? "辅助功能已授权" : "未授权辅助功能，无法自动粘贴")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(server.accessibilityEnabled ? Color.green : Color.orange)

            Spacer(minLength: 8)

            if !server.accessibilityEnabled {
                Button {
                    server.requestAccessibilityPermission()
                } label: {
                    Label("去授权", systemImage: "lock.open.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("打开「系统设置 → 隐私与安全性 → 辅助功能」，把 TextSync 的开关打开，然后重启本应用")
            }

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Text("退出应用")
                    .font(.caption)
                    .foregroundStyle(isQuitHovering ? Color.primary : Color.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isQuitHovering ? Color.primary.opacity(0.08) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) { isQuitHovering = hovering }
            }
            .help("退出 TextSync")
        }
        .frame(minHeight: 24)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .hairline(cornerRadius: 18)
        .padding(.horizontal, contentMargin)
        .padding(.top, 10)
        .padding(.bottom, 16)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: server.accessibilityEnabled)
    }

    // MARK: - 设置

    private func openSettings() {
        portDraft = String(server.port)
        server.portError = nil
        // 系统设置里可能刚改过登录项，每次打开面板都回读一次
        launchAtLogin = LaunchAtLogin.isEnabled
        launchAtLoginNote = nil
        showSettings = true
    }

    private var settingsPopover: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设置")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text("服务端口")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    TextField("\(TextSyncProtocol.defaultPortNumber)", text: $portDraft)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 88)
                        .onSubmit { applyPortDraft() }

                    Button("应用") { applyPortDraft() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }

                Text("允许 \(TextSyncProtocol.portRange.lowerBound)–\(TextSyncProtocol.portRange.upperBound)。"
                     + "改完会重启监听，手机端通过 mDNS 自动跟着新端口走；"
                     + "手动连接时才需要自己填这个端口。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let error = server.portError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("外观")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Picker("外观", selection: $appearance) {
                    ForEach(AppAppearance.Mode.allCases, id: \.rawValue) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Text("深色模式使用中性黑底 + 玻璃卡片。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Toggle("开机自动启动", isOn: $launchAtLogin)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.caption.weight(.semibold))
                    .onChange(of: launchAtLogin) { _, newValue in
                        // 失败回滚开关时也会走到这里，用标志位挡住，免得反复注册
                        guard !isSyncingLaunchAtLogin else { return }
                        applyLaunchAtLogin(newValue)
                    }

                Text("登录后自动在后台启动服务。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let note = launchAtLoginNote {
                    Label(note, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Toggle("诊断与日志", isOn: $showDiagnostics)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.caption.weight(.semibold))

                Text("调试用：在主界面下方直接显示日志，平时不用打开。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("更新")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("每天在后台检查一次。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)

                Button("检查更新…") {
                    UpdateService.shared.checkForUpdates()
                }
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 300)
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        if let note = LaunchAtLogin.set(enabled) {
            launchAtLoginNote = note
            // 回读系统真实状态：注册失败或还在等批准时，开关不能跟系统说的不一样
            isSyncingLaunchAtLogin = true
            launchAtLogin = LaunchAtLogin.isEnabled
            isSyncingLaunchAtLogin = false
        } else {
            launchAtLoginNote = nil
        }
    }

    private func applyPortDraft() {
        let trimmed = portDraft.trimmingCharacters(in: .whitespaces)
        guard let value = Int(trimmed) else {
            server.portError = "请输入数字端口"
            return
        }
        if server.applyPort(value) {
            showSettings = false
        }
    }
}

/// 诊断与日志区块：**常驻在主窗口里、不折叠**。
///
/// 走了一圈又回到原位，但去掉了展开/收起 —— 展开那套的毛病是"一点就把内容顶下去"，
/// 而折叠本身对调试信息没意义（要看就是要看）。所以这里永远显示，位置固定在
/// 内容区（预览+历史）和底栏之间，历史区照旧撑到它上面那条分隔线。
///
/// 高度是"内容多高就多高"（上限 300）。日志是固定十来行（`buildDiagnostics` 里 11 条 append），
/// 正常全部显示、不用滚动；真溢出就裁掉。
private struct DiagnosticsSection: View {
    let lines: [String]

    private let contentMargin: CGFloat = 20

    /// 日志框显示几行。**写死**，不用"内容多高就多高"：
    /// 日志是一行行陆续到齐的（从 0 长到 200pt 上下），而且 `Frontmost app: …` /
    /// `Last action: …` 这些行会随状态变长变短——常驻的调试区块不该牵动上面的历史区。
    /// 超出的行在框内滚动。
    /// 10 行 = `buildDiagnostics` 的最长情况（6 条固定 + Frontmost app + Focused role +
    /// 可编辑判定 + Last action），所以正常情况下**整份日志一屏能看全、不用滚**。
    private let visibleRows = 10

    /// 一行的步进（行高 + `VStack` 的 spacing）。
    ///
    /// ⚠️ 高度必须按**字体行高**算、并且是**整数行**：写死一个 180 这种数会正好切在第 10 行
    /// 中间。这里行高直接问 AppKit 要，
    /// 不靠猜，所以行边界是对齐的、不会出现半行。
    private var rowStride: CGFloat {
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        return ceil(font.ascender - font.descender + font.leading + 4)
    }

    /// 日志框在"最挤的时候"至少留几行。上面的历史区/预览区要地方时，先压日志框，
    /// 而不是把底栏挤出窗口。
    private let minVisibleRows = 4

    private func boxHeight(rows: Int) -> CGFloat {
        // 最后一行后面没有 spacing；上下各 12pt 内边距
        CGFloat(rows) * rowStride - 4 + 24
    }

    private var logBoxHeight: CGFloat { boxHeight(rows: visibleRows) }
    private var logBoxMinHeight: CGFloat { boxHeight(rows: minVisibleRows) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 和「历史记录」「当前输入预览」用同一套小节标题样式（没有展开箭头了）
            SectionTitle(title: "诊断与日志", systemImage: "ant.circle")

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(lines, id: \.self) { line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            // 一行就是一行：折行会让"整行高度"这个前提失效，
                            // 也就没法保证不切半行。太长的值中间省略（调试信息够看）。
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            // 上限 = 10 行（整份日志），下限 = 4 行；中间是弹性的
            .frame(minHeight: logBoxMinHeight, maxHeight: logBoxHeight)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .hairline(cornerRadius: 12)
            .textSelection(.enabled)
        }
        .padding(.horizontal, contentMargin)
        .padding(.vertical, 10)
    }
}

/// 外观（`macAppearance`）这一层。
///
/// **踩过的坑（2026-09-14 用临时探针抓的现场，探针用完已删）**：原来「跟随系统」是给
/// `.preferredColorScheme(nil)`，结果**从深色切回跟随系统、不失焦就一直是深色**。
/// 抓到的证据（从深色切回跟随系统、窗口没有失焦）：
///
///     win[1] AppKitWindow             app=nil       eff=Aqua        ← AppKit 这层早就对了
///       root=AppKitWindowHostingView  app=nil       eff=Aqua
///         PlatformContainer           app=VibrantDark eff=VibrantDark ← 卡住
///         NSVisualEffectView          app=DarkAqua  eff=DarkAqua
///     SCHEME -> light  （直到 resignKey / makeKey 那一刻才出现）
///     渲染出来的像素：暗的（平均色 (39,59,96)），失焦后才是 (246,246,247)
///
/// 也就是说：光把 `window.appearance` 设成 nil **根本不管用** —— SwiftUI 内部那层容器
/// 带着自己的具体外观，而且它的**环境 colorScheme 不会因为 nil 而重新求值**，
/// 要等窗口失焦、AppKit 重新走一遍外观会话才刷新。
/// 反过来 `nil → 具体值`（浅色切深色）是立刻生效的。
///
/// 所以结论就一句话：**永远不要给 SwiftUI 传 nil**。
/// 「跟随系统」由我们自己解析成当前系统的深浅，再传具体值；系统明暗变化靠
/// `SystemAppearanceModel` 监听后重算。这样三种模式走的都是"具体值 → 具体值"，
/// 也就是实测可靠的那条路。
enum AppAppearance {
    enum Mode: String, CaseIterable {
        case system, light, dark

        var label: String {
            switch self {
            case .system: return "跟随系统"
            case .light:  return "浅色"
            case .dark:   return "深色"
            }
        }
    }

    static var stored: Mode {
        Mode(rawValue: UserDefaults.standard.string(forKey: "macAppearance") ?? "") ?? .system
    }

    /// 系统当前是不是深色。用 `bestMatch` 而不是按名字比 `.darkAqua`：
    /// 这是 AppKit 官方判据，`vibrantDark`、高对比度这些也能正确归类。
    static var isSystemDark: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// 这个模式下，界面到底该是深还是浅。「跟随系统」时以系统当前外观为准。
    static func resolvedDark(_ mode: Mode, systemIsDark: Bool = AppAppearance.isSystemDark) -> Bool {
        switch mode {
        case .dark:   return true
        case .light:  return false
        case .system: return systemIsDark
        }
    }

    /// 具体的 NSAppearance（**永远不返回 nil**，原因见上面那段）。
    static func nsAppearance(for mode: Mode, systemIsDark: Bool = AppAppearance.isSystemDark) -> NSAppearance {
        // swiftlint:disable:next force_unwrapping
        NSAppearance(named: resolvedDark(mode, systemIsDark: systemIsDark) ? .darkAqua : .aqua)!
    }

    /// 应用到所有窗口。悬浮胶囊那个 NSPanel 也在 `NSApp.windows` 里，一起设，
    /// 否则主窗口换了外观、提示条还是旧外观，看着像两套东西。
    static func apply(_ mode: Mode? = nil) {
        let resolved = mode ?? stored
        let target = nsAppearance(for: resolved)
        // 这里就不再需要推迟 runloop / 递归改 SwiftUI 内部容器了：
        // 真正的开关是 `.preferredColorScheme` 拿到的是一个具体值（见 MainInterfaceView），
        // SwiftUI 自己那一遍更新就会把容器改对。window.appearance 只是把 AppKit 这层
        // （红绿灯按钮、原生控件）一起对齐。
        for window in NSApp.windows {
            // 菜单栏图标所在的 `NSStatusBarWindow` 也在 `NSApp.windows` 里，但它属于系统菜单栏：
            // 深浅要跟菜单栏（系统外观 + 壁纸）走，不能跟 app 内的主题设置走。
            // 以前一起写了，结果 app 设成深色而系统是浅色时，菜单栏图标变成白色、跟旁边的图标不协调。
            // 这里写 nil = 交还给系统，也顺带把以前写坏的值清掉。
            if isStatusBarWindow(window) {
                window.appearance = nil
                continue
            }
            window.appearance = target
        }
    }

    /// 按类名认状态栏窗口：AppKit 没有公开类型可比，只能认名字（`NSStatusBarWindow`）。
    private static func isStatusBarWindow(_ window: NSWindow) -> Bool {
        String(describing: type(of: window)).contains("StatusBar")
    }
}

/// 盯着系统明暗的变化。
///
/// 为什么要自己盯：既然「跟随系统」也要给 SwiftUI 一个**具体**值，那就得在系统换外观时
/// 把这个具体值重算一遍，否则应用会停在启动时那个明暗上（系统日落切换、用户在系统设置里
/// 改外观，都算）。
///
/// 两条来源都留着：主题变化通知是主力；`didBecomeActive` 是兜底——通知偶有漏发
/// （尤其在系统设置里改完外观再切回来时）。
@MainActor
final class SystemAppearanceModel: ObservableObject {
    static let shared = SystemAppearanceModel()

    @Published private(set) var isDark: Bool = AppAppearance.isSystemDark

    private init() {
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // 通知发出的瞬间系统外观可能还没落到 `NSApp.effectiveAppearance` 上，
            // 隔一拍再读，读到的是新值。
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.refresh() }
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func refresh() {
        let now = AppAppearance.isSystemDark
        guard now != isDark else { return }
        isDark = now
        // 窗口层的 AppKit 外观也跟着重算，别只翻 SwiftUI 那一半
        AppAppearance.apply()
    }
}

/// 小节标题（当前输入预览 / 历史记录 / 诊断与日志）：图标走强调色、文字走次要色。
/// 三处原来各写一遍 `Label`，图标跟文字同为灰色，区块之间没有落点。
private struct SectionTitle: View {
    let title: String
    let systemImage: String
    var isLive = false

    var body: some View {
        Label {
            Text(title)
                .foregroundStyle(.secondary)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(.tint)
                // 预览里有实时文字时，波形图标跟着动，表示「正在进字」
                .symbolEffect(.variableColor.iterative, isActive: isLive)
        }
        .font(.caption.weight(.bold))
        .textCase(.uppercase)
    }
}

/// 顶栏的连接状态点：已连接是带一圈柔光的绿点；等待时是灰点外面一圈缓慢扩散的波纹，
/// 让「在监听、没卡死」看得出来。颜色不是唯一指示——旁边的文字同步在变。
private struct StatusDot: View {
    let isConnected: Bool
    @State private var pulse = false

    var body: some View {
        ZStack {
            if !isConnected {
                Circle()
                    .stroke(Color.secondary.opacity(0.6), lineWidth: 1)
                    .scaleEffect(pulse ? 2.2 : 1)
                    .opacity(pulse ? 0 : 0.8)
            }
            Circle()
                .fill(isConnected ? Color.green : Color.secondary)
                .shadow(color: isConnected ? Color.green.opacity(0.7) : .clear, radius: 3)
        }
        .frame(width: 7, height: 7)
        .onAppear {
            withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) { pulse = true }
        }
    }
}

/// 玻璃卡边缘的一条细线。
///
/// 窗口底色接近纯白，卡片容易跟底色融在一起、边界发虚。这里补一条上亮下暗的 0.5pt 描边：
/// 深色取图标里玻璃卡的描边（白 45%→12%，再压一档），浅色用极淡的黑，只负责勾边。
/// **不接点击**，不会挡住顶栏齿轮 / 底栏退出按钮。
///
/// ⚠️ 别跟「通栏分隔线」混为一谈：用户不要的是顶栏下那条横贯窗口的 `Divider`（已删），
/// 卡片边缘这条是要的（2026-09-25 误删后按用户要求加回）。
private struct Hairline: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: scheme == .dark
                            ? [Color.white.opacity(0.28), Color.white.opacity(0.06)]
                            : [Color.black.opacity(0.07), Color.black.opacity(0.04)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )
                .allowsHitTesting(false)
        )
    }
}

private extension View {
    func hairline(cornerRadius: CGFloat) -> some View {
        modifier(Hairline(cornerRadius: cornerRadius))
    }
}

/// 量预览文字的自然高度（只读，不参与布局反馈，不会造成布局循环）
private struct PreviewTextHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 104
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    @Environment(\.colorScheme) private var scheme
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        // 只在真的变了才赋值：SwiftUI 每次更新都会调 updateNSView，
        // 而在布局过程中改动 NSVisualEffectView 的属性会触发 AppKit 的
        // "layoutSubtreeIfNeeded on a view which is already being laid out" 告警。
        //
        // appearance 也要跟着环境走：外观被设置面板强制成深色时，系统本身可能还是浅色，
        // 不显式指定的话这层 vibrancy 会按系统浅色渲染，和上层深色底打架。
        let want = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        if nsView.appearance?.name != want?.name {
            nsView.appearance = want
        }
        if nsView.material != material {
            nsView.material = material
        }
        if nsView.blendingMode != blendingMode {
            nsView.blendingMode = blendingMode
        }
    }
}

/// 「开机自动启动」开关。
///
/// macOS 13 起 `SMAppService` 直接托管主 App 的登录项，不再需要老的
/// `SMLoginItemSetEnabled` + helper bundle 那一套。
enum LaunchAtLogin {

    /// 已注册就算「开」——包括 `requiresApproval`：那次注册是成功的，
    /// 只是等用户在系统设置里点允许，此时把开关显示成关会误导。
    static var isEnabled: Bool {
        let status = SMAppService.mainApp.status
        return status == .enabled || status == .requiresApproval
    }

    /// 切换开关状态。返回给用户看的提示；`nil` 表示一切正常。
    static func set(_ enabled: Bool) -> String? {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            return "设置失败：\(error.localizedDescription)"
        }

        switch SMAppService.mainApp.status {
        case .requiresApproval:
            // 这是系统在防呆，不是出错，别用报错的口气
            return "已登记，需在「系统设置 → 通用 → 登录项」中允许后才生效"
        case .notFound:
            return "设置失败：系统找不到本应用，请先把它放进「应用程序」文件夹"
        default:
            return nil
        }
    }
}
