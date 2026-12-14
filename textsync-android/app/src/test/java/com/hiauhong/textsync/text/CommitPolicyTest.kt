package com.hiauhong.textsync.text

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [CommitPolicy] 的离线轨迹测试 —— 跟 iOS 端 `textsync-ios/CommitPolicyTests/main.swift`
 * 是同一套用例。
 *
 * 为什么值得存在：自适应提交最大的问题就是「没法验证」。以前那个秒数滑块，用户只能改完
 * 再口述一句长难句去感觉；换成自适应之后如果还是只能靠感觉，那只是把同一个毛病藏进了
 * 代码里。这里把「说话/识别器吐字」抽象成脚本化的时间轨迹，直接断言提交时刻。
 *
 * 跑法：`cd textsync-android && ./gradlew testDebugUnitTest`
 *
 * 两端一起改常量时，这边的用例和 Swift 那边都要过；只有一端过就是行为不一致。
 */
class CommitPolicyTest {

    /** 把轨迹喂给策略，并在到点时复核后提交（复核逻辑与线上 ViewModel 保持一致）。 */
    private class Simulator(initialPolicy: CommitPolicy = CommitPolicy()) {
        private val policy = initialPolicy
        val commits = mutableListOf<Pair<String, Double>>()
        val committedText: String get() = commits.joinToString("") { it.first }

        /** 策略当前学到的「停顿容忍度」倍数（断言学习效果用）。 */
        val multiplier: Double get() = policy.multiplier

        private var inputText = ""
        private var isComposing = false
        private var pending: Pair<Double, String>? = null

        /** 报告一次输入变化。会先把时间推进到这一刻，途中到点的提交照常触发。 */
        fun type(text: String, composing: Boolean = false, at: Double) {
            advanceTo(at)
            inputText = text
            isComposing = composing
            val timing = policy.observe(text, composing, at)
            pending = if (timing is CommitPolicy.Timing.After) (at + timing.seconds) to text else null
        }

        fun advanceTo(t: Double) {
            while (true) {
                val current = pending ?: return
                if (current.first > t) return
                pending = null
                if (current.second == inputText && !isComposing && current.second.trim().isNotEmpty()) {
                    commits.add(current.second to current.first)
                    inputText = ""
                    isComposing = false
                    // 跟真实 ViewModel 一致：走 commit(...)，让「误切」这条路也被测到。
                    policy.commit(current.second, current.first)
                }
            }
        }

        fun delayAfter(lastInputAt: Double): Double = commits.first().second - lastInputAt
    }

    @Test
    fun `快节奏加句末标点 标点一到就尽快提交`() {
        val sim = Simulator()
        sim.type("你好", at = 0.0)
        sim.type("你好我", at = 0.2)
        sim.type("你好我是", at = 0.4)
        sim.type("你好我是小明。", at = 0.6)
        sim.advanceTo(3.0)

        assertEquals("整句一次提交", 1, sim.commits.size)
        assertEquals("提交内容完整", "你好我是小明。", sim.commits.first().first)
        assertEquals(
            "最后那次更新之后只等标点窗口",
            CommitPolicy.PUNCTUATION_WAIT,
            sim.delayAfter(0.6),
            0.001,
        )
    }

    @Test
    fun `无标点 按节奏放大 但节奏再快也不许回到 0_5 秒`() {
        // 吐字很密（0.2 秒一次）：节奏算出来只有 0.5 秒，被 MIN_WAIT 兜住。
        // **这一条是用户实测反馈「太快了」之后的回归测试**：曾经这里就是 0.5 秒。
        val fast = Simulator()
        val fastTexts = listOf("我", "我今", "我今天", "我今天想", "我今天想说个事")
        fastTexts.forEachIndexed { index, text -> fast.type(text, at = index * 0.2) }
        fast.advanceTo(5.0)
        assertEquals("整句一次提交", 1, fast.commits.size)
        assertEquals(
            "快节奏被 MIN_WAIT 兜住（不是 0.2 × QUIET_FACTOR）",
            CommitPolicy.MIN_WAIT,
            fast.delayAfter(0.8),
            0.001,
        )

        // 吐字慢一些（0.6 秒一次）：这时节奏真的起作用，等待 = 0.6 × QUIET_FACTOR。
        val medium = Simulator()
        val mediumTexts = listOf("我", "我们", "我们下周", "我们下周开会")
        mediumTexts.forEachIndexed { index, text -> medium.type(text, at = index * 0.6) }
        medium.advanceTo(6.0)
        assertEquals("整句一次提交（慢节奏）", 1, medium.commits.size)
        assertEquals(
            "安静窗口 = 节奏 0.6s × quietFactor",
            0.6 * CommitPolicy.QUIET_FACTOR,
            medium.delayAfter(1.8),
            0.001,
        )
    }

    @Test
    fun `慢识别器 跟着放慢但不许超过上限`() {
        val sim = Simulator()
        val texts = listOf("我", "我们", "我们下周", "我们下周开会")
        texts.forEachIndexed { index, text -> sim.type(text, at = index * 0.7) }
        sim.advanceTo(6.0)

        assertEquals("半截词没有被提交出去", 1, sim.commits.size)
        assertEquals(
            "等待跟着慢节奏放大（0.7 × quietFactor）",
            0.7 * CommitPolicy.QUIET_FACTOR,
            sim.delayAfter(2.1),
            0.001,
        )
        assertTrue("明显比快节奏那一档等得久", sim.delayAfter(2.1) > CommitPolicy.MIN_WAIT)
    }

    @Test
    fun `识别器回改已有文字 惩罚性多等`() {
        val revised = Simulator()
        revised.type("我们下周开", at = 0.0)
        revised.type("我们下周五开会", at = 0.25)
        revised.advanceTo(5.0)

        val plain = Simulator()
        plain.type("我们下周开", at = 0.0)
        plain.type("我们下周开会", at = 0.25)
        plain.advanceTo(5.0)

        assertEquals("回改后一次提交", 1, revised.commits.size)
        assertTrue(
            "回改这一版等得更久（${revised.delayAfter(0.25)} > ${plain.delayAfter(0.25)}）",
            revised.delayAfter(0.25) > plain.delayAfter(0.25),
        )
        assertTrue("惩罚后也不超过 revisionMaxWait", revised.delayAfter(0.25) <= CommitPolicy.REVISION_MAX_WAIT + 0.001)
    }

    @Test
    fun `系统还在组字 一次都不许提交`() {
        val sim = Simulator()
        val texts = listOf("我", "我们", "我们下周", "我们下周开会")
        texts.forEachIndexed { index, text -> sim.type(text, composing = true, at = index * 0.3) }
        sim.advanceTo(10.0)
        assertTrue("组字 10 秒也不提交", sim.commits.isEmpty())

        sim.type("我们下周开会", at = 10.0)
        sim.advanceTo(12.0)
        assertEquals("收敛之后才提交", 1, sim.commits.size)
        assertTrue("收敛之后仍留了回改窗口", sim.delayAfter(10.0) >= CommitPolicy.MIN_WAIT - 0.001)
    }

    @Test
    fun `说到一半停下来想 允许切成两次但拼接无损`() {
        val sim = Simulator()
        sim.type("我今天", at = 0.0)
        sim.advanceTo(3.0)
        assertEquals("长停顿期间提交了前半句", 1, sim.commits.size)

        sim.type("想跟你说个事", at = 3.0)
        sim.advanceTo(6.0)
        assertEquals("后半句随后提交", 2, sim.commits.size)
        assertEquals("两次提交拼起来仍是完整一句", "我今天想跟你说个事", sim.committedText)
    }

    @Test
    fun `反复观察同一段文本 不许把提交越推越远`() {
        val policy = CommitPolicy()
        val first = policy.observe("我们下周开会", hasMarkedText = false, now = 0.0)
        assertTrue("第一次观察应给出等待时间", first is CommitPolicy.Timing.After)
        var deadline = (first as CommitPolicy.Timing.After).seconds

        for (step in 1..10) {
            val t = step * 0.05
            val next = policy.observe("我们下周开会", hasMarkedText = false, now = t)
            assertTrue("第 $step 次观察应给出等待时间", next is CommitPolicy.Timing.After)
            val newDeadline = t + (next as CommitPolicy.Timing.After).seconds
            assertTrue("第 $step 次观察没有推迟提交（$newDeadline <= $deadline）", newDeadline <= deadline + 0.001)
            deadline = newDeadline
        }
    }

    @Test
    fun `上下界 任何节奏下等待都落在 minWait 到 revisionMaxWait 之间`() {
        var lower = Double.MAX_VALUE
        var upper = 0.0
        for (gap in listOf(0.01, 0.05, 0.12, 0.3, 0.5, 0.8, 1.5, 3.0)) {
            val policy = CommitPolicy()
            policy.observe("甲", hasMarkedText = false, now = 0.0)
            val timing = policy.observe("甲乙", hasMarkedText = false, now = gap)
            assertTrue("gap=$gap 应给出等待时间", timing is CommitPolicy.Timing.After)
            val wait = (timing as CommitPolicy.Timing.After).seconds
            lower = minOf(lower, wait)
            upper = maxOf(upper, wait)
        }
        assertTrue("下界不低于 MIN_WAIT（实际 $lower）", lower >= CommitPolicy.MIN_WAIT - 0.001)
        assertTrue("常规情况不超过 MAX_WAIT（实际 $upper）", upper <= CommitPolicy.MAX_WAIT + 0.001)
        assertTrue("任何情况都不超过 REVISION_MAX_WAIT", upper <= CommitPolicy.REVISION_MAX_WAIT + 0.001)
    }

    @Test
    fun `误切学习 提交后马上又来字算误切 倍数往上推`() {
        // A. 无标点收尾 + 0.4 秒后就来字 → 误切
        val policy = CommitPolicy()
        val start = policy.multiplier
        policy.commit("我今天", 0.0)
        policy.observe("想跟你说个事", hasMarkedText = false, now = 0.4)
        assertTrue("误切把倍数推上去（$start → ${policy.multiplier}）", policy.multiplier > start)

        // B. 标点收尾的提交不该被算成误切 —— 标点本身就是「这句结束了」
        val punctuated = CommitPolicy()
        punctuated.commit("我今天想跟你说个事。", 0.0)
        punctuated.observe("明天再说", hasMarkedText = false, now = 0.4)
        assertTrue(
            "标点收尾的提交不算误切（倍数没涨）",
            punctuated.multiplier <= CommitPolicy.MIN_MULTIPLIER + 0.001,
        )

        // C. 隔了足够久才来字 → 正常收尾，倍数回落
        val settled = CommitPolicy(learnedMultiplier = 2.0)
        settled.commit("我今天", 0.0)
        settled.observe("另一个想法", hasMarkedText = false, now = 5.0)
        assertTrue("隔了很久才来字 → 倍数回落（2.00 → ${settled.multiplier}）", settled.multiplier < 2.0)

        // D. 倍数被夹在范围内，坏数据不会把窗口推到离谱
        assertEquals("超大的倍数被夹到上界", CommitPolicy.MAX_MULTIPLIER, CommitPolicy(learnedMultiplier = 99.0).multiplier, 0.001)
        assertEquals("负的倍数被夹到下界", CommitPolicy.MIN_MULTIPLIER, CommitPolicy(learnedMultiplier = -5.0).multiplier, 0.001)
    }

    @Test
    fun `误切学习 同一个 2 秒停顿 学过之后就不再被切`() {
        /** 跑一遍「说半句 → 停 2 秒想事儿 → 再说」的场景，返回被切的次数。 */
        fun pauseScenarioSplits(startingMultiplier: Double): Int {
            val sim = Simulator(CommitPolicy(learnedMultiplier = startingMultiplier))
            var t = 0.0
            var splits = 0
            repeat(4) { round ->
                val before = sim.commits.size
                sim.type("第 $round 段话", at = t)
                t += 2.0
                sim.advanceTo(t)
                if (sim.commits.size > before) splits++
            }
            return splits
        }

        val raw = pauseScenarioSplits(CommitPolicy.MIN_MULTIPLIER)
        val learned = pauseScenarioSplits(CommitPolicy.MAX_MULTIPLIER)

        assertTrue("倍数还是 1.0 时，2 秒停顿确实会被切（$raw 次）—— 用户说的「太快」就是这个", raw > 0)
        assertEquals("倍数学到顶之后，同样的 2 秒停顿一次都不切", 0, learned)
        assertTrue("学过之后被切次数严格变少", learned < raw)
    }

    @Test
    fun `提交等待受当前段信号约束`() {
        val short = CommitPolicy()
        assertEquals(CommitPolicy.Timing.After(1.2), short.observe("你好", false, 0.0))

        val stopped = CommitPolicy(learnedMultiplier = 2.5)
        assertEquals(CommitPolicy.Timing.Composing, stopped.observe("完成了。", true, 0.0))
        assertEquals(1.2, (stopped.observe("完成了。", false, 5.0) as CommitPolicy.Timing.After).seconds, 0.001)

        val ordinary = CommitPolicy(learnedMultiplier = 2.5)
        ordinary.observe("一", false, 0.0)
        assertEquals(2.4, (ordinary.observe("一件事", false, 0.8) as CommitPolicy.Timing.After).seconds, 0.001)

        val revised = CommitPolicy(learnedMultiplier = 2.5)
        revised.observe("上传这个", false, 0.0)
        assertEquals(3.0, (revised.observe("传输这个", false, 0.8) as CommitPolicy.Timing.After).seconds, 0.001)
    }

    @Test
    fun `空文本重置 下一轮从头开始`() {
        val policy = CommitPolicy()
        policy.observe("我们下周开会", hasMarkedText = false, now = 0.0)
        assertEquals("空文本不排提交", CommitPolicy.Timing.Idle, policy.observe("", hasMarkedText = false, now = 0.1))
        val next = policy.observe("新的", hasMarkedText = false, now = 0.2)
        assertTrue("新一轮仍能给出等待时间", next is CommitPolicy.Timing.After)
        assertEquals(
            "新一轮没有节奏数据时用 firstWait（不是被上一轮污染的值）",
            CommitPolicy.FIRST_WAIT,
            (next as CommitPolicy.Timing.After).seconds,
            0.001,
        )
    }
}
