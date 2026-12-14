package com.hiauhong.textsync.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.hiauhong.textsync.text.ComputerRow
import com.hiauhong.textsync.text.SyncComputer

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ComputerPicker(
    computers: List<ComputerRow>,
    onSelect: (SyncComputer) -> Unit,
    onDismiss: () -> Unit,
) {
    ModalBottomSheet(onDismissRequest = onDismiss) {
        SheetHeader("选择同步电脑", "取消", onDismiss)
        LazyColumn(contentPadding = PaddingValues(start = 24.dp, end = 24.dp, bottom = 24.dp)) {
            if (computers.isEmpty()) {
                item { SheetHint("还没有可选的电脑，可在设置中添加设备。") }
            }
            items(computers, key = { it.computer.id }) { entry ->
                DeviceDetails(
                    entry,
                    Modifier
                        .fillMaxWidth()
                        .clickable(role = Role.Button) { onSelect(entry.computer) }
                        .semantics { selected = entry.isSelected }
                        .padding(vertical = 8.dp),
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ComputerSettings(
    computers: List<ComputerRow>,
    onSave: (SyncComputer, SyncComputer?) -> Unit,
    onRemove: (SyncComputer) -> Unit,
    onDismiss: () -> Unit,
) {
    var editor by remember { mutableStateOf<Editor?>(null) }
    val saved = computers.filter { it.saved }
    val discovered = computers.filter { !it.saved && it.discovered }
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
    ) {
        SheetHeader("设置", "完成", onDismiss)
        LazyColumn(contentPadding = PaddingValues(start = 24.dp, end = 24.dp, bottom = 24.dp)) {
            item { DeviceSectionTitle("已保存设备") }
            if (saved.isEmpty()) {
                item { SheetHint("还没有保存的设备，可手动添加或保存发现的电脑。") }
            }
            items(saved, key = { it.computer.id }) { entry ->
                DeviceDetails(
                    entry,
                    Modifier
                        .fillMaxWidth()
                        .clickable(role = Role.Button) { editor = Editor(entry.savedEntry) }
                        .padding(vertical = 8.dp),
                )
            }
            item {
                TextButton(onClick = { editor = Editor(null) }) { Text("添加设备") }
                DeviceSectionTitle("发现的电脑")
            }
            if (discovered.isEmpty()) item { SheetHint("暂无可保存的电脑。") }
            items(discovered, key = { it.computer.id }) { entry ->
                Row(
                    Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    DeviceDetails(entry, Modifier.weight(1f).padding(vertical = 8.dp))
                    TextButton(
                        onClick = { onSave(entry.computer, null) },
                    ) { Text("保存") }
                }
            }
        }
    }

    editor?.let { current ->
        ComputerEditor(
            original = current.original,
            saved = saved,
            onSave = { device ->
                onSave(device, current.original)
                editor = null
            },
            onRemove = { device ->
                onRemove(device)
                editor = null
            },
            onDismiss = { editor = null },
        )
    }
}

private data class Editor(val original: SyncComputer?)

@Composable
private fun SheetHeader(title: String, action: String, onAction: () -> Unit) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 24.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(title, style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f))
        TextButton(onClick = onAction) { Text(action) }
    }
}

@Composable
private fun DeviceSectionTitle(title: String) {
    Text(
        title,
        style = MaterialTheme.typography.titleSmall,
        color = MaterialTheme.colorScheme.primary,
        modifier = Modifier.padding(top = 16.dp, bottom = 8.dp),
    )
}

@Composable
private fun SheetHint(text: String) {
    Text(
        text,
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.padding(vertical = 8.dp),
    )
}

@Composable
private fun DeviceDetails(entry: ComputerRow, modifier: Modifier = Modifier) {
    Column(
        modifier.heightIn(min = 48.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp, Alignment.CenterVertically),
    ) {
        Text(entry.computer.title, style = MaterialTheme.typography.bodyLarge)
        if (entry.computer.name.isNotEmpty()) {
            Text(
                entry.computer.address,
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Text(entry.status, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun ComputerEditor(
    original: SyncComputer?,
    saved: List<ComputerRow>,
    onSave: (SyncComputer) -> Unit,
    onRemove: (SyncComputer) -> Unit,
    onDismiss: () -> Unit,
) {
    var name by remember { mutableStateOf(original?.name.orEmpty()) }
    var host by remember { mutableStateOf(original?.host.orEmpty()) }
    var port by remember { mutableStateOf((original?.port ?: 8765).toString()) }
    var hostError by remember { mutableStateOf("") }
    var portError by remember { mutableStateOf("") }
    var confirmingDelete by remember { mutableStateOf(false) }

    if (confirmingDelete && original != null) {
        AlertDialog(
            onDismissRequest = { confirmingDelete = false },
            title = { Text("删除设备？") },
            confirmButton = {
                TextButton(onClick = { onRemove(original) }) {
                    Text("删除设备", color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmingDelete = false }) { Text("取消") }
            },
        )
    } else {
        AlertDialog(
            onDismissRequest = onDismiss,
            title = { Text(if (original == null) "添加设备" else "编辑设备") },
            text = {
                Column(
                    modifier = Modifier.verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    OutlinedTextField(
                        value = name,
                        onValueChange = { name = it },
                        label = { Text("设备名称（选填）") },
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Next),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = host,
                        onValueChange = {
                            host = it
                            hostError = ""
                        },
                        label = { Text("服务器地址") },
                        supportingText = if (hostError.isEmpty()) null else ({ Text(hostError) }),
                        isError = hostError.isNotEmpty(),
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Next),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = port,
                        onValueChange = {
                            port = it
                            portError = ""
                            hostError = ""
                        },
                        label = { Text("端口（默认 8765）") },
                        supportingText = if (portError.isEmpty()) null else ({ Text(portError) }),
                        isError = portError.isNotEmpty(),
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number, imeAction = ImeAction.Done),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    if (original != null) {
                        TextButton(onClick = { confirmingDelete = true }) {
                            Text("删除设备", color = MaterialTheme.colorScheme.error)
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    val address = SyncComputer.hostInput(host)
                    val number = port.trim().toIntOrNull()
                    hostError = if (address.isEmpty()) "请填服务器地址" else ""
                    portError = if (number == null || number !in 1..65535) "端口要填 1–65535 的数字" else ""
                    if (hostError.isEmpty() && portError.isEmpty() && number != null) {
                        val computer = SyncComputer(name.trim(), address, number)
                        if (saved.any { it.computer.id == computer.id && it.computer.id != original?.id }) {
                            hostError = "这个地址和端口已保存"
                        } else {
                            onSave(computer)
                        }
                    }
                }) { Text("保存") }
            },
            dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
        )
    }
}
