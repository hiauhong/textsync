# TextSync

[![Vibe coded](https://img.shields.io/badge/vibe-coded-%23ff69b4?style=flat-square)](https://en.wikipedia.org/wiki/Vibe_coding)

用手机输入法说话或打字，把确认后的文字送到同一局域网内电脑的光标位置。iPhone 和 Android 手机均可搭配 Mac 或 Windows 电脑。

## 怎么用

1. 在可信的私人网络中启动电脑端，确认服务正在运行。Mac 需要为 TextSync 授予辅助功能权限。
2. 在手机端选择电脑。如果列表没有显示目标，可以手动填写电脑的局域网地址和端口，默认端口为 `8765`。
3. 在电脑上点进目标输入框，然后在手机上输入。先试一句无关紧要的话，确认文字落在预期位置。

## 适用场景

- 用熟悉的手机键盘、手写或语音输入法给电脑输入中文。
- 手机直接发送文字到电脑，支持局域网自动发现，也可以保存常用地址。
- 输入时会等待组字完成或短暂停顿，减少中途改字带来的重复输入。

## 已知限制

**只在可信的私人网络中使用。** 当前版本通过普通 TCP 发送文本，未提供加密或设备身份验证。网络中的其他设备可能向电脑发送文字。请勿开放公网端口，避免在公共 Wi-Fi、终端、密码框和敏感文档中使用，使用后关闭电脑端。

文字会进入电脑当前聚焦的窗口。切换窗口前先等输入结束。语音识别由手机输入法提供，是否联网取决于输入法及其设置。

## 从源码构建

```sh
git clone https://github.com/hiauhong/textsync.git
cd textsync
```

按需构建一款手机端和一款电脑端。仓库提供源代码，未附带个人签名和安装包。

| 平台 | 构建方法 |
|---|---|
| iOS 26.2+ | 用 Xcode 打开 `textsync-ios/textsync-ios.xcodeproj`，选择 TextSync，在签名设置中选择自己的团队，必要时修改应用标识，再运行到手机 |
| Android 7.0+ | 用 Android Studio 打开 `textsync-android`，安装 SDK 36.1，使用 JDK 21，运行 app 模块 |
| macOS 26.2+ | 用 Xcode 打开 `textsync-mac/textsync-mac.xcodeproj`，配置自己的签名，构建并运行 TextSync |
| Windows | 安装 .NET 8 SDK，运行 `dotnet build textsync-win/src/TextSync.Host/TextSync.Host.csproj -c Release`，在 Windows 上启动生成的程序 |

iOS 输入策略测试可运行 `./textsync-ios/CommitPolicyTests/run.sh`。Android 在项目子目录运行 `./gradlew testDebugUnitTest assembleDebug`。另见 [Windows 局域网发现](textsync-win/README_WINDOWS_MDNS.md) 和 [MIT 许可](LICENSE)。

## 自动更新

macOS 版内置 [Sparkle](https://sparkle-project.org) 自动更新：每天在后台检查一次 GitHub Release，有新版时弹窗，确认后下载、校验 EdDSA 签名、替换并重启；配置和辅助功能授权都留在原处。状态栏右键菜单和主窗口的齿轮设置里都有「检查更新…」，可以立刻检查。首次装到带更新通道的版本需要手动下载一次，之后就能自动更新。

首次构建 macOS 端时 Xcode 会下载 Sparkle（约 10 MB），需要联网。Sparkle 以 MIT 发布，许可见 [assets/Sparkle-LICENSE.txt](assets/Sparkle-LICENSE.txt)。
