//
//  ContentView.swift
//  TextSync
//

import SwiftUI
import Foundation
import Network
import AppKit
import ApplicationServices
import Combine
import OSLog

/// 独立绘制彩色权限提示，主图标仍由系统按菜单栏外观上色。
private final class StatusWarningOverlay: NSView {
    var iconSize = NSSize(width: 18, height: 18)

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12)]
        let warning = "⚠️" as NSString
        let size = warning.size(withAttributes: attributes)
        let iconRight = (bounds.width + iconSize.width) / 2
        let iconBottom = (bounds.height - iconSize.height) / 2
        warning.draw(at: NSPoint(x: iconRight - size.width + 2, y: max(0, iconBottom - 2)),
                     withAttributes: attributes)
    }
}

enum TextSyncProtocol {
    static let serviceType = "_textsync._tcp."
    static let serviceName = "TextSync Server"
    static let defaultPort: NWEndpoint.Port = 8765

    /// 端口设置的存储键与允许范围。
    static let portDefaultsKey = "serverPort"
    static let portRange: ClosedRange<Int> = 1024...65535

    /// 默认端口的整数形式。界面层不 import Network，所以不能直接用 defaultPort.rawValue。
    static var defaultPortNumber: Int { Int(defaultPort.rawValue) }

    /// 实际要监听的端口：优先取用户设置，超出范围或没设过就回退到默认值。
    static var configuredPort: UInt16 {
        let stored = UserDefaults.standard.integer(forKey: portDefaultsKey)
        guard portRange.contains(stored) else { return defaultPort.rawValue }
        return UInt16(stored)
    }
}

struct DeviceInfo: Codable {
    let identifier: String
    let name: String
    let model: String
    let platform: String
    let version: String
}

enum ClientMessage: Codable {
    case connect(deviceInfo: DeviceInfo)
    case draft(value: String)
    /// 手机输入法把一段 marked text 落定后发的增量上屏请求。
    /// 只注入比已注入前缀多出来的部分，不结束整句；历史/清预览仍然等 commit。
    case segment(value: String)
    case commit(value: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case deviceInfo
        case text
    }

    private enum MessageType: String, Codable {
        case connect
        case draft
        case segment
        case commit
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(MessageType.self, forKey: .type)

        switch type {
        case .connect:
            self = .connect(deviceInfo: try container.decode(DeviceInfo.self, forKey: .deviceInfo))
        case .draft:
            self = .draft(value: try container.decode(String.self, forKey: .text))
        case .segment:
            self = .segment(value: try container.decode(String.self, forKey: .text))
        case .commit:
            self = .commit(value: try container.decode(String.self, forKey: .text))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case .connect(let deviceInfo):
            try container.encode(MessageType.connect, forKey: .type)
            try container.encode(deviceInfo, forKey: .deviceInfo)
        case .draft(let value):
            try container.encode(MessageType.draft, forKey: .type)
            try container.encode(value, forKey: .text)
        case .segment(let value):
            try container.encode(MessageType.segment, forKey: .type)
            try container.encode(value, forKey: .text)
        case .commit(let value):
            try container.encode(MessageType.commit, forKey: .type)
            try container.encode(value, forKey: .text)
        }
    }
}

enum ServerMessage: Codable {
    case hello(serverName: String)
    case ack
    case error(message: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case serverName
        case message
    }

    private enum MessageType: String, Codable {
        case hello
        case ack
        case error
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(MessageType.self, forKey: .type)

        switch type {
        case .hello:
            self = .hello(serverName: try container.decode(String.self, forKey: .serverName))
        case .ack:
            self = .ack
        case .error:
            self = .error(message: try container.decode(String.self, forKey: .message))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case .hello(let serverName):
            try container.encode(MessageType.hello, forKey: .type)
            try container.encode(serverName, forKey: .serverName)
        case .ack:
            try container.encode(MessageType.ack, forKey: .type)
        case .error(let message):
            try container.encode(MessageType.error, forKey: .type)
            try container.encode(message, forKey: .message)
        }
    }
}

struct ClientSession: Identifiable {
    let id: UUID
    let connection: NWConnection
    var deviceIdentifier: String?
    var deviceDescription: String
    var receiveBuffer = Data()
    /// 这一段话里已经通过 `segment` 注入到目标应用的前缀。
    /// commit 到达时只补它后面的尾巴；换段/断开时清空。
    var injectedText = ""
}

/// 存一份 SwiftUI 的 `openWindow` 动作，给 AppKit 那边用。
///
/// 窗口被关掉之后 `NSApp.windows` 里就没有它了，`makeKeyAndOrderFront` 无从下手；
/// 唯一能重新开一扇 WindowGroup 窗口的办法是 `openWindow`，而它只有视图里拿得到。
@MainActor
enum MainWindowOpener {
    static var open: (() -> Void)?
}

@MainActor
final class TextSyncServer: NSObject, ObservableObject {

    /// 当前这个实例。单实例逻辑里，第二个实例退出前会请「先来的」这个把主窗口开出来
    /// （`AppDelegate.applicationShouldHandleReopen`），那时候它得够得着。
    static weak var current: TextSyncServer?
    @Published var connectedDevices: [String] = []
    @Published var status = "正在启动服务..."
    @Published var lastReceivedText = ""
    @Published var realTimeText = ""
    @Published var accessibilityEnabled = AXIsProcessTrusted()
    @Published var diagnostics: [String] = []
    @Published var syncedHistory: [String] = []
    @Published var localIpAddress = ""
    @Published var port = TextSyncProtocol.configuredPort
    /// 改端口时的错误提示（端口被占用 / 超出范围），显示在设置面板里。
    @Published var portError: String?
    @Published var bonjourServiceName = TextSyncProtocol.serviceName
    @Published var bonjourServiceType = TextSyncProtocol.serviceType
    @Published var bonjourStatus = "未发布"

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let queue = DispatchQueue(label: "TextSyncServer.listener")
    private let logger = Logger(subsystem: "com.hiauhong.textsync", category: "TextSyncServer")

    private var listener: NWListener?
    private var statusItem: NSStatusItem?
    private var statusWarningOverlay: StatusWarningOverlay?
    private var sessions: [UUID: ClientSession] = [:]
    private var retryTimer: Timer?

    /// 最近一次上屏结果。诊断面板每秒刷新，必须存下来才不会被覆盖。
    private var lastInjectionNote: String?

    /// 上屏串行链：segment 可能比键盘事件到达得快，必须和 commit 按顺序注入，
    /// 否则后面的字会先打进去，顺序就乱了。
    private var injectionChain: Task<Void, Never> = Task {}

    /// 诊断面板是不是展开着。收起来时**不刷新诊断**：
    /// 每次给 @Published 赋值都会让整棵视图树重建，而重建正好落在 mouse down 和 mouse up
    /// 之间时，会把这次点击的手势拆掉 —— 表现就是「按钮按下去有高亮，但不触发」。
    /// 面板收起来时根本没人看，没理由每秒重建一遍。
    var diagnosticsVisible = false {
        didSet { if diagnosticsVisible { refreshDiagnostics() } }
    }

    override init() {
        super.init()
        TextSyncServer.current = self
        setupStatusItem()
        startServer()
        startPendingRetryTimer()
        observeAppActivation()
        updateLocalIpAddress()
        // 屏幕底部的实时文字悬浮条。**挂在这里而不是主窗口的视图上**：
        // 本 app 平时是「菜单栏常驻、主窗口关着」，挂在窗口视图上的话窗口一关就不显示了。
        FloatingOverlayController.shared.attach(to: self)
    }

    private func updateLocalIpAddress() {
        localIpAddress = getLocalIPAddress()
    }

    private func getLocalIPAddress() -> String {
        var addresses: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0 {
            var ptr = ifaddr
            while ptr != nil {
                let interface = ptr!.pointee
                let addrFamily = interface.ifa_addr.pointee.sa_family
                if addrFamily == UInt8(AF_INET) {
                    let name = String(cString: interface.ifa_name)
                    if !name.hasPrefix("lo") {
                        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, socklen_t(0), NI_NUMERICHOST)
                        let address = String(cString: hostname)
                        addresses.append(address)
                    }
                }
                ptr = interface.ifa_next
            }
            freeifaddrs(ifaddr)
        }
        return addresses.first ?? ""
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        retryTimer?.invalidate()
    }

    // MARK: - 端口设置

    /// 换监听端口：写设置 → 重启监听器 → Bonjour 会用新端口重新发布。
    /// 返回是否成功，失败原因写进 `portError` 供设置面板显示。
    @discardableResult
    func applyPort(_ newPort: Int) -> Bool {
        guard TextSyncProtocol.portRange.contains(newPort) else {
            portError = "端口需在 \(TextSyncProtocol.portRange.lowerBound)–\(TextSyncProtocol.portRange.upperBound) 之间"
            return false
        }

        guard newPort != Int(port) else {
            portError = nil
            return true
        }

        // 先探一次再写设置，免得把配置改成连自己都绑不上的值
        guard Self.isPortBindable(UInt16(newPort)) else {
            portError = "端口 \(newPort) 已被占用，换一个"
            return false
        }

        UserDefaults.standard.set(newPort, forKey: TextSyncProtocol.portDefaultsKey)
        portError = nil
        log("port changed: \(port) -> \(newPort)")
        restartListener()
        return true
    }

    /// 重启监听器。已连上的手机会断开，但它们处于退避重连中，
    /// Bonjour 重新发布后会带着新端口被发现，无需手动干预。
    private func restartListener() {
        listener?.cancel()
        listener = nil
        sessions.values.forEach { $0.connection.cancel() }
        sessions.removeAll()
        updateConnectedDevices()
        startServer()
    }

    /// 同步探一下这个端口能不能绑。
    ///
    /// `NWListener` 失败是异步回调，等它报错再提示用户太慢；这里先同步 bind 一次拿即时反馈。
    /// 带 `SO_REUSEADDR` 是为了跳过 TIME_WAIT 造成的误报，但真正有人在监听的端口仍然会失败。
    private static func isPortBindable(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: 0) // INADDR_ANY

        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                // 限定 Darwin：NSObject 自带 Cocoa Bindings 的 bind(_:to:withKeyPath:options:)
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bound == 0
    }

    func requestAccessibilityPermission() {
        // 流程与 chord / midpaste 一致，见 `PermissionGuide`：先解释（一个弹窗，写清三步），
        // 然后打开设置并在访达里选中要拖进去的那一份。
        // 以前只把两个窗口一起打开、不说要干嘛，用户看到访达 + 系统设置会发懵。
        guard PermissionGuide.confirm(
            appName: "TextSync",
            reason: "它要把手机上的文字打进这台电脑的输入框，必须先被允许「控制这台电脑」。"
        ) else { return }

        // 有意**不**走 `AXIsProcessTrustedWithOptions(prompt: true)`：那会在我们的弹窗之后
        // 再弹一个系统「…想要控制这台电脑」。登记不靠它——
        // 把 .app 拖进辅助功能列表，系统当场登记。
        accessibilityEnabled = AXIsProcessTrusted()

        if accessibilityEnabled {
            status = "辅助功能权限已开启"
        } else {
            openAccessibilitySettings()
            // 系统不会自动把 app 列进「辅助功能」，只能手动添加：把包在访达里亮出来，
            // 用户直接拖进去即可（等效于 open -R）。
            PermissionGuide.reveal()
            status = "已打开设置和访达：把 \(PermissionGuide.identity.lastPathComponent) 拖进辅助功能列表"
        }
        refreshDiagnostics()
        updateStatusItem()
    }

    /// 打开「隐私与安全性 → 辅助功能」。两个 URL 都试：新版系统认第一个，
    /// 老一点的只认第二个（点到「隐私与安全性」根面板，用户自己往下找）。
    private func openAccessibilitySettings() {
        for candidate in [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.preference.security?Privacy",
        ] {
            guard let url = URL(string: candidate) else { continue }
            if NSWorkspace.shared.open(url) { return }
        }
    }

    private func startServer() {
        let port = TextSyncProtocol.configuredPort
        self.port = port

        do {
            guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
                portError = "端口 \(port) 无效"
                log("listener not created: invalid port=\(port)")
                return
            }

            let listener = try NWListener(using: .tcp, on: endpointPort)
            listener.service = NWListener.Service(
                name: TextSyncProtocol.serviceName,
                type: "_textsync._tcp"
            )
            self.listener = listener
            bonjourStatus = "准备发布"
            log("listener created, port=\(port), bonjourName=\(bonjourServiceName), bonjourType=\(bonjourServiceType)")
            refreshDiagnostics(reason: "监听器已创建")

            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }

                Task { @MainActor in
                    switch state {
                    case .ready:
                        let ipSuffix = self.localIpAddress.isEmpty ? "" : " (\(self.localIpAddress):\(self.port))"
                        self.status = "服务已启动，等待 iPhone 连接\(ipSuffix)"
                        self.bonjourStatus = "已发布"
                        self.log("listener ready, bonjour published, ip=\(self.localIpAddress), port=\(self.port)")
                        self.refreshDiagnostics(reason: "Bonjour 已发布")
                        self.updateStatusItem()
                    case .failed(let error):
                        self.status = "服务启动失败: \(error.localizedDescription)"
                        self.bonjourStatus = "发布失败: \(error.localizedDescription)"
                        self.log("listener failed: \(error.localizedDescription)")
                        self.refreshDiagnostics(reason: "Bonjour 发布失败")
                        self.updateStatusItem()
                    case .cancelled:
                        self.bonjourStatus = "已停止"
                        self.log("listener cancelled")
                        self.refreshDiagnostics(reason: "监听器已停止")
                    default:
                        break
                    }
                }
            }

            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                Task { @MainActor in
                    self.handleNewConnection(connection)
                }
            }

            listener.start(queue: queue)
        } catch {
            status = "监听端口失败: \(error.localizedDescription)"
            bonjourStatus = "监听失败: \(error.localizedDescription)"
            log("listener creation failed: \(error.localizedDescription)")
            refreshDiagnostics(reason: "监听端口失败")
        }
    }

    private func handleNewConnection(_ connection: NWConnection) {
        let id = UUID()
        sessions[id] = ClientSession(id: id, connection: connection, deviceIdentifier: nil, deviceDescription: "未知设备")
        updateConnectedDevices()
        updateStatusItem()

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }

            Task { @MainActor in
                switch state {
                case .ready:
                    self.log("client connection ready: id=\(id.uuidString)")
                    self.status = "已连接 \(self.sessions.count) 台设备"
                    self.send(.hello(serverName: Host.current().localizedName ?? "Mac"), to: id)
                    Task { @MainActor in
                        self.receiveLoop(for: id)
                    }
                case .failed, .cancelled:
                    self.log("client connection ended: id=\(id.uuidString), state=\(String(describing: state))")
                    self.removeSession(id: id)
                default:
                    break
                }
            }
        }

        connection.start(queue: queue)
    }

    private func receiveLoop(for id: UUID) {
        guard let session = sessions[id] else { return }

        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let error {
                Task { @MainActor in
                    self.log("receive failed: id=\(id.uuidString), error=\(error.localizedDescription)")
                    self.status = "接收数据失败: \(error.localizedDescription)"
                    self.removeSession(id: id)
                }
                return
            }

            if let data, !data.isEmpty {
                Task { @MainActor in
                    self.handleReceivedData(data, for: id)
                }
            }

            if isComplete {
                Task { @MainActor in
                    self.removeSession(id: id)
                }
                return
            }

            Task { @MainActor in
                self.receiveLoop(for: id)
            }
        }
    }

    private func handleReceivedData(_ data: Data, for id: UUID) {
        guard sessions[id] != nil else { return }

        sessions[id]?.receiveBuffer.append(data)

        while let newlineIndex = sessions[id]?.receiveBuffer.firstIndex(of: 0x0A) {
            guard let messageData = sessions[id]?.receiveBuffer.prefix(upTo: newlineIndex) else { break }
            sessions[id]?.receiveBuffer.removeSubrange(...newlineIndex)

            guard !messageData.isEmpty else { continue }

            do {
                let message = try decoder.decode(ClientMessage.self, from: messageData)
                handleMessage(message, for: id)
            } catch {
                send(.error(message: "无法解析消息"), to: id)
            }
        }

    }

    private func handleMessage(_ message: ClientMessage, for id: UUID) {
        switch message {
        case .connect(let deviceInfo):
            log("client hello: id=\(id.uuidString), name=\(deviceInfo.name), platform=\(deviceInfo.platform), version=\(deviceInfo.version)")
            guard var session = sessions[id] else { return }
            session.deviceIdentifier = deviceInfo.identifier
            // 精简格式：设备名 (系统 版本)
            session.deviceDescription = "\(deviceInfo.name) (\(deviceInfo.platform) \(deviceInfo.version))"
            sessions[id] = session
            removeDuplicateSessions(for: deviceInfo.identifier, keeping: id)
            updateConnectedDevices()
            status = "已连接 \(connectedDevices.count) 台设备"
            updateStatusItem()
            send(.ack, to: id)

        case .draft(let value):
            log("draft update: id=\(id.uuidString), length=\(value.count)")
            realTimeText = value
            lastReceivedText = value
            status = value.isEmpty ? "输入已清空" : "正在输入预览..."
            updateStatusItem()

        case .segment(let value):
            log("segment received: id=\(id.uuidString), length=\(value.count)")
            guard var session = sessions[id] else { return }
            guard value.count > session.injectedText.count,
                  value.hasPrefix(session.injectedText) else {
                log("segment skipped: not an extension of injected prefix (injected=\(session.injectedText.count), segment=\(value.count))")
                return
            }
            let delta = String(value.dropFirst(session.injectedText.count))
            session.injectedText = value
            sessions[id] = session
            enqueueInjection(delta) { [weak self] result in
                guard let self else { return }
                if !result.didInsert {
                    self.log("segment injection failed: \(result.diagnosticText)")
                    self.refreshDiagnostics(reason: result.diagnosticText)
                }
            }

        case .commit(let value):
            log("commit received: id=\(id.uuidString), length=\(value.count)")
            realTimeText = ""
            lastReceivedText = value
            appendToHistory(value)
            updateStatusItem()

            guard var session = sessions[id] else { return }
            let injected = session.injectedText
            session.injectedText = ""
            sessions[id] = session

            // commit 应该以已经分段注入过的前缀开头；不是就说明识别器回改了
            // 已经打出去的字，无法撤回（键盘事件已经进了用户编辑器）。
            guard value.hasPrefix(injected) else {
                let note = "识别结果回改了已上屏内容，跳过尾部注入"
                status = note
                log("commit divergence: injected=\(injected.count), commit=\(value.count)")
                refreshDiagnostics(reason: note)
                updateStatusItem()
                send(.ack, to: id)
                return
            }

            let tail = String(value.dropFirst(injected.count))
            guard !tail.isEmpty else {
                // 所有内容都已经通过 segment 上屏了，commit 只负责历史/清预览。
                status = "已同步到电脑"
                updateStatusItem()
                send(.ack, to: id)
                return
            }

            // 上屏放到后台线程：键盘事件回退是按字符 sleep 的，
            // 放在主线程（handleMessage 是 @MainActor）会把菜单栏和窗口冻住。
            // segment / commit 都走同一条串行链，保证顺序。
            enqueueInjection(tail) { [weak self] result in
                guard let self else { return }
                self.accessibilityEnabled = AXIsProcessTrusted()
                // 不再「发出去就当成功」：状态文案跟着真实结果走
                self.status = result.didInsert ? "已同步到电脑" : result.diagnosticText
                self.log("injection: \(result.diagnosticText)")
                self.refreshDiagnostics(reason: result.diagnosticText)
                self.updateStatusItem()
                self.send(.ack, to: id)
            }
        }
    }

    /// 串行上屏：前一段（segment）敲完再敲下一段，避免 commit 的尾巴抢到前面。
    private func enqueueInjection(_ text: String,
                                  completion: @escaping @MainActor (InjectionResult) -> Void) {
        guard !text.isEmpty else { return }
        let previous = injectionChain
        injectionChain = Task {
            await previous.value
            let result = await Task.detached(priority: .userInitiated) {
                await TextSyncServer.injectText(text)
            }.value
            completion(result)
        }
    }

    private func send(_ message: ServerMessage, to id: UUID) {
        guard let session = sessions[id] else { return }

        do {
            var payload = try encoder.encode(message)
            payload.append(0x0A)

            session.connection.send(content: payload, completion: .contentProcessed { _ in })
        } catch {
            log("send failed: id=\(id.uuidString), error=\(error.localizedDescription)")
            status = "发送响应失败"
        }
    }

    private func removeSession(id: UUID) {
        log("remove session: id=\(id.uuidString)")
        sessions[id]?.connection.cancel()
        sessions.removeValue(forKey: id)
        updateConnectedDevices()
        status = connectedDevices.isEmpty ? "等待 iPhone 连接" : "已连接 \(connectedDevices.count) 台设备"
        updateStatusItem()
    }

    private func updateConnectedDevices() {
        var uniqueDescriptions: [String] = []
        var seenDeviceIdentifiers = Set<String>()

        for session in sessions.values.sorted(by: { $0.deviceDescription < $1.deviceDescription }) {
            if let deviceIdentifier = session.deviceIdentifier {
                guard seenDeviceIdentifiers.insert(deviceIdentifier).inserted else { continue }
            }

            uniqueDescriptions.append(session.deviceDescription)
        }

        connectedDevices = uniqueDescriptions
    }

    private func removeDuplicateSessions(for deviceIdentifier: String, keeping retainedID: UUID) {
        let duplicateIDs = sessions.values
            .filter { $0.id != retainedID && $0.deviceIdentifier == deviceIdentifier }
            .map(\.id)

        duplicateIDs.forEach { duplicateID in
            sessions[duplicateID]?.connection.cancel()
            sessions.removeValue(forKey: duplicateID)
        }
    }

    private func appendToHistory(_ text: String) {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        guard syncedHistory.first != normalized else { return }
        syncedHistory.insert(normalized, at: 0)
        if syncedHistory.count > 20 {
            syncedHistory.removeLast(syncedHistory.count - 20)
        }
    }

    private func startPendingRetryTimer() {
        retryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                // 还没授权时，每秒回读一次权限（`AXIsProcessTrusted` 很便宜），
                // 用户在系统设置里打开开关后底栏一秒内就变成「已授权」。
                // 以前只有点「去授权」才会回读：下面的诊断门控默认是关的，
                // 而 `observeAppActivation` 挂在 `NotificationCenter.default` 上，
                // 收不到 NSWorkspace 的通知（那些只发在 `NSWorkspace.shared.notificationCenter`），
                // 于是授权完界面一直停在「未授权」。
                // 两个方向都看：授权了要摘掉菜单栏的 ⚠️ 角标，被撤销了要重新挂上。
                // 顺带让角标图跟着亮/暗菜单栏重画（带角标那张不是 template）。
                let trustedNow = AXIsProcessTrusted()
                if trustedNow != self.accessibilityEnabled {
                    self.accessibilityEnabled = trustedNow
                    self.status = trustedNow ? "辅助功能权限已开启" : "未授权辅助功能"
                    self.updateStatusItem()
                }

                // `diagnosticsVisible` = 设置里那个"诊断与日志"开关。关着就是没人看，
                // 没必要每秒重建一遍诊断（也没必要每秒重试上屏）。
                guard self.diagnosticsVisible else { return }
                self.retryPendingTextIfPossible()
            }
        }
    }

    private func observeAppActivation() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidActivate),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
    }

    @objc private func applicationDidActivate() {
        // **必须推到下一个 runloop 轮次再改 @Published。**
        // 这个通知是 AppKit 在**处理事件的过程中**同步发出来的 —— 你点一下窗口让它变前台，
        // 就会走到这里；此刻 SwiftUI 可能正在更新视图树，直接赋值就会打印
        // "Publishing changes from within view updates is not allowed,
        // this will cause undefined behavior."（官方明确说这是未定义行为）。
        // 搁一轮再改，事件已经处理完、视图更新也已经提交。
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.retryPendingTextIfPossible()
            }
        }
    }

    private func retryPendingTextIfPossible() {
        accessibilityEnabled = AXIsProcessTrusted()
        refreshDiagnostics()
    }

    // MARK: - 上屏

    /// 诊断行的输入。`@Published` 只能在主线程读，所以先快照出来，
    /// 再把真正慢的活（AX 查询）挪到后台去。
    private struct DiagnosticsSnapshot {
        let trusted: Bool
        let port: String
        let bonjourName: String
        let bonjourType: String
        let bonjourStatus: String
        let connectedCount: Int
        let note: String?
        let frontmost: String?
    }

    func refreshDiagnosticsNow() { refreshDiagnostics() }

    private func refreshDiagnostics(reason: String? = nil) {
        let trusted = AXIsProcessTrusted()
        // 只在真的变了的时候才写 @Published。
        // 这个函数每秒被定时器调一次，而给 @Published 赋同样的值**照样会发 objectWillChange**、
        // 照样让整棵树重算一遍。
        if accessibilityEnabled != trusted {
            accessibilityEnabled = trusted
        }

        // 记住最近一次动作：这个函数每秒都会被定时器调一次（不带 reason），
        // 如果只写局部变量，上屏结果会在 1 秒内被覆盖掉 —— 用户根本来不及看。
        if let reason {
            lastInjectionNote = reason
        }

        let snapshot = DiagnosticsSnapshot(
            trusted: trusted,
            port: String(port),
            bonjourName: bonjourServiceName,
            bonjourType: bonjourServiceType,
            bonjourStatus: bonjourStatus,
            connectedCount: connectedDevices.count,
            note: lastInjectionNote,
            frontmost: NSWorkspace.shared.frontmostApplication?.localizedName
        )

        // **AX 查询必须离开主线程。**
        // `AXUIElementCopyAttributeValue` 是同步 IPC，目标进程忙的时候会一直阻塞
        // （默认消息超时是好几秒）。这里以前是每秒在主线程上跑一遍：
        // 主线程一被卡住，整个窗口就「点什么都没反应」，而且 CPU 很低、
        // 看起来完全不像在忙 —— 极难往这儿想。
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let lines = Self.buildDiagnostics(snapshot)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // 逐行比较，没变就不碰 @Published
                    if self.diagnostics != lines {
                        self.diagnostics = lines
                    }
                }
            }
        }
    }

    /// 组装诊断文本。**可能在后台线程调用**，所以这里只允许碰传进来的快照，
    /// 不能读任何 `@Published`。
    private nonisolated static func buildDiagnostics(_ snapshot: DiagnosticsSnapshot) -> [String] {
        var lines: [String] = []
        lines.append("AX trusted: \(snapshot.trusted ? "yes" : "no")")
        lines.append("Listener port: \(snapshot.port)")
        lines.append("Bonjour name: \(snapshot.bonjourName)")
        lines.append("Bonjour type: \(snapshot.bonjourType)")
        lines.append("Bonjour status: \(snapshot.bonjourStatus)")
        lines.append("Connected devices: \(snapshot.connectedCount)")

        if let frontmost = snapshot.frontmost {
            lines.append("Frontmost app: \(frontmost)")
        }

        switch focusedElement() {
        case .found(let element):
            let role = attributeValue(kAXRoleAttribute as CFString, for: element) ?? "unknown"
            lines.append("Focused role: \(role)")
            lines.append("可编辑判定: \(looksEditable(element) ? "可写" : "拒绝（不是文本控件）")")
        case .failed(let reason):
            lines.append("Focused role: 查询失败（\(reason)）")
        }

        if let note = snapshot.note {
            lines.append("Last action: \(note)")
        }

        return lines
    }

    /// 上屏方式，仅用于写诊断。
    enum InjectionMethod: String {
        case accessibility = "辅助功能直接写入"
        case keystroke = "键盘事件"
    }

    /// 上屏结果。调用方据此决定状态文案，不再「发出去就当成功」。
    enum InjectionResult {
        case success(InjectionMethod)
        case noPermission
        case notEditable(role: String)
        case failed(String)

        var didInsert: Bool {
            if case .success = self { return true }
            return false
        }

        var diagnosticText: String {
            switch self {
            case .success(let method):
                return "已上屏（\(method.rawValue)）"
            case .noPermission:
                return "上屏失败：未获得辅助功能权限"
            case .notEditable(let role):
                return "已拒绝上屏：焦点不是可编辑控件（role=\(role)）"
            case .failed(let reason):
                return "上屏失败：\(reason)"
            }
        }
    }

    /// 可编辑控件的 role 白名单。
    ///
    /// 只在**回退到键盘事件之前**用；首选路径的判据是「AXSelectedText 能不能写」，
    /// 那比 role 更准。注意没有 kAXSearchFieldRole 这个常量，搜索框报的是 AXTextField。
    private nonisolated static let editableRoles: Set<String> = [
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXComboBoxRole as String,
    ]

    /// 把文本送进当前焦点所在的输入框。
    ///
    /// 首选辅助功能 API 直接写 `AXSelectedText`（语义就是「把当前选区替换成这段文字」，
    /// 没有选区时即「在光标处插入」）：不合成按键、不碰剪贴板、不受 Secure Input 影响，
    /// 而且能读回校验。
    ///
    /// 只有**确认焦点是可编辑控件**之后才回退到键盘事件 —— 绝不盲打：
    /// 焦点若落在终端上，合成按键会被当成真实输入、甚至被当命令执行。
    /// 焦点查询结果。带上失败原因 —— 「拿不到焦点元素」这五个字没法排查，
    /// 必须知道是权限（AXError -25211）、超时（-25204）还是元素为空。
    enum FocusLookup {
        case found(AXUIElement)
        case failed(String)
    }

    nonisolated static func injectText(_ text: String) async -> InjectionResult {
        guard !text.isEmpty else { return .success(.keystroke) }
        guard AXIsProcessTrusted() else { return .noPermission }

        // 焦点查询回到主 actor 上做：诊断定时器历来就是在主线程调它、一直是好的，
        // 而后台线程调用在部分环境会直接失败（这次就是这么踩到的）。
        let lookup = await MainActor.run { focusedElement() }

        switch lookup {
        case .found(let element):
            // 能确认焦点时才走门禁：不是文本控件就拒绝，避免把字敲进终端/列表
            guard looksEditable(element) else {
                return .notEditable(role: attributeValue(kAXRoleAttribute as CFString, for: element) ?? "unknown")
            }

            // 主路径是键盘事件。辅助功能直接写 AXSelectedText 更干净，但不少 App 会
            // 「假装接受」——返回 .success 却没插进去，而且读不回 AXValue 没法校验。
            if let source = CGEventSource(stateID: .combinedSessionState),
               typeTextByKeyboardEvents(text, source: source) {
                return .success(.keystroke)
            }

            if insertViaAccessibility(text, into: element) {
                return .success(.accessibility)
            }

            return .failed("键盘事件与辅助功能写入都没成功")

        case .failed(let reason):
            // 拿不到焦点**不能拒绝上屏**：那样整个功能直接不可用。
            // 退回改造前的行为——直接敲键盘——但把原因说明白，便于继续排查。
            if let source = CGEventSource(stateID: .combinedSessionState),
               typeTextByKeyboardEvents(text, source: source) {
                return .success(.keystroke)
            }
            return .failed("拿不到焦点元素（\(reason)），键盘事件也发送失败")
        }
    }

    /// 判读焦点是不是「能写字的地方」。
    ///
    /// 只用 role 白名单太窄：Electron / 浏览器里的 contenteditable 常常报
    /// `AXWebArea`、`AXGroup` 之类，会被误杀成「不是可编辑控件」。
    /// 这里放宽成「role 命中 **或** 支持 AXSelectedText / AXSelectedTextRange」——
    /// 后两者是所有文本控件都具备的能力，按钮、列表、静态文本没有。
    private nonisolated static func looksEditable(_ element: AXUIElement) -> Bool {
        if let role = attributeValue(kAXRoleAttribute as CFString, for: element),
           editableRoles.contains(role) {
            return true
        }
        return supportsAttribute(element, kAXSelectedTextAttribute as CFString)
            || supportsAttribute(element, kAXSelectedTextRangeAttribute as CFString)
    }

    private nonisolated static func supportsAttribute(_ element: AXUIElement, _ attribute: CFString) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute, &value) == .success
    }

    /// 用 `kAXSelectedText` 写入。
    private nonisolated static func insertViaAccessibility(_ text: String, into element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue else {
            return false
        }

        let before = attributeValue(kAXValueAttribute as CFString, for: element)
        guard AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success else {
            return false
        }

        // 读回校验：能读到 AXValue 的控件，值必须真的变了才算成功。
        // 读不到（不少控件不暴露 AXValue）就只能采信 API 返回值。
        guard let before else { return true }
        guard let after = attributeValue(kAXValueAttribute as CFString, for: element) else { return true }
        return after != before
    }

    private nonisolated static func focusedElement() -> FocusLookup {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedElement: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedElement)

        guard result == .success else {
            // 常见值：-25211 = apiDisabled（没权限）、-25204 = cannotComplete（目标无响应/超时）
            return .failed("AXError \(result.rawValue)")
        }
        guard let focusedElement else {
            return .failed("焦点元素为空")
        }
        return .found(unsafeBitCast(focusedElement, to: AXUIElement.self))
    }

    private nonisolated static func typeTextByKeyboardEvents(_ text: String, source: CGEventSource) -> Bool {
        guard !text.isEmpty else { return true }

        for scalar in text.unicodeScalars {
            var utf16Units = Array(String(scalar).utf16)

            guard
                let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
            else {
                return false
            }

            keyDown.keyboardSetUnicodeString(stringLength: utf16Units.count, unicodeString: &utf16Units)
            keyUp.keyboardSetUnicodeString(stringLength: utf16Units.count, unicodeString: &utf16Units)
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)
            usleep(1000)
        }

        return true
    }

    private func setupStatusItem() {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = statusItem
        
        // 设置按钮点击事件
        if let button = statusItem.button {
            log("Setting up status item button")
            button.action = #selector(statusItemClicked(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            log("Status item button setup complete")
        }
        
        refreshDiagnostics()
        updateStatusItem()
    }
    
    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        // 这里原本是 `NSApp.currentEvent!`。程序化触发的点击（辅助功能、脚本、
        // 键盘等效键）根本没有 currentEvent，那个感叹号会直接把进程打崩：
        // "Fatal error: Unexpectedly found nil while unwrapping an Optional value"。
        let eventType = NSApp.currentEvent?.type
        log("Status item clicked, event type: \(String(describing: eventType))")

        if eventType == .rightMouseUp {
            // 右键点击：显示菜单
            log("Right click: showing menu")
            statusItem?.menu = createMenu()
            statusItem?.button?.performClick(nil)
        } else {
            // 左键点击：显示窗口
            log("Left click: showing main window")
            statusItem?.menu = nil
            showMainWindow()
        }
    }
    
    /// 把主窗口叫出来。状态项左键点击、以及「第二个实例启动后被它叫到前台」都走这里，
    /// 所以是 internal 而不是 private（`AppDelegate.applicationShouldHandleReopen` 要用）。
    func showMainWindow() {
        // 激活应用
        log("Activating application")
        NSApp.activate(ignoringOtherApps: true)

        // `NSApp.windows` 里混着状态栏窗口（NSStatusBarWindow）和悬浮条（NSPanel），
        // 只认「普通层级、能当主窗口」的那扇。否则会把菜单栏图标窗口当成主窗口去
        // orderFront，真正的主窗口已经关掉时反而不去 openWindow ——
        // 「关掉窗口后点状态栏没反应」就是这么来的（2026-11-04 登录自启不显示窗口后暴露）。
        let mainWindows = NSApp.windows.filter {
            !($0 is NSPanel) && $0.level == .normal && $0.canBecomeMain
        }
        log("Main windows: \(mainWindows.count)")

        // 取消主窗口的关闭状态
        for window in mainWindows where !window.isVisible {
            log("Making window visible: \(type(of: window))")
            window.setIsVisible(true)
        }

        // 找到主窗口 → 叫到前面
        if let window = mainWindows.first {
            log("Found main window, showing it")
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            window.center()
            log("Main window shown successfully")
            return
        }

        // 一扇主窗口都没有了（用户把窗口关了，或登录自启时我们主动关掉了）——
        // 关掉的 SwiftUI 窗口不在 NSApp.windows 里，只能请 openWindow 重新开一扇。
        log("No main window left, asking SwiftUI to open a new one")
        if let open = MainWindowOpener.open {
            open()
        } else {
            log("MainWindowOpener 还没注册（视图还没出现过），无法重开窗口")
        }
    }
    
    private func createMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "TextSync Server", action: nil, keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: status, action: nil, keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        if connectedDevices.isEmpty {
            menu.addItem(NSMenuItem(title: "暂无已连接设备", action: nil, keyEquivalent: ""))
        } else {
            menu.addItem(NSMenuItem(title: "已连接设备:", action: nil, keyEquivalent: ""))
            connectedDevices.forEach { device in
                menu.addItem(NSMenuItem(title: device, action: nil, keyEquivalent: ""))
            }
        }

        menu.addItem(NSMenuItem.separator())
        // 未授权时的入口名与 chord / midpaste 保持一致（三步说明在 PermissionGuide 的弹窗里）
        let permissionTitle = accessibilityEnabled ? "辅助功能权限已开启" : "去授权…"
        let permissionItem = NSMenuItem(title: permissionTitle, action: #selector(promptAccessibilityPermission), keyEquivalent: "")
        permissionItem.target = self
        menu.addItem(permissionItem)

        menu.addItem(NSMenuItem.separator())
        let checkUpdatesItem = NSMenuItem(title: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "")
        checkUpdatesItem.target = self
        menu.addItem(checkUpdatesItem)

        menu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        
        return menu
    }


    private func log(_ message: String) {
        logger.log("\(message, privacy: .public)")
        print("[TextSyncServer] \(message)")
    }

    private nonisolated static func attributeValue(_ attribute: CFString, for element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success, let value else { return nil }
        return value as? String
    }

    private func updateStatusItem() {
        // 有一半调用点来自 NWListener 的回调线程（连接建立/断开都在这儿刷状态），
        // 而改按钮的 image/title 是 AppKit 的事，得回主线程——顺手补上，别指望 AppKit 容忍。
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.updateStatusItem() }
            return
        }
        guard let button = statusItem?.button else { return }

        // 菜单栏放**图标**，不放文字。
        // 模板图由系统上色；独立图层在右下角绘制彩色权限警告。
        let needsPermission = !AXIsProcessTrusted()
        let image = NSImage(named: "MenuBarIcon")
        image?.isTemplate = true
        button.image = image
        button.title = ""
        button.imagePosition = .imageOnly
        if needsPermission {
            let overlay = statusWarningOverlay ?? StatusWarningOverlay(frame: button.bounds)
            overlay.iconSize = image?.size ?? NSSize(width: 18, height: 18)
            overlay.frame = button.bounds
            overlay.autoresizingMask = [.width, .height]
            if overlay.superview == nil { button.addSubview(overlay) }
            overlay.needsDisplay = true
            statusWarningOverlay = overlay
        } else {
            statusWarningOverlay?.removeFromSuperview()
            statusWarningOverlay = nil
        }
        // 图标没有文字了：悬停提示和旁白（VoiceOver）得自己补上，以前标题就是「TextSync」
        button.toolTip = needsPermission ? "TextSync — 还需要辅助功能权限" : "TextSync"
        button.setAccessibilityLabel(button.toolTip ?? "TextSync")
        log("status item icon: \(image.map { "\($0.size.width)×\($0.size.height)pt" } ?? "缺失（MenuBarIcon 没进 Assets.car）")")
    }

    @objc private func promptAccessibilityPermission() {
        requestAccessibilityPermission()
    }

    @objc private func checkForUpdates() {
        log("manual check for updates")
        UpdateService.shared.checkForUpdates()
    }

    @objc private func quit() {
        log("app terminating")
        listener?.cancel()
        sessions.values.forEach { $0.connection.cancel() }
        NSApplication.shared.terminate(nil)
    }
}
