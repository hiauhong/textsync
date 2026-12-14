package com.hiauhong.textsync.ui

import android.app.Application
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.KeyboardArrowDown
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.Warning
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.hiauhong.textsync.text.TextSyncUiState
import com.hiauhong.textsync.text.TextSyncViewModel
import com.hiauhong.textsync.ui.theme.ConnectedGreenDark
import com.hiauhong.textsync.ui.theme.ConnectedGreenLight
import com.hiauhong.textsync.ui.theme.TextSyncMotion
import kotlinx.coroutines.delay

/**
 * 连接阶段：把 `status` 文案收敛成可枚举状态，用来驱动配色、图标与动效。
 * 只做只读派生，不改变 ViewModel 的连接与提交逻辑。
 */
private enum class ConnectionPhase { Searching, Connecting, Connected, Unavailable }

private fun phaseOf(state: TextSyncUiState): ConnectionPhase = when {
    state.isConnected -> ConnectionPhase.Connected
    state.status.contains("失败") || state.status.contains("无法") || state.status.contains("未找到") ->
        ConnectionPhase.Unavailable
    state.status.startsWith("正在连接") -> ConnectionPhase.Connecting
    else -> ConnectionPhase.Searching
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun TextSyncScreen() {
    val application = LocalContext.current.applicationContext as Application
    val viewModel: TextSyncViewModel = viewModel(
        factory = ViewModelProvider.AndroidViewModelFactory.getInstance(application),
    )
    val uiState by viewModel.uiState.collectAsStateWithLifecycle()
    val focusRequester = remember { FocusRequester() }
    val keyboardController = LocalSoftwareKeyboardController.current
    var showSettings by remember { mutableStateOf(false) }
    var showComputers by remember { mutableStateOf(false) }

    LaunchedEffect(Unit) {
        delay(500)
        viewModel.startBrowsing()
    }

    LaunchedEffect(uiState.isConnected, showSettings, showComputers) {
        if (!uiState.isConnected || showSettings || showComputers) return@LaunchedEffect
        // 输入框在连上之前是 disabled 的，禁用状态下拿不到焦点。
        // 而且 requestFocus() 紧接 show() 时键盘经常出不来 —— 必须等焦点落地再叫键盘。
        delay(400)
        // 节点还没挂到树上时 requestFocus 会抛异常，包一层免得一连上就崩
        runCatching { focusRequester.requestFocus() }
        delay(250)
        keyboardController?.show()
    }

    val listState = rememberLazyListState()

    Scaffold(
        topBar = {
            // 用单行 TopAppBar 而不是 LargeTopAppBar：
            // LargeTopAppBar 是两行式的（按钮一行、标题另起一行，滚动才收起），
            // 标题和右上角按钮不同排，跟 iOS / Mac / Windows 三端也对不上。
            TopAppBar(
                title = {
                    Text(
                        text = "TextSync",
                        fontWeight = FontWeight.SemiBold,
                    )
                },
                actions = {
                    IconButton(onClick = { viewModel.startBrowsing(refresh = true) }) {
                        Icon(Icons.Rounded.Refresh, contentDescription = "重新搜索电脑")
                    }
                    IconButton(onClick = {
                        // 连上后输入框会自动聚焦、键盘是开着的；此时弹 sheet，键盘的收放动画
                        // 会和 sheet 的滑动动画抢时间轴，看起来就是"卡一下才出来"。
                        // 先主动收掉键盘，sheet 就能干净地滑上来。
                        keyboardController?.hide()
                        showSettings = true
                    }) {
                        Icon(Icons.Rounded.Settings, contentDescription = "设置")
                    }
                },
            )
        },
    ) { paddingValues ->
        // 状态卡固定在顶部（不放进 LazyColumn），与 iOS / Mac / Windows 的
        // "顶部固定状态区" 布局保持一致，滚动时也始终看得到连接状态。
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(paddingValues),
        ) {
            StatusCard(
                state = uiState,
                onRetry = { viewModel.startBrowsing(refresh = true) },
                onPickComputer = {
                    keyboardController?.hide()
                    showComputers = true
                },
                modifier = Modifier.padding(horizontal = 20.dp, vertical = 12.dp),
            )

            LazyColumn(
                state = listState,
                modifier = Modifier.fillMaxSize(),
                contentPadding = PaddingValues(start = 20.dp, end = 20.dp, top = 4.dp, bottom = 32.dp),
                verticalArrangement = Arrangement.spacedBy(20.dp),
            ) {
                item {
                    PreviewCard(
                        state = uiState,
                        focusRequester = focusRequester,
                        onValueChange = { viewModel.handleInputChange(it) },
                    )
                }

                item {
                    SectionHeader(
                        title = "历史记录",
                        trailing = if (uiState.inputHistory.isEmpty()) null else "轻点可重新同步",
                    )
                }

                if (uiState.inputHistory.isEmpty()) {
                    item { EmptyHistoryCard() }
                } else {
                    items(uiState.inputHistory) { item ->
                        HistoryCard(
                            text = item,
                            onClick = { viewModel.resubmitHistoryItem(item) },
                            modifier = Modifier.animateItem(placementSpec = TextSyncMotion.spatial()),
                        )
                    }
                }
            }
        }
    }

    if (showSettings) {
        ComputerSettings(
            computers = uiState.computers,
            onDismiss = { showSettings = false },
            onSave = viewModel::save,
            onRemove = viewModel::remove,
        )
    }
    if (showComputers) {
        ComputerPicker(
            computers = uiState.computers,
            onDismiss = { showComputers = false },
            onSelect = {
                viewModel.select(it)
                showComputers = false
            },
        )
    }
}

// MARK: - 连接状态

@Composable
private fun StatusCard(
    state: TextSyncUiState,
    onRetry: () -> Unit,
    onPickComputer: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val phase = phaseOf(state)
    val containerColor by animateColorAsState(
        targetValue = when (phase) {
            ConnectionPhase.Connected -> MaterialTheme.colorScheme.primaryContainer
            ConnectionPhase.Unavailable -> MaterialTheme.colorScheme.errorContainer
            else -> MaterialTheme.colorScheme.surfaceContainerHigh
        },
        animationSpec = TextSyncMotion.effects(),
        label = "statusContainer",
    )

    Surface(
        shape = MaterialTheme.shapes.large,
        color = containerColor,
        modifier = modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 18.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Row(
                modifier = Modifier.weight(1f)
                    .clickable(onClickLabel = "选择同步电脑", role = Role.Button, onClick = onPickComputer)
                    .heightIn(min = 48.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                StatusIndicator(phase = phase)
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Text(
                        text = if (state.status == "请选择同步电脑") state.status else statusTitle(phase),
                        style = MaterialTheme.typography.titleMedium,
                    )
                    StatusSubtitle(state, phase)
                }
                Icon(Icons.Rounded.KeyboardArrowDown, contentDescription = null)
            }

            if (phase == ConnectionPhase.Unavailable) {
                TextButton(onClick = onRetry) {
                    Text("重试")
                }
            }
        }
    }
}

@Composable
private fun StatusSubtitle(state: TextSyncUiState, phase: ConnectionPhase) {
    val style = MaterialTheme.typography.bodySmall
    val color = MaterialTheme.colorScheme.onSurfaceVariant
    if (!state.switchQueued && phase == ConnectionPhase.Connected &&
        !state.status.startsWith("已同步") && state.serverName.isNotEmpty() && state.serverAddress.length < 23
    ) {
        Row {
            Text(
                state.serverName,
                style = style,
                color = color,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f, fill = false),
            )
            Text("（${state.serverAddress}）", style = style, color = color, maxLines = 1, softWrap = false)
        }
    } else {
        Text(
            if (state.switchQueued) "当前文本提交后切换" else statusDetail(phase, state),
            style = style,
            color = color,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

@Composable
private fun StatusIndicator(phase: ConnectionPhase) {
    val connectedColor = if (isSystemInDarkTheme()) ConnectedGreenDark else ConnectedGreenLight

    Box(modifier = Modifier.size(28.dp), contentAlignment = Alignment.Center) {
        when (phase) {
            ConnectionPhase.Connected -> Icon(
                imageVector = Icons.Rounded.CheckCircle,
                contentDescription = null,
                tint = connectedColor,
                modifier = Modifier.size(24.dp),
            )

            // Searching 和 Connecting 共用同一个指示器：两者都是「还没连上」的临时态，
            // NSD 回调会让它们快速往复切换，一换图标看起来就像在抽搐。
            ConnectionPhase.Searching, ConnectionPhase.Connecting -> WaveformBars(
                active = true,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

            ConnectionPhase.Unavailable -> Icon(
                imageVector = Icons.Rounded.Warning,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onErrorContainer,
                modifier = Modifier.size(22.dp),
            )
        }
    }
}

private fun statusTitle(phase: ConnectionPhase): String = when (phase) {
    ConnectionPhase.Connected -> "已连接到电脑"
    ConnectionPhase.Connecting -> "正在连接"
    ConnectionPhase.Searching -> "正在搜索电脑"
    // 与 iOS 保持一致：失败原因和重试倒计时都放在副标题里，标题只有这一种
    ConnectionPhase.Unavailable -> "未找到电脑"
}

private fun statusDetail(phase: ConnectionPhase, state: TextSyncUiState): String = when (phase) {
    // 标题已经是「已连接到电脑」，副标题就放「设备名（IP:端口）」——
    // 地址以前只在设置面板里能看到，但「到底连到哪台机器」是说话前最想确认的信息，
    // 放到首页比藏在设置里有用得多（跟 iOS 保持一致）。刚同步完时会短暂显示
    // 「已同步到电脑 […]」作为反馈。
    ConnectionPhase.Connected -> when {
        state.status.startsWith("已同步") -> state.status
        else -> connectedDetail(state)
    }

    ConnectionPhase.Connecting -> "已发现电脑，正在建立连接"
    ConnectionPhase.Searching -> if (state.status == "请选择同步电脑") "轻点选择电脑" else "确保手机与电脑处于同一局域网"
    // 直接把真实原因显示出来（含退避倒计时）。
    // 这里以前是一句写死的「请确认电脑端已启动」—— 真正的失败原因
    // （Connection refused / 解析失败 / …）被丢掉了，用户根本不知道错在哪。
    ConnectionPhase.Unavailable -> state.status
}

/** 连上以后副标题显示「设备名（IP:端口）」；缺哪一半就只显示另一半（跟 iOS 一致）。 */
private fun connectedDetail(state: TextSyncUiState): String = when {
    state.serverName.isEmpty() -> state.serverAddress.ifEmpty { state.status }
    state.serverAddress.isEmpty() -> state.serverName
    else -> "${state.serverName}（${state.serverAddress}）"
}

/**
 * 语音波形装饰：四根高低起伏的圆角竖条，纯 Canvas 之外的轻量实现，不引入图标依赖。
 */
@Composable
private fun WaveformBars(active: Boolean, color: Color) {
    val transition = rememberInfiniteTransition(label = "waveform")

    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        repeat(4) { index ->
            val fraction by transition.animateFloat(
                initialValue = 0.3f,
                targetValue = 1f,
                animationSpec = infiniteRepeatable(
                    animation = tween(durationMillis = 520 + index * 110, easing = LinearEasing),
                    repeatMode = RepeatMode.Reverse,
                ),
                label = "bar$index",
            )
            val heightFraction = if (active) fraction else 0.35f
            Box(
                modifier = Modifier
                    .width(3.dp)
                    .height((16f * heightFraction).dp)
                    .clip(CircleShape)
                    .background(color),
            )
        }
    }
}

// MARK: - 实时预览

@Composable
private fun PreviewCard(
    state: TextSyncUiState,
    focusRequester: FocusRequester,
    onValueChange: (TextFieldValue) -> Unit,
) {
    // 聆听中（输入法有未上屏的候选）底色轻轻偏向强调色 —— 跟 iOS 预览卡聆听时的淡色玻璃对应，
    // 一眼能看出「字正在往电脑走」。
    val isListening = state.inputTextField.composition != null
    val containerColor by animateColorAsState(
        targetValue = if (isListening) {
            MaterialTheme.colorScheme.secondaryContainer
        } else {
            MaterialTheme.colorScheme.surfaceContainerHigh
        },
        animationSpec = TextSyncMotion.effects(),
        label = "previewContainer",
    )

    Surface(
        shape = MaterialTheme.shapes.large,
        color = containerColor,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                WaveformBars(active = state.isConnected, color = MaterialTheme.colorScheme.primary)
                Text(
                    text = "正在同步",
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )

                // 正在拼字（输入法还有未上屏的候选）→ 跟 iOS 的「聆听中」标记对齐
                if (isListening) {
                    Box(modifier = Modifier.weight(1f))
                    Text(
                        text = "聆听中",
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.primary,
                        modifier = Modifier
                            .background(
                                color = MaterialTheme.colorScheme.primary.copy(alpha = 0.12f),
                                shape = CircleShape,
                            )
                            .padding(horizontal = 10.dp, vertical = 4.dp),
                    )
                }
            }

            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 96.dp),
            ) {
                TextField(
                    value = state.inputTextField,
                    onValueChange = onValueChange,
                    enabled = state.acceptsInput,
                    modifier = Modifier
                        .fillMaxWidth()
                        .focusRequester(focusRequester),
                    colors = TextFieldDefaults.colors(
                        focusedContainerColor = Color.Transparent,
                        unfocusedContainerColor = Color.Transparent,
                        disabledContainerColor = Color.Transparent,
                        focusedIndicatorColor = Color.Transparent,
                        unfocusedIndicatorColor = Color.Transparent,
                        disabledIndicatorColor = Color.Transparent,
                    ),
                    textStyle = MaterialTheme.typography.bodyLarge.copy(
                        fontSize = 22.sp,
                        fontWeight = FontWeight.Medium,
                    ),
                    placeholder = {
                        Text(
                            text = if (state.isConnected) "语音输入的内容会显示在这里…" else "请先连接电脑",
                            fontSize = 20.sp,
                            color = MaterialTheme.colorScheme.outline,
                        )
                    },
                )
            }
        }
    }
}

/** 设置面板里的小节标题：用强调色的 titleSmall，跟下面的控件标签（labelLarge）拉开层级。 */
@Composable
private fun SectionHeader(title: String, trailing: String?) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(
            text = title,
            style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        if (trailing != null) {
            Box(modifier = Modifier.weight(1f))
            Text(
                text = trailing,
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.outline,
            )
        }
    }
}

@Composable
private fun EmptyHistoryCard() {
    Surface(
        shape = MaterialTheme.shapes.medium,
        color = MaterialTheme.colorScheme.surfaceContainer,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp, vertical = 36.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(
                text = "还没有同步记录",
                style = MaterialTheme.typography.titleMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Text(
                text = "连接电脑后，说出的内容会自动出现在这里",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.outline,
                textAlign = TextAlign.Center,
            )
        }
    }
}

@Composable
private fun HistoryCard(text: String, onClick: () -> Unit, modifier: Modifier = Modifier) {
    Surface(
        shape = MaterialTheme.shapes.medium,
        color = MaterialTheme.colorScheme.surfaceContainer,
        modifier = modifier
            .fillMaxWidth()
            .clip(MaterialTheme.shapes.medium)
            .clickable(onClick = onClick),
    ) {
        Row(
            modifier = Modifier.padding(16.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Icon(
                imageVector = Icons.AutoMirrored.Rounded.Send,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier
                    .padding(top = 2.dp)
                    .size(18.dp),
            )
            Text(
                text = text,
                style = MaterialTheme.typography.bodyLarge,
                modifier = Modifier.weight(1f),
            )
        }
    }
}
