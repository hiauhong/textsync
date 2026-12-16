import Sparkle

/// 自动更新（Sparkle）。
///
/// 检查开关与频率由 Info.plist 的 `SUEnableAutomaticChecks` 控制（默认每天一次）；
/// 有更新时由 Sparkle 弹标准窗口，用户点确认才下载、替换并重启。
/// 菜单栏和设置里的「检查更新…」只是手动触发同一套流程。
@MainActor
final class UpdateService {
    static let shared = UpdateService()

    /// 必须强引用：控制器释放了，定时检查也就停了。
    private var controller: SPUStandardUpdaterController?

    private init() {}

    /// 由 AppDelegate 在启动完成时调一次。幂等：重复调用不会重建控制器。
    func start() {
        guard controller == nil else { return }
        controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    /// 手动检查更新。自动检查由 Sparkle 在后台做；这里给用户一个「现在就看」的入口。
    func checkForUpdates() {
        guard let updater = controller?.updater else { return }
        updater.checkForUpdates()
    }
}
