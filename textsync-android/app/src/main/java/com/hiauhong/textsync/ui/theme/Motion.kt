package com.hiauhong.textsync.ui.theme

import androidx.compose.animation.core.FiniteAnimationSpec
import androidx.compose.animation.core.LinearOutSlowInEasing
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween

/**
 * Material 3 Expressive 的「空间位移 / 淡入淡出」两套动效曲线。
 *
 * 稳定版 material3（1.4.0）把 `MotionScheme` 标成了 internal，只有 1.5.0-alpha 才公开，
 * 所以这里用等价的 spring / tween 参数复刻 expressive motion：
 * 位移用回弹感更强的低阻尼 spring，透明度变化用短促的 easing 曲线。
 */
object TextSyncMotion {

    /** 位置、尺寸这类空间变化：带回弹。 */
    fun <T> spatial(): FiniteAnimationSpec<T> = spring(
        dampingRatio = 0.6f,
        stiffness = Spring.StiffnessMediumLow,
    )

    /** 颜色、透明度这类效果变化：快速收敛，不抢戏。 */
    fun <T> effects(): FiniteAnimationSpec<T> = tween(
        durationMillis = 180,
        easing = LinearOutSlowInEasing,
    )
}
