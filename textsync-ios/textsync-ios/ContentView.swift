//
//  ContentView.swift
//  TextSync
//

import SwiftUI
import Foundation
import Network
import UIKit
import Combine

private enum TextSyncProtocol {
    static let serviceType = "_textsync._tcp."
}

private struct DeviceInfo: Codable {
    let identifier: String
    let name: String
    let model: String
    let platform: String
    let version: String
}

private enum ClientMessage: Codable {
    case connect(deviceInfo: DeviceInfo)
    case draft(value: String)
    /// 输入法把一段 marked text 落定后发这个：只让电脑补这一段，不结束整句。
    /// 电脑端只注入「比已注入前缀多出来的部分」，历史/清输入框仍然等 commit。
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

private enum ServerMessage: Codable {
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

@MainActor
final class TextSyncClient: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published var status = "正在搜索电脑..."
    @Published var isConnected = false
    @Published var serverName = ""
    @Published private(set) var computers = ComputerPreferences.load(from: .standard)
    @Published private(set) var discovered: [String: SyncComputer] = [:]
    @Published private var pendingSwitch: PendingSwitch?
    @Published private var commitsInFlight = 0
    @Published private(set) var serverAddress = ""

    private struct PendingSwitch {
        let target: SyncComputer?
    }

    var availableComputers: [SyncComputer] {
        var entries = computers.saved
        if let selected = computers.selected, !entries.contains(where: { $0.id == selected.id }) {
            entries.append(selected)
        }
        let discoveredComputers = discovered.values.sorted { ($0.title, $0.address) < ($1.title, $1.address) }
        for computer in discoveredComputers where !entries.contains(where: { $0.id == computer.id }) {
            entries.append(computer)
        }
        return entries.map { computer in
            guard computer.name.isEmpty else { return computer }
            if computers.selected?.id == computer.id, !serverName.isEmpty {
                var named = computer
                named.name = serverName
                return named
            }
            return discoveredComputers.first { $0.id == computer.id } ?? computer
        }
    }

    var switchQueued: Bool { pendingSwitch != nil }

    var acceptsInput: Bool {
        isConnected && !(pendingSwitch != nil && commitsInFlight > 0 && inputText.isEmpty)
    }

    func connectionLabel(for computer: SyncComputer) -> String {
        if pendingSwitch?.target?.id == computer.id { return "提交后切换" }
        if computers.selected?.id == computer.id {
            if isConnected { return "当前目标 · 已连接" }
            if connection != nil { return "当前目标 · 正在连接" }
            return "当前目标 · 未连接"
        }
        return discovered.values.contains { $0.id == computer.id } ? "可连接" : "未发现"
    }

    @Published var inputText = ""
    @Published var inputHistory: [String] = []
    @Published var isDictating = false

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let queue = DispatchQueue(label: "TextSyncClient.connection")

    private var browser: NetServiceBrowser?
    private var services: [String: NetService] = [:]
    private var connection: NWConnection?
    private var connectionTimeoutTask: Task<Void, Never>?
    private var browseTimeoutTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var switchTimeoutTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    private var connectedAt: TimeInterval?
    private var receiveBuffer = Data()
    private var settleTask: Task<Void, Never>?
    private var lastDraftText = ""
    /// 已经作为 `segment` 发给电脑的前缀。只注入、不清输入框；最终 commit 还会发整段。
    private var lastSegmentText = ""
    /// 上一次 commit 的原文。iOS 听写被 commit 清空输入框后，系统会在下一次
    /// 回调里把「整段听写」连已提交的前缀一起送回来（真机日志：commit 50 字后
    /// 0.2 秒收到 51 字的输入）。前缀已经在电脑上了，不能再算新内容发一遍。
    private var lastCommittedText = ""
    /// 上一次 commit 的时刻，用来判断「带前缀的新输入」是不是听写的立即续写。
    /// 用跟 CommitPolicy 同一个「误切」窗口：太迟才来的同前缀文本更像用户
    /// 重新说了一遍同样的话，不能把它当前缀吞掉。
    private var lastCommitUptime: TimeInterval = 0
    /// 提交时机策略：判断「这段文字还像不像在被回改」，不靠用户调秒数。
    /// 判据和调参都在 `CommitPolicy.swift`，那里有离线轨迹测试。
    ///
    /// 「停顿容忍度倍数」从 UserDefaults 读回来 —— 它是**学出来的**用户的停顿习惯
    /// （提交之后立刻又来字 = 误切，倍数往上推），不持久化的话每次启动都从头学，
    /// 头几句又会「太快」。Android 端对应 SharedPreferences。
    private var commitPolicy = CommitPolicy(
        multiplier: UserDefaults.standard.object(forKey: "commitPolicyMultiplier") as? Double ?? 1.0
    )
    /// 输入法是否还在组字（`markedTextRange != nil`）。
    /// 排了提交任务之后用户又接着说，任务到点时必须靠它拦住。
    private var isComposing = false
    private var heartbeatTask: Task<Void, Never>?

    override init() {
        super.init()
        setupDictationObservation()
        log("client initialized")
    }

    deinit {
        settleTask?.cancel()
        browseTimeoutTask?.cancel()
        connectionTimeoutTask?.cancel()
        reconnectTask?.cancel()
        switchTimeoutTask?.cancel()
        heartbeatTask?.cancel()
        connection?.cancel()
        browser?.stop()
        NotificationCenter.default.removeObserver(self)
    }

    private func setupDictationObservation() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(inputModeDidChange),
            name: UITextInputMode.currentInputModeDidChangeNotification,
            object: nil
        )
    }

    @objc private func inputModeDidChange() {
        let isDictationMode = UITextInputMode.activeInputModes.contains {
            $0.primaryLanguage == "dictation"
        }
        if isDictationMode {
            isDictating = true
            status = serverName.isEmpty ? "正在语音输入..." : "正在语音输入... [\(serverName)]"
        }
    }

    func startBrowsing(refresh: Bool = false) {
        if browser == nil || refresh {
            let oldBrowser = browser
            browser = nil
            oldBrowser?.stop()
            for service in services.values {
                service.delegate = nil
                service.stop()
            }
            services.removeAll()
            discovered.removeAll()
            browseTimeoutTask?.cancel()
            let newBrowser = NetServiceBrowser()
            browser = newBrowser
            newBrowser.delegate = self
            newBrowser.searchForServices(ofType: TextSyncProtocol.serviceType, inDomain: "local.")
        }

        if let selected = computers.selected {
            if connection == nil || (refresh && !isConnected) {
                reconnectAttempt = 0
                connect(to: selected)
            }
        } else if !computers.autoSelect {
            status = "请选择同步电脑"
        } else if browser != nil {
            status = "正在搜索电脑…"
            browseTimeoutTask?.cancel()
            browseTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self, self.computers.selected == nil else { return }
                self.status = "未找到电脑，可在设置中添加设备"
            }
        }
    }

    func select(_ candidate: SyncComputer) {
        let computer = computers.saved.first { $0.id == candidate.id } ?? candidate
        if computers.selected?.id == computer.id {
            pendingSwitch = nil
            switchTimeoutTask?.cancel()
            switchTimeoutTask = nil
            persistComputers()
            if connection == nil { connect(to: computer) }
            return
        }
        requestSwitch(to: computer)
    }

    func save(_ candidate: SyncComputer, replacing original: SyncComputer?) {
        var computer = candidate
        computer.serviceID = nil
        if let index = computers.saved.firstIndex(where: { $0.id == (original ?? computer).id }) {
            computers.saved[index] = computer
        } else {
            computers.saved.append(computer)
        }
        if let target = pendingSwitch?.target, target.id == (original ?? computer).id {
            pendingSwitch = PendingSwitch(target: computer)
        }
        if let selected = computers.selected, selected.id == (original ?? computer).id {
            if selected.id == computer.id {
                computers.selected = computer
                if isConnected { serverName = computer.name.isEmpty ? (reportedServerName ?? "") : computer.name }
            } else {
                requestSwitch(to: computer)
            }
        }
        persistComputers()
    }

    func remove(_ computer: SyncComputer) {
        computers.saved.removeAll { $0.id == computer.id }
        if pendingSwitch?.target?.id == computer.id {
            pendingSwitch = nil
            switchTimeoutTask?.cancel()
            switchTimeoutTask = nil
        }
        if computers.selected?.id == computer.id { requestSwitch(to: nil) }
        persistComputers()
    }

    private func persistComputers() {
        var preferences = computers
        if let pendingSwitch {
            preferences.selected = pendingSwitch.target
            preferences.autoSelect = false
        }
        preferences.write(to: .standard)
    }

    private func requestSwitch(to computer: SyncComputer?) {
        pendingSwitch = PendingSwitch(target: computer)
        persistComputers()
        applyPendingSwitchIfReady()
    }

    private func applyPendingSwitchIfReady() {
        guard let pendingSwitch else { return }
        if isConnected {
            guard !isComposing, inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            if commitsInFlight > 0 {
                if switchTimeoutTask == nil {
                    switchTimeoutTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(20))
                        guard !Task.isCancelled else { return }
                        self?.connectionFailed("等待提交确认超时")
                    }
                }
                return
            }
        }
        switchTimeoutTask?.cancel()
        switchTimeoutTask = nil
        self.pendingSwitch = nil
        if !isConnected && !inputText.isEmpty {
            // A lost connection can leave a draft behind. Keep it available for explicit resend.
            appendToHistory(inputText.trimmingCharacters(in: .whitespacesAndNewlines))
            inputText = ""
        }
        computers.selected = pendingSwitch.target
        computers.autoSelect = false
        persistComputers()
        reconnectAttempt = 0
        if let target = pendingSwitch.target {
            connect(to: target)
        } else {
            reconnectTask?.cancel()
            disconnect(reason: "请选择同步电脑")
        }
    }

    func handleInputChange(text: String, hasMarkedText: Bool) {
        guard acceptsInput else { return }
        let wasComposing = isComposing
        inputText = text
        isComposing = hasMarkedText
        settleTask?.cancel()

        if text != lastDraftText {
            send(.draft(value: text))
            lastDraftText = text
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            // 用户手动清空了输入框（不是 commit 那条路径）：下一段重新开始算前缀。
            lastSegmentText = ""
            commitPolicy.reset()
            applyPendingSwitchIfReady()
            return
        }

        // 只有紧跟着 commit 回来的、跟已提交文本基本对得上的，才是在续写/回改
        // 同一段听写。之外的情况（差太多，或已经过了「误切」窗口）都当全新输入，
        // 不能把用户重新说的一遍同样的话吞掉。
        if !lastCommittedText.isEmpty {
            let withinContinuationWindow =
                ProcessInfo.processInfo.systemUptime - lastCommitUptime <= CommitPolicy.continuationWindow
            let sharedPrefix = trimmed.commonPrefix(with: lastCommittedText).count
            let isContinuation = sharedPrefix > 0 && sharedPrefix * 2 >= lastCommittedText.count
            if !withinContinuationWindow || !isContinuation {
                lastCommittedText = ""
            }
        }
        // 只同步续写出来的部分：听写续写时系统会把已提交的整段原样带回来。
        let pending = uncommittedText(of: text)

        // 系统送回来的是已提交文本本身，或者只是把末尾改短了（没有新内容）。
        // 已经上屏的字撤不回来，但也不能再敲第二遍 —— 当作这段同步收尾。
        if pending.isEmpty {
            finishContinuationWithoutSending(fullText: trimmed)
            return
        }

        // 组字结束（marked text 下降沿）= 输入法认为这一段已经落定。
        // 这时只发 segment：电脑立刻补这一段，但手机不清输入框、不记历史；
        // 最终 commit 仍然由下面的 CommitPolicy 决定，负责收尾。
        if wasComposing && !hasMarkedText {
            sendSegmentIfNeeded(for: pending)
        }

        isDictating = true
        scheduleCommitEvaluation(for: pending)
        if hasMarkedText {
            status = serverName.isEmpty ? "正在语音输入..." : "正在语音输入，等待收敛 [\(serverName)]"
        }
    }

    /// 去掉上一次 commit 已经同步过的前缀，只留下还要发给电脑的新内容。
    ///
    /// iOS 听写不是普通的键盘输入：commit 之后我们把输入框清空，系统却会把
    /// 这一整段听写（包括清空前的部分）再次写回来；有时还会把末尾改短一两字
    /// （识别器回改）。直接当新文本 commit，电脑就会把已经上屏的字再敲一遍。
    /// 所以续写时只同步公共前缀之后的部分；纯回改（没有新内容）则不重复发。
    private func uncommittedText(of text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lastCommittedText.isEmpty else { return trimmed }
        let shared = trimmed.commonPrefix(with: lastCommittedText).count
        return String(trimmed.dropFirst(shared))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 续写回来的文本没有新内容（相同，或只是被回改得更短）：不重发、不记历史，
    /// 只把手机状态收尾成「已同步」。`lastCommittedText` 换成这一版最新的识别结果，
    /// 后面再续写时只发它之后的部分。
    private func finishContinuationWithoutSending(fullText: String) {
        inputText = ""
        lastDraftText = ""
        lastSegmentText = ""
        lastCommittedText = fullText
        lastCommitUptime = ProcessInfo.processInfo.systemUptime
        commitPolicy.reset()
        isDictating = false
        status = serverName.isEmpty ? "已同步" : "已同步到电脑 [\(serverName)]"
        applyPendingSwitchIfReady()
    }

    /// 把输入法刚落定的这一版发给电脑，作为「增量上屏」。
    /// 只发一次：文本必须以已发的前缀开头，且比它长；否则说明识别器回改了，跳过。
    private func sendSegmentIfNeeded(for text: String) {
        guard isConnected else { return }
        let settled = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !settled.isEmpty, settled != lastSegmentText else { return }
        guard lastSegmentText.isEmpty || settled.hasPrefix(lastSegmentText) else {
            log("segment skipped: text diverged from last segment (last=\(lastSegmentText.count), now=\(settled.count))")
            return
        }

        send(.segment(value: settled))
        lastSegmentText = settled
        log("segment sent: length=\(settled.count)")
    }

    private func serviceKey(_ service: NetService) -> String {
        "\(service.name).\(service.type)\(service.domain)"
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard self.browser === browser else { return }
        let key = serviceKey(service)
        guard services[key] == nil else { return }
        services[key] = service
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard self.browser === browser else { return }
        self.browser = nil
        browseTimeoutTask?.cancel()
        if computers.selected == nil { status = "搜索失败，请检查局域网权限" }
        log("browse failed: \(errorDict)")
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard self.browser === browser else { return }
        let key = serviceKey(service)
        let previous = services.removeValue(forKey: key)
        previous?.delegate = nil
        previous?.stop()
        discovered.removeValue(forKey: key)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        let key = serviceKey(sender)
        guard services[key] === sender, (1...65535).contains(sender.port) else { return }
        let hostname = sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard let host = numericHost(for: sender) ?? hostname, !host.isEmpty else { return }
        let name = sender.name.hasPrefix("TextSync Server") || sender.name == "TextSync"
            ? (hostname?.split(separator: ".").first.map(String.init) ?? host)
            : sender.name
        let computer = SyncComputer(name: name, host: host, port: sender.port, serviceID: key)
        discovered[key] = computer

        if computers.autoSelect && computers.selected == nil {
            select(computer)
        } else if let selected = computers.selected, selected.serviceID == key,
                  selected.id != computer.id, !isConnected, pendingSwitch == nil {
            select(computer)
        }
    }

    private func numericHost(for service: NetService) -> String? {
        var ipv6: String?
        for address in service.addresses ?? [] {
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let valid = address.withUnsafeBytes { buffer in
                guard let address = buffer.bindMemory(to: sockaddr.self).baseAddress else { return false }
                return getnameinfo(address, socklen_t(buffer.count), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0
            }
            guard valid else { continue }
            let host = String(cString: hostname)
            if !host.contains(":") { return host }
            ipv6 = ipv6 ?? host
        }
        return ipv6
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let key = serviceKey(sender)
        guard services[key] === sender else { return }
        services.removeValue(forKey: key)
        sender.delegate = nil
        log("service resolve failed: name=\(sender.name), error=\(errorDict)")
    }

    /// 问策略：这段文字还要安静多久才敢当定稿提交。
    ///
    /// 注意这里**不再有用户可调的秒数**：等待时长由 `CommitPolicy` 按本人/本识别器的
    /// 吐字节奏算出来。排了新任务就取消旧的，等价于「每次变化都重新计时」。
    private func scheduleCommitEvaluation(for text: String) {
        let timing = commitPolicy.observe(
            text: text,
            hasMarkedText: isComposing,
            // 用单调时钟，不用墙上时钟：改系统时间/NTP 跳变不该影响吐字节奏的量测。
            // Android 端对应 System.nanoTime()。
            at: ProcessInfo.processInfo.systemUptime
        )

        guard case .after(let wait) = timing else { return }

        settleTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.evaluateSettledText(text)
        }
    }

    private func evaluateSettledText(_ text: String) {
        let settled = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !settled.isEmpty else { return }
        guard settled == uncommittedText(of: inputText) else { return }
        // 排了任务之后用户又接着说（输入法重新进了组字）：这一版不是定稿。
        // 收敛时还会有一次输入变化，那次会重新排。
        guard !isComposing else { return }
        let fullText = inputText.trimmingCharacters(in: .whitespacesAndNewlines)

        appendToHistory(settled)
        sendCommit(settled)
        inputText = ""
        lastDraftText = ""
        lastSegmentText = ""
        lastCommittedText = fullText
        let committedAt = ProcessInfo.processInfo.systemUptime
        lastCommitUptime = committedAt
        commitPolicy.commit(text: settled, at: committedAt)
        // 学到的倍数跟着提交一起落盘：下次启动接着用，不必从头学一遍。
        UserDefaults.standard.set(commitPolicy.multiplier, forKey: "commitPolicyMultiplier")
        isDictating = false
        status = serverName.isEmpty ? "已同步" : "已同步到电脑 [\(serverName)]"
        applyPendingSwitchIfReady()
    }

    private func appendToHistory(_ text: String) {
        guard !text.isEmpty else { return }
        if inputHistory.first != text {
            withAnimation(.spring()) {
                inputHistory.insert(text, at: 0)
                if inputHistory.count > 20 {
                    inputHistory.removeLast(inputHistory.count - 20)
                }
            }
        }
    }

    private var reportedServerName: String?

    private func connect(to computer: SyncComputer) {
        reconnectTask?.cancel()
        disconnect(reason: "正在连接电脑…")
        guard let port = NWEndpoint.Port(rawValue: UInt16(exactly: computer.port) ?? 0) else { return }
        let connection = NWConnection(host: NWEndpoint.Host(computer.host), port: port, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            Task { @MainActor in
                guard self.connection === connection else { return }
                switch state {
                case .ready:
                    self.sendConnectMessage()
                    self.receiveLoop(connection)
                case .failed(let error):
                    self.connectionFailed(error.localizedDescription)
                case .cancelled:
                    self.connectionFailed("连接已断开")
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
        connectionTimeoutTask = Task { [weak self, weak connection] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self, let connection, self.connection === connection else { return }
            self.connectionFailed("等待电脑响应超时")
        }
    }

    private func connectionFailed(_ reason: String) {
        if let connectedAt, ProcessInfo.processInfo.systemUptime - connectedAt >= 3 {
            reconnectAttempt = 0
        }
        let delays = [600, 1_200, 2_400, 4_800, 8_000]
        let wait = delays[min(reconnectAttempt, delays.count - 1)]
        reconnectAttempt = min(reconnectAttempt + 1, delays.count - 1)
        disconnect(reason: "连接失败：\(reason)")
        if pendingSwitch != nil {
            applyPendingSwitchIfReady()
            return
        }
        guard let selected = computers.selected else { return }
        if let serviceID = selected.serviceID, let latest = discovered[serviceID], latest.id != selected.id {
            select(latest)
            return
        }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(wait))
            guard !Task.isCancelled, let self, self.computers.selected?.id == selected.id else { return }
            self.connect(to: selected)
        }
    }

    private func sendConnectMessage() {
        let device = UIDevice.current
        let deviceInfo = DeviceInfo(
            identifier: device.identifierForVendor?.uuidString ?? device.name,
            name: device.name, // "My iPhone"
            model: device.model, // "iPhone"
            platform: "iOS",
            version: device.systemVersion // "17.4"
        )
        log("send connect message: name=\(deviceInfo.name), version=\(deviceInfo.version)")
        send(.connect(deviceInfo: deviceInfo))
    }
    
    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self, self.isConnected else { return }
                if self.inputText.isEmpty { self.send(.draft(value: "")) }
            }
        }
    }

    private func sendCommit(_ text: String) {
        guard isConnected else { return }
        commitsInFlight += 1
        send(.commit(value: text))
    }

    private func send(_ message: ClientMessage) {
        guard let connection else { return }
        do {
            log("send message: \(describe(message))")
            var payload = try encoder.encode(message)
            payload.append(0x0A)
            connection.send(content: payload, completion: .contentProcessed { [weak self, weak connection] error in
                guard let self, let connection, let error else { return }
                Task { @MainActor in
                    guard self.connection === connection else { return }
                    self.connectionFailed("发送失败：\(error.localizedDescription)")
                }
            })
        } catch {
            connectionFailed("编码消息失败：\(error.localizedDescription)")
        }
    }

    private func receiveLoop(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection else { return }
            Task { @MainActor in
                guard self.connection === connection else { return }
                if let data, !data.isEmpty { self.handleReceivedData(data) }
                guard self.connection === connection else { return }
                if let error {
                    self.connectionFailed(error.localizedDescription)
                } else if isComplete {
                    self.connectionFailed("连接已结束")
                } else {
                    self.receiveLoop(connection)
                }
            }
        }
    }

    private func handleReceivedData(_ data: Data) {
        receiveBuffer.append(data)
        while let newlineIndex = receiveBuffer.firstIndex(of: 0x0A) {
            let messageData = receiveBuffer.prefix(upTo: newlineIndex)
            receiveBuffer.removeSubrange(...newlineIndex)
            guard !messageData.isEmpty else { continue }
            do {
                let message = try decoder.decode(ServerMessage.self, from: messageData)
                log("received message: \(describe(message))")
                switch message {
                case .hello(let serverName):
                    reportedServerName = serverName
                case .ack:
                    if !isConnected, let selected = computers.selected, let reportedServerName {
                        connectionTimeoutTask?.cancel()
                        let savedName = computers.saved.first { $0.id == selected.id }?.name ?? ""
                        serverName = savedName.isEmpty ? reportedServerName : savedName
                        if !reportedServerName.isEmpty && !computers.saved.contains(where: { $0.id == selected.id }) {
                            computers.selected?.name = reportedServerName
                            persistComputers()
                        }
                        serverAddress = selected.address
                        connectedAt = ProcessInfo.processInfo.systemUptime
                        startHeartbeat()
                        isConnected = true
                        status = "已连接，等待输入"
                    } else if commitsInFlight > 0 {
                        commitsInFlight -= 1
                        applyPendingSwitchIfReady()
                        if self.connection == nil || !isConnected { return }
                    }
                case .error(let message):
                    status = "服务器错误: \(message)"
                }
            } catch {
                log("decode server message failed: \(error.localizedDescription)")
                status = "收到无法识别的服务器消息"
            }
        }
    }

    private func disconnect(reason: String) {
        log("disconnect: \(reason)")
        settleTask?.cancel()
        connectionTimeoutTask?.cancel()
        switchTimeoutTask?.cancel()
        switchTimeoutTask = nil
        heartbeatTask?.cancel()
        let oldConnection = connection
        connection = nil
        oldConnection?.cancel()
        connectedAt = nil
        commitsInFlight = 0
        reportedServerName = nil
        isComposing = false
        receiveBuffer.removeAll(keepingCapacity: false)
        lastDraftText = ""
        lastSegmentText = ""
        lastCommittedText = ""
        lastCommitUptime = 0
        commitPolicy.reset()
        isDictating = false
        isConnected = false
        serverName = ""
        serverAddress = ""
        status = reason
    }

    private func describe(_ message: ClientMessage) -> String {
        switch message {
        case .connect(let deviceInfo):
            return "connect(name=\(deviceInfo.name), platform=\(deviceInfo.platform), version=\(deviceInfo.version))"
        case .draft(let value):
            return "draft(length=\(value.count))"
        case .segment(let value):
            return "segment(length=\(value.count))"
        case .commit(let value):
            return "commit(length=\(value.count))"
        }
    }

    private func describe(_ message: ServerMessage) -> String {
        switch message {
        case .hello(let serverName):
            return "hello(serverName=\(serverName))"
        case .ack:
            return "ack"
        case .error(let message):
            return "error(message=\(message))"
        }
    }

    private func log(_ message: String) {
        print("[TextSyncClient] \(message)")
    }
    
    func resubmitHistoryItem(_ text: String) {
        guard isConnected, pendingSwitch == nil else { return }
        sendCommit(text)
        status = serverName.isEmpty ? "已重新同步" : "已重新同步到电脑 [\(serverName)]"
    }
}

private struct TextInputTextView: UIViewRepresentable {
    var text: String
    @Binding var isFocused: Bool
    var isEnabled: Bool
    var onInputChange: (String, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.delegate = context.coordinator
        textView.backgroundColor = .clear
        textView.font = .systemFont(ofSize: 22, weight: .medium)
        textView.isScrollEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.lineBreakMode = .byWordWrapping
        textView.textAlignment = .natural
        return textView
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        uiView.isEditable = isEnabled
        if uiView.text != text { uiView.text = text }

        if isFocused {
            uiView.becomeFirstResponder()
            // 关键：通过异步通知重置 isFocused，解决 IP 输入时的冲突
            DispatchQueue.main.async {
                self.isFocused = false
            }
        }
    }

    /// SwiftUI 会拿这个尺寸排布局。UITextView 的默认「理想尺寸」是不换行的单行宽度，
    /// 长文本会把整张预览卡横向撑出屏幕；必须按 SwiftUI 给的可用宽度重新量高度，
    /// 才能让它在这个宽度里自动换行、卡片跟着长高。
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: max(height, 40))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: TextInputTextView
        init(_ parent: TextInputTextView) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) {
            let hasMarkedText = textView.markedTextRange != nil
            parent.onInputChange(textView.text, hasMarkedText)
        }
    }
}

/// 连接阶段：把 `status` 文案收敛成可枚举的状态，用来驱动图标、配色与动效。
/// 只做只读派生，不改变客户端本身的连接/提交逻辑。
private enum ConnectionPhase {
    case searching
    case connecting
    case connected
    case dictating
    case unavailable
}

private extension TextSyncClient {
    var phase: ConnectionPhase {
        if isConnected { return isDictating ? .dictating : .connected }
        if status.contains("未找到") || status.contains("失败") || status.contains("无法") { return .unavailable }
        if status.hasPrefix("正在连接") { return .connecting }
        return .searching
    }
}

struct ContentView: View {
    @StateObject private var client = TextSyncClient()
    @State private var showSettings = false
    @State private var showComputers = false
    @State private var shouldFocusInput = false

    /// 统一的左右内容边距。顶部状态胶囊和内容卡片必须用同一个值，
    /// 否则两边的竖向边缘会差几 pt，看起来就像没对齐。
    private let contentMargin: CGFloat = 20

    var body: some View {
        NavigationStack {
            ZStack {
                // 背景就用系统分组背景色，不再叠自绘色晕：
                // 玻璃控件本身有系统高光，纯色背景上反而更接近原生观感。
                Color(uiColor: .systemGroupedBackground)
                    .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        livePreviewCard
                        historySection
                    }
                    .padding(.horizontal, contentMargin)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("TextSync")
            // .inline 会把标题居中（iOS 默认），跟 Mac / Windows / Android 三端的左对齐对不上。
            // .inlineLarge 是 iOS 26 加的：标题留在工具栏同一排，但靠左且字号更大。
            .toolbarTitleDisplayMode(.inlineLarge)
            .toolbar {
                // iOS 26 的工具栏按钮自动获得 Liquid Glass 外观
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        client.startBrowsing(refresh: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("重新搜索电脑")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        shouldFocusInput = false
                        showSettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .accessibilityLabel("设置")
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { statusBar }
            .sheet(isPresented: $showSettings) { ComputerSettings(client: client) }
            .sheet(isPresented: $showComputers) { ComputerPicker(client: client) }
            .onAppear {
                client.startBrowsing()
            }
            .task(id: client.isConnected && !showComputers && !showSettings) {
                guard client.isConnected, !showComputers, !showSettings else { return }
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { shouldFocusInput = true }
            }
            .sensoryFeedback(.success, trigger: client.inputHistory)
        }
    }

    // MARK: - 顶部状态栏（控件层：Liquid Glass）
    //
    // 放在顶部而不是底部：连接成功后会立刻聚焦输入框并弹出键盘，
    // 底部会被键盘盖住，而"已连接到电脑"恰恰是说话前最需要确认的信息。
    // 四端的状态区统一都在顶部固定。

    private var statusBar: some View {
        HStack(spacing: 12) {
            Button {
                shouldFocusInput = false
                showComputers = true
            } label: {
                HStack(spacing: 12) {
                    statusGlyph.frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(statusTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        statusSubtitle
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("选择同步电脑")
            .accessibilityValue(client.switchQueued ? "当前文本提交后切换" : "\(statusTitle)，\(statusDetail)")

            if client.phase == .unavailable {
                Button("重试") {
                    client.startBrowsing(refresh: true)
                }
                .font(.caption.weight(.semibold))
                // 不用 `.glass`：它本身就在玻璃胶囊里，玻璃叠玻璃不符合 Liquid Glass 规范。
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .tint(.orange)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 4)
        .glassEffect(statusGlass, in: .rect(cornerRadius: 24))
        .padding(.horizontal, contentMargin)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: client.phase)
    }

    @ViewBuilder
    private var statusSubtitle: some View {
        if !client.switchQueued, client.phase == .connected,
           !client.status.hasPrefix("已同步"), !client.serverName.isEmpty, client.serverAddress.count < 23 {
            HStack(spacing: 0) {
                Text(client.serverName)
                Text("（\(client.serverAddress)）").fixedSize(horizontal: true, vertical: false)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        } else {
            Text(client.switchQueued ? "当前文本提交后切换" : statusDetail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    /// 状态胶囊的玻璃：已连接淡绿、未找到淡橙，其余素玻璃。
    /// 跟 Android 状态卡按阶段换底色（primaryContainer / errorContainer）是同一个意思；
    /// 颜色只是辅助，图标和文字本身已经在变。
    private var statusGlass: Glass {
        switch client.phase {
        case .connected: return .regular.tint(.green.opacity(0.18))
        case .unavailable: return .regular.tint(.orange.opacity(0.2))
        case .dictating, .connecting, .searching: return .regular
        }
    }

    @ViewBuilder
    private var statusGlyph: some View {
        switch client.phase {
        case .connected:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(.green)
                .symbolEffect(.bounce, value: client.isConnected)
        case .dictating:
            Image(systemName: "waveform")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.tint)
                .symbolEffect(.variableColor.iterative, isActive: true)
        case .connecting:
            ProgressView()
                .controlSize(.small)
        case .searching:
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.secondary)
                .symbolEffect(.variableColor.iterative.reversing, isActive: true)
        case .unavailable:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 18))
                .foregroundStyle(.orange)
        }
    }

    private var statusTitle: String {
        if client.status == "请选择同步电脑" { return "请选择同步电脑" }
        switch client.phase {
        case .connected: return "已连接到电脑"
        case .dictating: return "正在语音输入"
        case .connecting: return "正在连接"
        case .searching: return "正在搜索电脑"
        case .unavailable: return "未找到电脑"
        }
    }

    private var statusDetail: String {
        if client.status == "请选择同步电脑" { return "轻点选择电脑" }
        switch client.phase {
        case .dictating:
            return client.serverName.isEmpty ? "文字会实时同步到电脑" : "同步到 \(client.serverName)"
        case .connected:
            // 标题已经是「已连接到电脑」，副标题放「设备名（IP:端口）」——
            // 地址以前只在设置面板里能看到，但「到底连到哪台机器」是说话前最想确认的信息，
            // 放到首页比藏在设置里有用得多（跟 Android 保持一致）。
            // 刚同步完时会短暂显示「已同步到电脑 […]」作为反馈。
            if client.status.hasPrefix("已同步") { return client.status }
            return connectedDetail
        case .connecting:
            return "已发现电脑，正在建立连接"
        case .searching:
            return "确保手机与电脑处于同一局域网"
        case .unavailable:
            // 直接显示真实原因（跟 Android 一致）—— 写死的「请确认电脑端已启动」没有信息量，
            // 排查时用户根本不知道错在哪
            return client.status
        }
    }

    /// 连上以后副标题显示「设备名（IP:端口）」；缺哪一半就只显示另一半（跟 Android 一致）。
    private var connectedDetail: String {
        switch (client.serverName.isEmpty, client.serverAddress.isEmpty) {
        case (false, false): return "\(client.serverName)（\(client.serverAddress)）"
        case (false, true): return client.serverName
        case (true, false): return client.serverAddress
        case (true, true): return client.status
        }
    }

    // MARK: - 实时预览

    private var livePreviewCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.tint)

                Text("正在同步")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                Spacer(minLength: 0)

                if client.isDictating {
                    Label("聆听中", systemImage: "mic.fill")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        // 普通着色胶囊，不是玻璃：预览卡是内容层，里面不放玻璃
                        .foregroundStyle(.red)
                        .background(Color.red.opacity(0.14), in: .capsule)
                        .transition(.scale.combined(with: .opacity))
                }
            }

            ZStack(alignment: .topLeading) {
                TextInputTextView(
                    text: client.inputText,
                    isFocused: $shouldFocusInput,
                    isEnabled: client.acceptsInput,
                    onInputChange: { text, hasMarkedText in
                        client.handleInputChange(text: text, hasMarkedText: hasMarkedText)
                    }
                )

                if client.inputText.isEmpty {
                    Text(client.isConnected ? "语音输入的内容会显示在这里…" : "请先连接电脑")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.placeholder)
                        .allowsHitTesting(false)
                }
            }
            .frame(minHeight: 112, alignment: .topLeading)
        }
        .padding(18)
        // 内容层用材质，不用玻璃（Liquid Glass 规范：玻璃只给浮在内容上的控件层，
        // 这里是顶部状态胶囊和工具栏）。样式跟历史记录卡片同一套。
        // 聆听中叠一层很淡的强调色：说话时一眼能看出「字正在往电脑走」。
        .background {
            let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
            shape.fill(.regularMaterial)
            if client.isDictating { shape.fill(Color.accentColor.opacity(0.10)) }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(Color(uiColor: .separator).opacity(0.4), lineWidth: 0.5)
        )
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: client.isDictating)
    }

    // MARK: - 历史记录

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .foregroundStyle(.tint)

                Text("历史记录")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                Spacer(minLength: 0)

                if !client.inputHistory.isEmpty {
                    Text("轻点可重新同步")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if client.inputHistory.isEmpty {
                emptyHistory
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(client.inputHistory, id: \.self) { item in
                        historyRow(item)
                    }
                }
            }
        }
    }

    private var emptyHistory: some View {
        VStack(spacing: 10) {
            Image(systemName: "text.bubble")
                .font(.system(size: 26))
                .foregroundStyle(.tertiary)

            Text("还没有同步记录")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)

            Text("连接电脑后，说出的内容会自动出现在这里")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 16)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Color(uiColor: .separator).opacity(0.4), lineWidth: 0.5)
        )
    }

    private func historyRow(_ item: String) -> some View {
        Button {
            client.resubmitHistoryItem(item)
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "arrow.up.doc.on.clipboard")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tint)
                    .padding(.top, 2)

                Text(item)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.regularMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color(uiColor: .separator).opacity(0.35), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .transition(.asymmetric(
            insertion: .move(edge: .top).combined(with: .opacity),
            removal: .opacity
        ))
    }


}
