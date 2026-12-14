import Foundation

// 提交策略的离线轨迹测试。
//
// 为什么要有这个：自适应提交最大的问题就是「没法验证」—— 以前那个秒数滑块，
// 用户只能改完再口述一句长难句去感觉；换成自适应之后，如果还是只能靠感觉，
// 那只是把同一个毛病藏进了代码里。所以这里把「说话/识别器吐字」抽象成
// 脚本化的时间轨迹，直接断言提交时刻。
//
// 跑法：sh textsync-ios/CommitPolicyTests/run.sh

// MARK: - 最小断言

var failures: [String] = []
var checks = 0

func check(_ condition: Bool, _ what: String) {
    checks += 1
    if condition {
        print("  ✓ \(what)")
    } else {
        print("  ✗ \(what)")
        failures.append(what)
    }
}

func checkNear(_ actual: Double, _ expected: Double, _ tolerance: Double, _ what: String) {
    check(abs(actual - expected) <= tolerance,
          "\(what)（实际 \(String(format: "%.3f", actual))，期望 \(String(format: "%.3f", expected)) ±\(tolerance)）")
}

// MARK: - 模拟器：把轨迹喂给策略，并在到点时复核后提交
//
// 复核逻辑刻意跟真实客户端保持一致（文本没变 + 不在组字），
// 否则测出来的东西和线上的行为不是一回事。

struct Simulator {
    private(set) var commits: [(text: String, at: TimeInterval)] = []
    private var policy: CommitPolicy
    private var inputText = ""
    private var isComposing = false
    private var pending: (deadline: TimeInterval, text: String)?
    private var now: TimeInterval = 0

    init(policy: CommitPolicy = CommitPolicy()) {
        self.policy = policy
    }

    /// 策略当前学到的「停顿容忍度」倍数（断言学习效果用）。
    var multiplier: Double { policy.multiplier }

    /// 报告一次输入变化（会先把时间推进到这一刻，途中到点的提交照常触发，
    /// 这跟真机上「提交先于下一次按键」的顺序一致）。
    mutating func type(_ text: String, composing: Bool = false, at t: TimeInterval) {
        advance(to: t)
        inputText = text
        isComposing = composing
        switch policy.observe(text: text, hasMarkedText: composing, at: t) {
        case .idle, .composing:
            pending = nil
        case .after(let wait):
            pending = (t + wait, text)
        }
    }

    /// 推进时间，触发到点的提交。
    mutating func advance(to t: TimeInterval) {
        while let p = pending, p.deadline <= t {
            now = p.deadline
            pending = nil
            let settled = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard p.text == inputText, !isComposing, !settled.isEmpty else { continue }
            commits.append((p.text, p.deadline))
            inputText = ""
            isComposing = false
            // 跟真实客户端一致：走 commit(...)，让「误切」这条路也被测到。
            policy.commit(text: p.text, at: p.deadline)
        }
        now = t
    }

    var committedText: String { commits.map(\.text).joined() }
}

// MARK: - 用例

print("\n[1] 快节奏 + 句末标点：标点一到就尽快提交")
do {
    var sim = Simulator()
    sim.type("你好", at: 0.0)
    sim.type("你好我", at: 0.2)
    sim.type("你好我是", at: 0.4)
    sim.type("你好我是小明。", at: 0.6)
    sim.advance(to: 3.0)
    check(sim.commits.count == 1, "整句一次提交（不是被切成几段）")
    check(sim.commits.first?.text == "你好我是小明。", "提交内容完整")
    checkNear(sim.commits.first!.at - 0.6, CommitPolicy.punctuationWait, 0.001,
              "最后 0.6 秒那次更新之后只等标点窗口就提交")
}

print("\n[2] 无标点：按节奏放大，但节奏再快也不许回到 0.5 秒")
do {
    // 吐字很密（0.2 秒一次）：节奏算出来只有 0.5 秒，被 minWait 兜住。
    // **这一条是用户实测反馈「太快了」之后的回归测试**：曾经这里就是 0.5 秒。
    var fast = Simulator()
    for (i, text) in ["我", "我今", "我今天", "我今天想", "我今天想说个事"].enumerated() {
        fast.type(text, at: Double(i) * 0.2)
    }
    fast.advance(to: 5.0)
    check(fast.commits.count == 1, "整句一次提交")
    checkNear(fast.commits.first!.at - 0.8, CommitPolicy.minWait, 0.001,
              "快节奏被 minWait 兜住（不是 0.2×2.5）")

    // 吐字慢一些（0.6 秒一次）：这时节奏真的起作用，等待 = 0.6 × 2.5。
    var medium = Simulator()
    for (i, text) in ["我", "我们", "我们下周", "我们下周开会"].enumerated() {
        medium.type(text, at: Double(i) * 0.6)
    }
    medium.advance(to: 6.0)
    check(medium.commits.count == 1, "整句一次提交（慢节奏）")
    checkNear(medium.commits.first!.at - 1.8, 0.6 * CommitPolicy.quietFactor, 0.001,
              "安静窗口 = 节奏 0.6s × 2.5")
}

print("\n[3] 慢识别器（每 0.7 秒才吐一次）：跟着放慢，但不许超过上限")
do {
    var sim = Simulator()
    for (i, text) in ["我", "我们", "我们下周", "我们下周开会"].enumerated() {
        sim.type(text, at: Double(i) * 0.7)
    }
    sim.advance(to: 6.0)
    check(sim.commits.count == 1, "半截词没有被提交出去（首次等待长于两次更新之间的 0.7 秒）")
    let delay = sim.commits.first!.at - 2.1
    checkNear(delay, 0.7 * CommitPolicy.quietFactor, 0.001, "等待跟着慢节奏放大（0.7 × 2.5）")
    check(delay > CommitPolicy.minWait, "明显比快节奏那一档等得久")
}

print("\n[4] 识别器回改已有文字：惩罚性多等，别把改不回来的字敲出去")
do {
    var sim = Simulator()
    sim.type("我们下周开", at: 0.0)          // 先吐一版
    sim.type("我们下周五开会", at: 0.25)      // 回改：不是上一版的延长
    sim.advance(to: 5.0)
    check(sim.commits.count == 1, "回改后一次提交")
    let revisedDelay = sim.commits.first!.at - 0.25

    var plain = Simulator()
    plain.type("我们下周开", at: 0.0)
    plain.type("我们下周开会", at: 0.25)      // 同样的节奏，但只是延长
    plain.advance(to: 5.0)
    let plainDelay = plain.commits.first!.at - 0.25

    check(revisedDelay > plainDelay, "回改这一版等得更久（\(String(format: "%.2f", revisedDelay))s > \(String(format: "%.2f", plainDelay))s）")
    check(revisedDelay <= CommitPolicy.revisionMaxWait + 0.001, "惩罚后也不超过 revisionMaxWait")
}

print("\n[5] 系统还在组字：一次都不许提交")
do {
    var sim = Simulator()
    for (i, text) in ["我", "我们", "我们下周", "我们下周开会"].enumerated() {
        sim.type(text, composing: true, at: Double(i) * 0.3)
    }
    sim.advance(to: 10.0)
    check(sim.commits.isEmpty, "组字 10 秒也不提交")
    sim.type("我们下周开会", at: 10.0)   // 收敛：composition 结束
    sim.advance(to: 12.0)
    check(sim.commits.count == 1, "收敛之后才提交")
    check(sim.commits.first!.at - 10.0 >= CommitPolicy.minWait - 0.001, "收敛之后仍留了回改窗口")
}

print("\n[6] 说到一半停下来想：允许切成两次，但拼接必须无损")
do {
    var sim = Simulator()
    sim.type("我今天", at: 0.0)
    sim.advance(to: 3.0)
    check(sim.commits.count == 1, "长停顿期间提交了前半句")
    sim.type("想跟你说个事", at: 3.0)
    sim.advance(to: 6.0)
    check(sim.commits.count == 2, "后半句随后提交")
    check(sim.committedText == "我今天想跟你说个事",
          "两次提交拼起来仍然是完整一句（这就是「截断几乎无害」的依据）")
}

print("\n[7] 反复观察同一段文本：不许把提交越推越远")
do {
    var policy = CommitPolicy()
    if case .after(let first) = policy.observe(text: "我们下周开会", hasMarkedText: false, at: 0.0) {
        var deadline = first
        for step in 1...10 {
            let t = Double(step) * 0.05
            if case .after(let rest) = policy.observe(text: "我们下周开会", hasMarkedText: false, at: t) {
                let newDeadline = t + rest
                check(newDeadline <= deadline + 0.001,
                      "第 \(step) 次观察没有推迟提交（\(String(format: "%.3f", newDeadline)) ≤ \(String(format: "%.3f", deadline))）")
                deadline = newDeadline
            } else {
                failures.append("第 \(step) 次观察没有给出等待时间")
                break
            }
        }
    } else {
        failures.append("第一次观察没有给出等待时间")
    }
}

print("\n[8] 上下界：任何节奏下等待都落在 [minWait, revisionMaxWait]")
do {
    var lower = Double.infinity
    var upper = 0.0
    for gap in [0.01, 0.05, 0.12, 0.3, 0.5, 0.8, 1.5, 3.0] {
        var policy = CommitPolicy()
        _ = policy.observe(text: "甲", hasMarkedText: false, at: 0.0)
        guard case .after(let rest) = policy.observe(text: "甲乙", hasMarkedText: false, at: gap) else {
            failures.append("gap=\(gap) 没有给出等待时间")
            continue
        }
        // observe 返回的是「从此刻起还要等多久」，换算成距最后一次变化的绝对安静时长
        let wait = rest
        lower = min(lower, wait)
        upper = max(upper, wait)
    }
    check(lower >= CommitPolicy.minWait - 0.001, "下界不低于 minWait（实际最小 \(String(format: "%.3f", lower))）")
    check(upper <= CommitPolicy.maxWait + 0.001, "常规情况不超过 maxWait（实际最大 \(String(format: "%.3f", upper))）")
    check(upper <= CommitPolicy.revisionMaxWait + 0.001, "任何情况都不超过 revisionMaxWait")
}

print("\n[9] 空文本重置：下一轮从头开始，不被上一轮的节奏污染")
do {
    var policy = CommitPolicy()
    _ = policy.observe(text: "我们下周开会", hasMarkedText: false, at: 0.0)
    check(policy.observe(text: "", hasMarkedText: false, at: 0.1) == .idle, "空文本不排提交")
    if case .after(let wait) = policy.observe(text: "新的", hasMarkedText: false, at: 0.2) {
        checkNear(wait, CommitPolicy.firstWait, 0.001, "新一轮没有节奏数据时用 firstWait")
    } else {
        failures.append("新一轮没有给出等待时间")
    }
}

print("\n[10] 误切学习：提交后马上又来字算误切，倍数往上推")
do {
    // A. 无标点收尾 + 0.4 秒后就来字 → 误切
    var policy = CommitPolicy()
    let start = policy.multiplier
    policy.commit(text: "我今天", at: 0.0)
    _ = policy.observe(text: "想跟你说个事", hasMarkedText: false, at: 0.4)
    check(policy.multiplier > start,
          "误切把倍数推上去（\(String(format: "%.2f", start)) → \(String(format: "%.2f", policy.multiplier))）")

    // B. 标点收尾的提交不该被算成误切 —— 标点本身就是「这句结束了」
    var punctuated = CommitPolicy()
    punctuated.commit(text: "我今天想跟你说个事。", at: 0.0)
    _ = punctuated.observe(text: "明天再说", hasMarkedText: false, at: 0.4)
    check(punctuated.multiplier <= CommitPolicy.minMultiplier + 0.001,
          "标点收尾的提交不算误切（倍数没涨）")

    // C. 隔了足够久才来字 → 正常收尾，倍数回落
    var settled = CommitPolicy(multiplier: 2.0)
    settled.commit(text: "我今天", at: 0.0)
    _ = settled.observe(text: "另一个想法", hasMarkedText: false, at: 5.0)
    check(settled.multiplier < 2.0,
          "隔了很久才来字 → 倍数回落（2.00 → \(String(format: "%.2f", settled.multiplier))）")

    // D. 倍数被夹在范围内，坏数据不会把窗口推到离谱
    check(CommitPolicy(multiplier: 99).multiplier == CommitPolicy.maxMultiplier, "超大的倍数被夹到上界")
    check(CommitPolicy(multiplier: -5).multiplier == CommitPolicy.minMultiplier, "负的倍数被夹到下界")
}

print("\n[11] 误切学习：同一个 2 秒停顿，学过之后就不再被切")
do {
    /// 跑一遍「说半句 → 停 2 秒想事儿 → 再说」的场景，返回被切的次数。
    func pauseScenarioSplits(startingMultiplier: Double) -> Int {
        var sim = Simulator(policy: CommitPolicy(multiplier: startingMultiplier))
        var t = 0.0
        var splits = 0
        for round in 0..<4 {
            let before = sim.commits.count
            sim.type("第 \(round) 段话", at: t)
            t += 2.0
            sim.advance(to: t)
            if sim.commits.count > before { splits += 1 }
        }
        return splits
    }

    let raw = pauseScenarioSplits(startingMultiplier: CommitPolicy.minMultiplier)
    let learned = pauseScenarioSplits(startingMultiplier: CommitPolicy.maxMultiplier)

    check(raw > 0, "倍数还是 1.0 时，2 秒停顿确实会被切（\(raw) 次）—— 用户说的「太快」就是这个")
    check(learned == 0, "倍数学到顶之后，同样的 2 秒停顿一次都不切")
    check(learned < raw, "学过之后被切次数严格变少")
}

print("\n[12] 提交等待受当前段信号约束")
do {
    var short = CommitPolicy()
    check(short.observe(text: "你好", hasMarkedText: false, at: 0) == .after(1.2),
          "只有一次更新时，未学习的等待是 1.2 秒")

    var stopped = CommitPolicy(multiplier: 2.5)
    check(stopped.observe(text: "完成了。", hasMarkedText: true, at: 0) == .composing,
          "带句号的组字仍需等待输入法落定")
    if case .after(let wait) = stopped.observe(text: "完成了。", hasMarkedText: false, at: 5) {
        checkNear(wait, 1.2, 0.001, "学到长停顿也不会把标点收尾拖到 2 秒")
    } else {
        check(false, "组字落定后应安排提交")
    }

    var ordinary = CommitPolicy(multiplier: 2.5)
    _ = ordinary.observe(text: "一", hasMarkedText: false, at: 0)
    if case .after(let wait) = ordinary.observe(text: "一件事", hasMarkedText: false, at: 0.8) {
        checkNear(wait, 2.4, 0.001, "普通续写的等待上限是 2.4 秒")
    } else {
        check(false, "普通续写应安排提交")
    }

    var revised = CommitPolicy(multiplier: 2.5)
    _ = revised.observe(text: "上传这个", hasMarkedText: false, at: 0)
    if case .after(let wait) = revised.observe(text: "传输这个", hasMarkedText: false, at: 0.8) {
        checkNear(wait, 3.0, 0.001, "识别回改的等待上限是 3 秒")
    } else {
        check(false, "识别回改应安排提交")
    }
}

// MARK: - 汇总
print("\n\(checks - failures.count)/\(checks) 通过")
if failures.isEmpty {
    print("提交策略：全部通过\n")
    exit(0)
} else {
    print("失败 \(failures.count) 项：")
    for f in failures { print("  - \(f)") }
    exit(1)
}
