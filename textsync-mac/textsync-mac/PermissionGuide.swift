import AppKit

/// 「去授权」的统一流程。
///
/// 为什么要有这一层：辅助功能（AX）授权是**手工**的——系统只会把这个 app 登记进
/// 「隐私与安全性 → 辅助功能」列表，勾选得用户自己来，而 macOS 从不告诉你
/// 「要勾的是哪个文件」。之前的实现各写各的，症状也就不一样：
/// 有的只弹系统窗、不把 .app 在访达里亮出来（用户根本不知道要授权谁）；
/// 有的把「系统设置」和「访达」一起打开却一句解释都没有（两个窗同时弹出来，用户发懵）。
///
/// 现在 chord / midpaste / TextSync 三个菜单栏 app 走同一套说法与顺序：
///
/// 1. **先解释**（弹窗写清三步），用户点「打开设置和访达」才继续；
/// 2. 再触发系统的授权弹窗（只有它能把这个进程登记进列表，且只出现一次）；
/// 3. 打开系统设置，并在访达里选中**要拖进去的那一份**；
/// 4. 之后靠各 app 已有的轮询发现授权完成（⚠️ 角标自己消失，不用重启）。
enum PermissionGuide {

    /// 要拖进列表的那一份：bundle 里跑就是 `.app` 本体。
    ///
    /// 这一步错了等于没授权：TCC 按**身份**记账。Xcode Run 出来的那份在 DerivedData
    /// 里，和 `/Applications` 那份是**两个身份**——拖错地方，勾上了也不生效。
    static var identity: URL {
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == "app" { return bundle }
        if let exe = Bundle.main.executableURL { return exe }
        return URL(fileURLWithPath: CommandLine.arguments[0])
    }

    /// 弹窗说明「接下来会发生什么」。返回 true = 用户同意现在去授权。
    ///
    /// 顺序有意是「先解释、再弹系统窗」：系统那个「…想要控制这台电脑」的窗只在
    /// 第一次出现，如果它挡在解释前面，用户会在完全不知道要干嘛的情况下先点一下。
    static func confirm(appName: String, reason: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "\(appName) 需要「辅助功能」权限"
        alert.informativeText = """
        \(reason)

        接下来会打开「系统设置」和「访达」，一共三步：
        1. 访达里会选中 \(identity.lastPathComponent)
        2. 把它拖进「辅助功能」列表（列表里还没有它也不要紧，拖进去就有了；
           或者点列表下方的 ＋ 把它选出来）
        3. 勾上它

        授权生效后，菜单栏图标上的 ⚠️ 会自己消失，不用重启。
        """
        alert.addButton(withTitle: "打开设置和访达")
        alert.addButton(withTitle: "稍后")
        // 菜单栏 app 通常是 accessory 形态，弹窗前先把自己拎到前台，
        // 否则这个窗可能落在访达/系统设置后面，用户根本看不见。
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 跳到「隐私与安全性 → 辅助功能」。
    static func openSettings() {
        let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )!
        NSWorkspace.shared.open(url)
    }

    /// 在访达里选中那一份（并让访达到前台），用户直接拖进列表即可。
    static func reveal() {
        NSWorkspace.shared.activateFileViewerSelecting([identity])
    }
}
