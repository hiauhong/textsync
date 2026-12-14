package com.hiauhong.textsync.ui.theme

import androidx.compose.ui.graphics.Color

// TextSync 品牌配色。主色取蓝，与 Apple / Windows 两端的系统强调色保持同一视觉语言。
// Android 12+ 默认走系统动态取色（见 Theme.kt），这里是非动态取色时的回退方案。

val BluePrimaryLight = Color(0xFF0061A4)
val BlueOnPrimaryLight = Color(0xFFFFFFFF)
val BluePrimaryContainerLight = Color(0xFFD1E4FF)
val BlueOnPrimaryContainerLight = Color(0xFF001D36)

val TealSecondaryLight = Color(0xFF00696E)
val TealOnSecondaryLight = Color(0xFFFFFFFF)
val TealSecondaryContainerLight = Color(0xFFCCE8EA)
val TealOnSecondaryContainerLight = Color(0xFF002022)

val SurfaceLight = Color(0xFFFDFBFF)
val OnSurfaceLight = Color(0xFF1A1C1E)
val SurfaceContainerLight = Color(0xFFF0F3F9)
val SurfaceContainerHighLight = Color(0xFFE9EDF4)
val OnSurfaceVariantLight = Color(0xFF42474E)
val OutlineLight = Color(0xFF72777F)

val BluePrimaryDark = Color(0xFF9ECAFF)
val BlueOnPrimaryDark = Color(0xFF003258)
val BluePrimaryContainerDark = Color(0xFF00497D)
val BlueOnPrimaryContainerDark = Color(0xFFD1E4FF)

val TealSecondaryDark = Color(0xFFB0CCCE)
val TealOnSecondaryDark = Color(0xFF00373A)
val TealSecondaryContainerDark = Color(0xFF004F53)
val TealOnSecondaryContainerDark = Color(0xFFCCE8EA)

val SurfaceDark = Color(0xFF1A1C1E)
val OnSurfaceDark = Color(0xFFE2E2E6)
val SurfaceContainerDark = Color(0xFF1E2125)
val SurfaceContainerHighDark = Color(0xFF282B2F)
val OnSurfaceVariantDark = Color(0xFFC2C7CF)
val OutlineDark = Color(0xFF8C9199)

// 状态色：已连接。
val ConnectedGreenLight = Color(0xFF2E7D32)
val ConnectedGreenDark = Color(0xFF7ED684)
