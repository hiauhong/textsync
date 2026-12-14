import Foundation

/// 提交时机策略：判断「这段文字还像不像在被回改」，而不是「已经过了多少秒」。
///
/// 提交等待时间随输入节奏调整。
///
/// - **秒数对用户没有自解释性**：往哪边调要靠一句副标题解释，而且调完无从验证 ——
///   必须再口述一整句长难句、再抬眼看电脑，才知道调对没有。这就是「凭感觉调试」的由来。
/// - **两种失败的代价不对称，而且以前被理解反了**：
///   句子被截成两段**几乎无害** —— 后半句会在电脑上接着敲（`injectText` 是往光标处打字、
///   不回退也不清屏），视觉上仍然是连贯的一句；真正的代价只是历史记录多一条。
///   改不回来的是**已经上屏的字随后被识别器回改**：键盘事件已经打进用户的编辑器了。
/// - 所以「用户说完没有」不重要，「识别器不再改这段字」才重要。而识别器改不改，
///   和绝对时间的关系很弱 —— 它取决于这个人说话的快慢和识别器吐字的节奏。
///   这两件事都能从**最近几次字与字之间的间隔**估出来，不需要用户来告诉我们。
///
/// 于是留在这里的判据是：
/// 1. `markedText` / `composition` 还在 → 绝不提交（这是硬闸，不是启发式）；
/// 2. 句末标点 → 识别器自己给了「这句结束了」的信号，比时间可靠，快速提交；
/// 3. 其余情况 → 安静时长按本段的节奏估算（中位数 × `quietFactor`），至少等 `minWait`；
/// 4. 上一次更新是**回改**（新文本不是旧文本的延长）→ 这一次的「安静」更可能只是
///    识别器在憋下一版，惩罚性地多等一会儿；
/// 5. 上面四条量的都是**识别器**，量不到**用户自己能忍多长的停顿** —— 所以再加一层
///    学出来的倍数 `multiplier`，乘完之后再按当前段的信号限制等待上限。
///
/// ## 为什么会话里还有一层「学出来的倍数」
///
/// 用户实测反馈过「太快了」：4 那一套把窗口压到 0.4–1.2 秒，但其实**「说到一半停下来
/// 想 1.5 秒」和「这句说完了」在时间维度上完全一样**，节奏量不出后者。也就是说，
/// 光靠节奏永远猜不到用户的停顿容忍度，只能**从结果里学**：
///
/// - 提交之后**很快又有字进来**，而且上一次提交**不是**以句末标点收尾的
///   → 刚才那句其实没说完，是一次**误切**，把倍数往上推；
/// - 提交之后隔了很久才有字，或者上次是标点收尾 → 正常收尾，把倍数慢慢降回来。
///
/// 这就是那个被删掉的滑块真正在编的东西，只是现在由行为来编，而不是让用户凭感觉试。
/// 倍数由调用方持久化（iOS `UserDefaults` / Android `SharedPreferences`），
/// 所以它跨启动、跨会话地收敛到这个人自己的停顿习惯。
///
/// 这是一个纯值类型：不碰时钟、不碰 UI、不碰网络、也不自己读写持久化，
/// `now` 由调用方传进来。因此可以用脚本化的输入轨迹离线验证
/// （`CommitPolicyTests/run.sh`），不必靠真机、真说话去「感觉」。
struct CommitPolicy {

    /// 一次观察的结果。
    enum Timing: Equatable {
        /// 文本是空的：不排提交（通常在提交之后，输入框被清空）。
        case idle
        /// 系统还在组字（语音输入没收敛）：不排提交，已排的也要取消。
        case composing
        /// 从**此刻**起再安静 `after` 秒就允许提交。
        /// 语义是「距最后一次变化安静满 `threshold` 秒」，所以重复观察同一段文本
        /// 只会让这个值变小，不会把提交一直往后推。
        case after(TimeInterval)
    }

    // MARK: - 可调参数（全部集中在这里，测试直接引用这些常量）

    /// 还没量到节奏时的默认「字与字之间」间隔（秒）。
    static let defaultGap: TimeInterval = 0.25
    /// 本轮还没量到节奏（只有一次更新）时的安静时长。
    ///
    /// 这里必须比 `defaultGap × quietFactor` 保守：一次更新既说明不了节奏，也最可能是
    /// 识别器刚吐出的**半截词**（「我」后面还有「们」）。实测慢识别器第一次更新之后
    /// 要 0.7 秒才有第二次，如果按默认节奏算就会把半截词提交出去。
    static let firstWait: TimeInterval = 1.20
    /// 节奏的下界：识别器吐字再快也不按毫秒级去算。
    static let minGap: TimeInterval = 0.12
    /// 节奏的上界：识别器再慢也不按它的节奏无限放大等待。
    static let maxGap: TimeInterval = 0.80
    /// 安静多久算「不像还在被改」——相对本人节奏的倍数。
    static let quietFactor: TimeInterval = 2.5
    /// 提交前的安静时长下界。
    ///
    /// **这个值曾经是 0.40，用户实测反馈「太快了」**（2026-09-30）。原因是这条策略量的
    /// 是**识别器吐字的节奏**，而用户那个旧滑块真正在编的是**他自己能忍多长的停顿** ——
    /// 「说到一半停下来想」和「说完了」在时间维度上完全一样，节奏量不出后者。
    /// 所以下界直接锚在他用惯的旧默认值（提交延迟 1.2 秒）上：不比以前更快。
    static let minWait: TimeInterval = 1.20
    /// 普通文本在乘上学习倍数之后的等待上限。
    static let maxWait: TimeInterval = 2.40
    /// 刚被回改过时的惩罚倍数。
    static let revisionFactor: TimeInterval = 1.6
    /// 回改文本在乘上学习倍数之后的等待上限。
    static let revisionMaxWait: TimeInterval = 3.00
    /// 句末标点后的安静时长。识别器自己说「这句结束了」，可以比常规情况快，
    /// 但仍留出接近旧默认值的窗口 —— 标点也可能是识别器猜的。
    static let punctuationWait: TimeInterval = 0.80
    /// 带句末标点的文本在乘上学习倍数之后的等待上限。
    static let punctuationMaxWait: TimeInterval = 1.20
    /// 节奏取最近几次。
    static let gapWindow = 5
    /// 句末标点集合。跟改造前保持一致，避免顺手改了语义。
    static let terminalPunctuation: Set<Character> = ["。", "！", "？", ".", "!", "?", "\n"]

    // MARK: - 「学出来的停顿容忍度」的参数

    /// 倍数的初始值 / 下界：不学也没关系，但不许比基础窗口更快。
    static let defaultMultiplier: Double = 1.0
    /// 倍数上界。再能忍停顿的人也不该让一句话等上十几秒。
    static let maxMultiplier: Double = 2.5
    /// 每判定一次误切，倍数往上推多少。
    static let falseSplitStep: Double = 0.25
    /// 每判定一次正常收尾，倍数往回捋多少（降得比升得慢，避免来回抖）。
    static let cleanEndDecay: Double = 0.10
    /// 提交之后多久之内又有字进来，才算「刚才那句其实没说完」。
    static let continuationWindow: TimeInterval = 1.5
    /// 倍数下界（跟 `defaultMultiplier` 同一个值，取名字是为了读起来清楚）。
    static let minMultiplier: Double = 1.0

    // MARK: - 状态

    private var lastText: String?
    private var lastChangeAt: TimeInterval = 0
    private var gaps: [TimeInterval] = []
    private var lastWasRevision = false
    private var wasComposing = false

    /// 学出来的「停顿容忍度」倍数。由调用方持久化后从 `init` 传回来。
    private(set) var multiplier: Double
    /// 上一次真提交的时刻，用来判断下一次来字算不算「误切」。判过一次就清掉。
    private var lastCommitAt: TimeInterval?
    /// 上一次提交是不是以句末标点收尾的（标点收尾的提交不该被算成误切）。
    private var lastCommitEndedWithPunctuation = false

    init(multiplier: Double = CommitPolicy.defaultMultiplier) {
        self.multiplier = min(max(multiplier, Self.minMultiplier), Self.maxMultiplier)
    }

    // MARK: - 观察

    /// 报告一次输入变化，拿回「接下来该怎么办」。
    ///
    /// - Parameters:
    ///   - text: 输入框里的完整文本（不是增量）。
    ///   - hasMarkedText: 输入法是否仍在组字（iOS `markedTextRange != nil`、
    ///     Android `composition != null`）。
    ///   - now: 当前时间（秒，单调递增即可）。
    mutating func observe(text: String, hasMarkedText: Bool, at now: TimeInterval) -> Timing {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // 提交之后输入框被清空会走到这里 —— 注意**不能**在这里消费掉
            // 「上一次提交」，真正的延续是紧接着那次非空输入。
            reset()
            return .idle
        }

        learnFromContinuation(at: now)
        track(text: text, composing: hasMarkedText, at: now)

        if hasMarkedText { return .composing }

        let remaining = max(0, quietDeadline(for: text) - now)
        return .after(remaining)
    }

    /// 真提交了：记下时刻与「是不是标点收尾」，给下一次观察判误切用。
    /// 调用方在这里之后应当把 `multiplier` 存起来。
    mutating func commit(text: String, at now: TimeInterval) {
        lastCommitAt = now
        lastCommitEndedWithPunctuation = isTerminal(text)
        reset()
    }

    /// 丢掉这一段的话音节奏（提交之后、或断开连接之后调用）。
    /// **不动学到的东西**：倍数与那次待判的提交都留着。
    mutating func reset() {
        lastText = nil
        lastChangeAt = 0
        gaps.removeAll()
        lastWasRevision = false
        wasComposing = false
    }

    // MARK: - 内部

    /// 提交之后又来字了：判断上一次提交是不是一次「误切」。
    private mutating func learnFromContinuation(at now: TimeInterval) {
        guard let committedAt = lastCommitAt else { return }
        lastCommitAt = nil

        let since = now - committedAt
        if !lastCommitEndedWithPunctuation && since < Self.continuationWindow {
            // 没标点、又几乎紧接着来字 → 刚才那句其实没说完，用户被切了一下。
            multiplier = min(multiplier + Self.falseSplitStep, Self.maxMultiplier)
        } else {
            // 标点收尾，或者隔了足够久 → 正常收尾，慢慢把倍数捋回来。
            multiplier = max(multiplier - Self.cleanEndDecay, Self.minMultiplier)
        }
    }

    private mutating func track(text: String, composing: Bool, at now: TimeInterval) {
        // 「组字结束」本身是一次值得重新计时的状态变化：识别器刚把这一版定下来，
        // 从现在起算安静时间才合理（组字期间可能已经安静了好几秒）。
        if wasComposing && !composing { lastChangeAt = now }
        wasComposing = composing

        if let previous = lastText {
            if previous != text {
                let gap = now - lastChangeAt
                if gap > 0 {
                    gaps.append(gap)
                    if gaps.count > Self.gapWindow {
                        gaps.removeFirst(gaps.count - Self.gapWindow)
                    }
                }
                // 新文本不是旧文本的延长 → 识别器回改了已有的字。
                lastWasRevision = !text.hasPrefix(previous)
                lastChangeAt = now
            }
        } else {
            lastChangeAt = now
        }

        lastText = text
    }

    /// 允许提交的时刻 = 最后一次变化 + 安静时长。
    private func quietDeadline(for text: String) -> TimeInterval {
        if isTerminal(text) {
            return lastChangeAt + min(Self.punctuationWait * multiplier, Self.punctuationMaxWait)
        }

        let baseWait = gaps.isEmpty ? Self.firstWait : max(medianGap() * Self.quietFactor, Self.minWait)
        let wait = lastWasRevision ? baseWait * Self.revisionFactor : baseWait
        let limit = lastWasRevision ? Self.revisionMaxWait : Self.maxWait
        return lastChangeAt + min(wait * multiplier, limit)
    }

    private func medianGap() -> TimeInterval {
        guard !gaps.isEmpty else { return Self.defaultGap }
        let sorted = gaps.sorted()
        let middle = sorted.count / 2
        let median = sorted.count % 2 == 0
            ? (sorted[middle - 1] + sorted[middle]) / 2
            : sorted[middle]
        return min(max(median, Self.minGap), Self.maxGap)
    }

    private func isTerminal(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
        return Self.terminalPunctuation.contains(last)
    }
}
