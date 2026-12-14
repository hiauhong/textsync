package com.hiauhong.textsync.text

import android.app.Application
import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import androidx.compose.ui.text.input.TextFieldValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.Socket

internal data class ComputerRow(
    val computer: SyncComputer,
    val savedEntry: SyncComputer?,
    val discovered: Boolean,
    val isSelected: Boolean,
    val status: String,
) {
    val saved: Boolean get() = savedEntry != null
}

internal data class TextSyncUiState(
    val status: String = "正在搜索电脑…",
    val isConnected: Boolean = false,
    val serverName: String = "",
    val serverAddress: String = "",
    val inputTextField: TextFieldValue = TextFieldValue(""),
    val inputHistory: List<String> = emptyList(),
    val computers: List<ComputerRow> = emptyList(),
    val switchQueued: Boolean = false,
    val acceptsInput: Boolean = false,
)

internal class TextSyncViewModel(application: Application) : AndroidViewModel(application) {
    companion object {
        private const val TAG = "TextSyncClient"
        private const val PREFS_NAME = "textsync"
        private const val KEY_COMMIT_POLICY_MULTIPLIER = "commitPolicyMultiplier"
    }

    private val nsdManager = application.getSystemService(NsdManager::class.java)
    private val prefs = application.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private var preferences = ComputerPreferences.load(prefs)
    private val services = linkedMapOf<String, NsdServiceInfo>()
    private val discovered = linkedMapOf<String, SyncComputer>()
    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private var discoveryListener: NsdManager.DiscoveryListener? = null

    private val _uiState = MutableStateFlow(TextSyncUiState())
    val uiState: StateFlow<TextSyncUiState> = _uiState

    private data class PendingSwitch(val target: SyncComputer?)
    private var pendingSwitch: PendingSwitch? = null
    private var commitsInFlight = 0
    private var reportedServerName: String? = null
    private var browseTimeout: Job? = null
    private var switchTimeout: Job? = null

    private class Connection {
        val socket = Socket()
        val outgoing = Channel<ClientMessage>(Channel.UNLIMITED)
        var job: Job? = null
        var timeout: Job? = null
        var connectedAtMs: Long? = null
    }

    private var connection: Connection? = null
    private var settleJob: Job? = null
    private var reconnectJob: Job? = null
    private var reconnectAttempt = 0
    private val reconnectDelaysMs = longArrayOf(600, 1_200, 2_400, 4_800, 8_000)

    private var lastDraftText = ""
    /// 已经作为 segment 发给电脑的前缀。只注入、不清输入框；最终 commit 还会发整段。
    private var lastSegmentText = ""

    /** 提交时机策略：判断「这段文字还像不像在被回改」，不靠用户调秒数。见 [CommitPolicy]。 */
    private val commitPolicy = CommitPolicy(
        prefs.getFloat(KEY_COMMIT_POLICY_MULTIPLIER, CommitPolicy.DEFAULT_MULTIPLIER.toFloat()).toDouble(),
    )

    /**
     * 输入法是否还在组字（`TextFieldValue.composition != null`）。
     * 排了提交任务之后用户又接着说，任务到点时必须靠它拦住。
     */
    private var isComposing = false

    fun startBrowsing(refresh: Boolean = false) {
        if (discoveryListener == null || refresh) {
            stopDiscovery()
            services.clear()
            discovered.clear()
            resolveQueue.clear()
            publishComputers()
            beginDiscovery()
        }

        val selected = preferences.selected
        if (selected != null) {
            if (connection == null || (refresh && !_uiState.value.isConnected)) {
                reconnectAttempt = 0
                connect(selected)
            }
        } else if (!preferences.autoSelect) {
            _uiState.update { it.copy(status = "请选择同步电脑") }
        } else if (discoveryListener != null) {
            _uiState.update { it.copy(status = "正在搜索电脑…") }
            browseTimeout?.cancel()
            browseTimeout = viewModelScope.launch {
                delay(3_000)
                if (preferences.selected == null) {
                    _uiState.update { it.copy(status = "未找到电脑，可在设置中添加设备") }
                }
            }
        }
    }

    fun select(candidate: SyncComputer) {
        val computer = preferences.saved.firstOrNull { it.id == candidate.id } ?: candidate
        if (preferences.selected?.id == computer.id) {
            pendingSwitch = null
            switchTimeout?.cancel()
            switchTimeout = null
            persistComputers()
            if (connection == null) connect(computer)
            publishComputers()
            return
        }
        requestSwitch(computer)
    }

    fun save(candidate: SyncComputer, original: SyncComputer?) {
        val computer = candidate.copy(serviceId = null)
        val previousId = (original ?: computer).id
        val existing = preferences.saved.any { it.id == previousId }
        preferences = preferences.copy(
            saved = if (existing) preferences.saved.map { if (it.id == previousId) computer else it }
                else preferences.saved + computer,
        )
        if (pendingSwitch?.target?.id == previousId) {
            pendingSwitch = PendingSwitch(computer)
        }
        val selected = preferences.selected
        if (selected?.id == previousId) {
            if (selected.id == computer.id) {
                preferences = preferences.copy(selected = computer)
                _uiState.update {
                    it.copy(serverName = if (it.isConnected) computer.name.ifEmpty { reportedServerName.orEmpty() } else "")
                }
            } else {
                requestSwitch(computer)
            }
        }
        persistComputers()
        publishComputers()
    }

    fun remove(computer: SyncComputer) {
        preferences = preferences.copy(saved = preferences.saved.filterNot { it.id == computer.id })
        if (pendingSwitch?.target?.id == computer.id) {
            pendingSwitch = null
            switchTimeout?.cancel()
            switchTimeout = null
        }
        if (preferences.selected?.id == computer.id) requestSwitch(null)
        persistComputers()
        publishComputers()
    }

    private fun persistComputers() {
        val requested = pendingSwitch
        val stored = if (requested == null) preferences
            else preferences.copy(selected = requested.target, autoSelect = false)
        stored.writeTo(prefs)
    }

    private fun requestSwitch(computer: SyncComputer?) {
        pendingSwitch = PendingSwitch(computer)
        persistComputers()
        applyPendingSwitchIfReady()
        publishComputers()
    }

    private fun applyPendingSwitchIfReady() {
        val next = pendingSwitch ?: return
        val state = _uiState.value
        if (state.isConnected) {
            if (isComposing || state.inputTextField.text.isNotBlank()) return
            if (commitsInFlight > 0) {
                if (switchTimeout == null) {
                    switchTimeout = viewModelScope.launch {
                        delay(20_000)
                        connectionFailed("等待提交确认超时")
                    }
                }
                return
            }
        }
        switchTimeout?.cancel()
        switchTimeout = null
        pendingSwitch = null
        if (!state.isConnected && state.inputTextField.text.isNotEmpty()) {
            // Preserve the draft for explicit resend if the previous connection was lost.
            appendToHistory(state.inputTextField.text)
            _uiState.update { it.copy(inputTextField = TextFieldValue("")) }
        }
        preferences = preferences.copy(selected = next.target, autoSelect = false)
        persistComputers()
        reconnectAttempt = 0
        if (next.target == null) {
            reconnectJob?.cancel()
            disconnect("请选择同步电脑")
        } else {
            connect(next.target)
        }
    }

    private fun publishComputers() {
        val saved = preferences.saved.associateBy { it.id }
        val available = discovered.values.sortedWith(compareBy({ it.title }, { it.address })).associateBy { it.id }
        val entries = saved.toMutableMap()
        preferences.selected?.let { entries.putIfAbsent(it.id, it) }
        available.forEach { (id, computer) -> entries.putIfAbsent(id, computer) }
        _uiState.update { state ->
            state.copy(
                computers = entries.map { (id, entry) ->
                    val computer = when {
                        entry.name.isNotEmpty() -> entry
                        preferences.selected?.id == id && state.serverName.isNotEmpty() -> entry.copy(name = state.serverName)
                        else -> available[id] ?: entry
                    }
                    val status = when {
                        pendingSwitch?.target?.id == id -> "提交后切换"
                        preferences.selected?.id == id -> when {
                            state.isConnected -> "当前目标 · 已连接"
                            connection != null -> "当前目标 · 正在连接"
                            else -> "当前目标 · 未连接"
                        }
                        id in available -> "可连接"
                        else -> "未发现"
                    }
                    ComputerRow(computer, saved[id], id in available, preferences.selected?.id == id, status)
                },
                switchQueued = pendingSwitch != null,
                acceptsInput = state.isConnected &&
                    !(pendingSwitch != null && commitsInFlight > 0 && state.inputTextField.text.isEmpty()),
            )
        }
    }

    private fun beginDiscovery() {
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) = Unit

            override fun onServiceFound(service: NsdServiceInfo) {
                val listener = this
                viewModelScope.launch {
                    if (discoveryListener !== listener || service.serviceName in services) return@launch
                    services[service.serviceName] = service
                    resolveQueue.addLast(service)
                    resolveNext()
                }
            }

            override fun onServiceLost(service: NsdServiceInfo) {
                val listener = this
                viewModelScope.launch {
                    if (discoveryListener !== listener) return@launch
                    services.remove(service.serviceName)
                    discovered.remove(service.serviceName)
                    publishComputers()
                }
            }

            override fun onDiscoveryStopped(serviceType: String) = Unit
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
                log("discovery stop failed: $errorCode")
            }

            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                val listener = this
                viewModelScope.launch {
                    if (discoveryListener !== listener) return@launch
                    stopDiscovery()
                    browseTimeout?.cancel()
                    if (preferences.selected == null) {
                        _uiState.update { it.copy(status = "搜索失败，请检查局域网权限") }
                    }
                }
            }
        }
        discoveryListener = listener
        try {
            nsdManager.discoverServices(TextSyncProtocol.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (e: Exception) {
            discoveryListener = null
            if (preferences.selected == null) {
                _uiState.update { it.copy(status = "搜索失败：${e.message ?: e.javaClass.simpleName}") }
            }
        }
    }

    private fun stopDiscovery() {
        val listener = discoveryListener ?: return
        discoveryListener = null
        runCatching { nsdManager.stopServiceDiscovery(listener) }
    }

    @Suppress("DEPRECATION")
    private fun resolveNext() {
        if (resolving) return
        while (resolveQueue.isNotEmpty()) {
            val service = resolveQueue.removeFirst()
            if (services[service.serviceName] !== service) continue
            try {
                resolving = true
                nsdManager.resolveService(service, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                        viewModelScope.launch {
                            log("resolve failed: ${service.serviceName}, code=$errorCode")
                            resolving = false
                            resolveNext()
                        }
                    }

                    override fun onServiceResolved(serviceInfo: NsdServiceInfo) {
                        viewModelScope.launch {
                            if (services[service.serviceName] === service) addResolvedComputer(serviceInfo)
                            resolving = false
                            resolveNext()
                        }
                    }
                })
                return
            } catch (e: Exception) {
                resolving = false
                log("resolve failed: ${e.message}")
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun addResolvedComputer(service: NsdServiceInfo) {
        val host = if (Build.VERSION.SDK_INT >= 34) {
            (service.hostAddresses.firstOrNull { it is Inet4Address } ?: service.hostAddresses.firstOrNull())
        } else service.host
        val address = host?.hostAddress ?: return
        if (service.port !in 1..65535) return
        val advertisedName = service.attributes["name"]?.toString(Charsets.UTF_8).orEmpty()
        val hostName = if (Build.VERSION.SDK_INT >= 36 && service.serviceName.startsWith("TextSync Server")) {
            service.hostname?.substringBefore('.')
        } else null
        val computer = SyncComputer(
            advertisedName.ifBlank { hostName ?: service.serviceName }, address, service.port, service.serviceName,
        )
        discovered[service.serviceName] = computer
        val selected = preferences.selected
        if (preferences.autoSelect && selected == null) {
            select(computer)
        } else if (selected?.serviceId == service.serviceName && selected.id != computer.id &&
            !_uiState.value.isConnected && pendingSwitch == null
        ) {
            select(computer)
        }
        publishComputers()
    }

    fun handleInputChange(value: TextFieldValue) {
        val state = _uiState.value
        if (!state.acceptsInput) return
        _uiState.update { it.copy(inputTextField = value) }
        settleJob?.cancel()
        val wasComposing = isComposing
        isComposing = value.composition != null

        val text = value.text
        if (text != lastDraftText) {
            send(ClientMessage.Draft(text))
            lastDraftText = text
        }

        if (text.trim().isEmpty()) {
            // 用户手动清空了输入框（不是 commit 那条路径）：下一段重新开始算前缀。
            lastSegmentText = ""
            commitPolicy.reset()
            applyPendingSwitchIfReady()
            return
        }

        // composition 结束（marked text 下降沿）= 输入法认为这一段已经落定。
        // 只发 segment：电脑立刻补这一段，手机不清输入框、不记历史；
        // 最终 commit 仍由 CommitPolicy 决定。
        if (wasComposing && !isComposing) {
            sendSegmentIfNeeded(text)
        }

        scheduleCommitEvaluation(text)
        if (isComposing) {
            val sn = state.serverName
            _uiState.update {
                it.copy(
                    status = if (sn.isEmpty()) "正在同步..." else "正在同步，等待收敛 [$sn]",
                )
            }
        }
    }

    /// 把输入法刚落定的这一版发给电脑，作为增量上屏。
    /// 只发一次：文本必须以已发前缀开头且比它长；否则说明识别器回改了，跳过。
    private fun sendSegmentIfNeeded(text: String) {
        val settled = text.trim()
        if (settled.isEmpty() || settled == lastSegmentText) return
        if (lastSegmentText.isNotEmpty() && !settled.startsWith(lastSegmentText)) {
            log("segment skipped: text diverged from last segment (last=${lastSegmentText.length}, now=${settled.length})")
            return
        }

        lastSegmentText = settled
        log("segment sent: length=${settled.length}")
        send(ClientMessage.Segment(settled))
    }

    fun resubmitHistoryItem(text: String) {
        if (!_uiState.value.isConnected || pendingSwitch != null) return
        sendCommit(text)
        val sn = _uiState.value.serverName
        _uiState.update {
            it.copy(
                status = if (sn.isEmpty()) "已重新同步" else "已重新同步到电脑 [$sn]",
            )
        }
    }

    /**
     * 问策略：这段文字还要安静多久才敢当定稿提交。
     *
     * 注意这里**不再有用户可调的秒数**：等待时长由 [CommitPolicy] 按本人/本识别器的
     * 吐字节奏算出来。排了新任务就取消旧的，等价于「每次变化都重新计时」。
     */
    private fun scheduleCommitEvaluation(text: String) {
        val timing = commitPolicy.observe(
            text = text,
            hasMarkedText = isComposing,
            now = System.nanoTime() / 1_000_000_000.0,
        )

        if (timing !is CommitPolicy.Timing.After) return

        settleJob = viewModelScope.launch {
            delay((timing.seconds * 1000).toLong())
            evaluateSettledText(text)
        }
    }

    private fun evaluateSettledText(text: String) {
        val settled = text.trim()
        if (settled.isEmpty()) return
        val current = _uiState.value.inputTextField.text.trim()
        if (settled != current) return
        // 排了任务之后用户又接着说（输入法重新进了组字）：这一版不是定稿。
        // 收敛时还会有一次输入变化，那次会重新排。
        if (isComposing) return

        val now = System.nanoTime() / 1_000_000_000.0
        commitPolicy.commit(settled, now)
        // 学到的倍数跟着提交一起落盘：下次启动接着用，不必从头学一遍。
        prefs.edit()
            .putFloat(KEY_COMMIT_POLICY_MULTIPLIER, commitPolicy.multiplier.toFloat())
            .apply()
        appendToHistory(settled)
        sendCommit(settled)
        lastDraftText = ""
        lastSegmentText = ""
        val sn = _uiState.value.serverName
        _uiState.update {
            it.copy(
                inputTextField = TextFieldValue(""),
                status = if (sn.isEmpty()) "已同步" else "已同步到电脑 [$sn]",
            )
        }
        applyPendingSwitchIfReady()
        publishComputers()
    }

    private fun appendToHistory(text: String) {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return
        _uiState.update { state ->
            val list = state.inputHistory.toMutableList()
            if (list.firstOrNull() == trimmed) return@update state
            list.add(0, trimmed)
            while (list.size > 20) {
                list.removeAt(list.lastIndex)
            }
            state.copy(inputHistory = list)
        }
    }

    private fun connect(computer: SyncComputer) {
        reconnectJob?.cancel()
        disconnect("正在连接电脑…")
        val session = Connection()
        connection = session
        publishComputers()
        session.timeout = viewModelScope.launch {
            delay(10_000)
            if (connection === session) connectionFailed("等待电脑响应超时")
        }
        session.job = viewModelScope.launch(Dispatchers.IO) {
            try {
                val socket = session.socket
                socket.connect(InetSocketAddress(computer.host, computer.port), 10_000)
                socket.tcpNoDelay = true
                val output = socket.getOutputStream()
                fun write(message: ClientMessage) {
                    output.write((encodeClientMessage(message) + "\n").toByteArray(Charsets.UTF_8))
                    output.flush()
                }

                write(connectMessage())
                coroutineScope {
                    val sender = launch {
                        try {
                            for (message in session.outgoing) {
                                write(message)
                            }
                        } catch (e: Exception) {
                            // Closing the socket unblocks the reader when the writer fails.
                            runCatching { socket.close() }
                            throw e
                        }
                    }
                    try {
                        val reader = socket.getInputStream().bufferedReader()
                        while (true) {
                            val line = reader.readLine() ?: break
                            if (line.isNotBlank()) withContext(Dispatchers.Main) {
                                if (connection === session) handleServerLine(line, session)
                            }
                        }
                    } finally {
                        sender.cancel()
                        runCatching { socket.close() }
                    }
                }
                withContext(Dispatchers.Main) {
                    if (connection === session) connectionFailed("连接已结束")
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                withContext(Dispatchers.Main) {
                    if (connection === session) connectionFailed(e.message ?: e.javaClass.simpleName)
                }
            }
        }
    }

    private fun connectMessage(): ClientMessage.Connect {
        val app = getApplication<Application>()
        val id = Settings.Secure.getString(app.contentResolver, Settings.Secure.ANDROID_ID) ?: "unknown"
        return ClientMessage.Connect(
            DeviceInfo(id, "${Build.MANUFACTURER} ${Build.MODEL}".trim(), Build.MODEL, "Android", Build.VERSION.RELEASE),
        )
    }

    private fun sendCommit(text: String) {
        if (send(ClientMessage.Commit(text))) commitsInFlight++
    }

    private fun send(message: ClientMessage): Boolean =
        connection?.outgoing?.trySend(message)?.isSuccess == true

    private fun handleServerLine(line: String, session: Connection) {
        try {
            when (val message = parseServerMessage(line)) {
                is ServerMessage.Hello -> reportedServerName = message.serverName
                ServerMessage.Ack -> {
                    val selected = preferences.selected
                    val serverName = reportedServerName
                    if (!_uiState.value.isConnected && selected != null && serverName != null) {
                        session.timeout?.cancel()
                        session.connectedAtMs = SystemClock.elapsedRealtime()
                        val saved = preferences.saved.firstOrNull { it.id == selected.id }
                        if (saved == null && serverName.isNotEmpty()) {
                            preferences = preferences.copy(selected = selected.copy(name = serverName))
                            persistComputers()
                        }
                        _uiState.update {
                            it.copy(
                                isConnected = true,
                                serverName = saved?.name.orEmpty().ifEmpty { serverName },
                                serverAddress = selected.address,
                                status = "已连接，等待输入",
                            )
                        }
                    } else if (commitsInFlight > 0) {
                        commitsInFlight--
                        applyPendingSwitchIfReady()
                    }
                    publishComputers()
                }
                is ServerMessage.Error -> _uiState.update { it.copy(status = "服务器错误：${message.message}") }
            }
        } catch (_: Exception) {
            _uiState.update { it.copy(status = "收到无法识别的服务器消息") }
        }
    }

    private fun disconnect(reason: String) {
        settleJob?.cancel()
        val previous = connection
        connection = null
        previous?.timeout?.cancel()
        previous?.outgoing?.cancel()
        previous?.job?.cancel()
        runCatching { previous?.socket?.close() }
        commitsInFlight = 0
        switchTimeout?.cancel()
        switchTimeout = null
        reportedServerName = null
        lastDraftText = ""
        lastSegmentText = ""
        isComposing = false
        commitPolicy.reset()
        _uiState.update {
            it.copy(status = reason, isConnected = false, serverName = "", serverAddress = "", acceptsInput = false)
        }
        publishComputers()
    }

    private fun connectionFailed(reason: String) {
        val connectedAt = connection?.connectedAtMs
        if (connectedAt != null && SystemClock.elapsedRealtime() - connectedAt >= 3_000) reconnectAttempt = 0
        val wait = reconnectDelaysMs[reconnectAttempt]
        reconnectAttempt = minOf(reconnectAttempt + 1, reconnectDelaysMs.lastIndex)
        disconnect("连接失败：$reason")
        if (pendingSwitch != null) {
            applyPendingSwitchIfReady()
            return
        }
        val selected = preferences.selected ?: return
        val latest = discovered[selected.serviceId]
        if (latest != null && latest.id != selected.id) {
            select(latest)
            return
        }
        reconnectJob?.cancel()
        reconnectJob = viewModelScope.launch {
            delay(wait)
            if (preferences.selected?.id == selected.id) connect(selected)
        }
    }

    override fun onCleared() {
        stopDiscovery()
        reconnectJob?.cancel()
        disconnect("请选择同步电脑")
        super.onCleared()
    }

    private fun log(message: String) {
        Log.d(TAG, message)
    }
}
