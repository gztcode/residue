import Foundation

// ============================================================
// Residue · 定时任务排程（**N3 / ADR-02**）
//
// ## 为什么排程计算在 Core
// 它是纯函数（输入「上次运行时刻 + 现在」，输出「该不该跑 / 下次何时跑」），
// **不需要文件系统、不需要 SMAppService**。放 Core 就能用单测穷举边界
// （跨日、时钟回拨、首次运行、错峰窗口、7 天全量），不必等真跑一天。
//
// 壳（Timer / SMAppService）留在 App——那部分依赖系统，测不了就如实标注。
//
// ## 契约依据
// - **N3**：默认每日 1 次、错峰、增量优先；全量扫描默认每 7 天 1 次（建议值）
// - **N1**：单次扫描预算 600 s（`ScanEngine.fullScanTimeout`，**唯一定义处**）
// - **ADR-02**：`SMAppService.status` 非 `.enabled` 时**定时任务不执行**
//
// ## 两条不变量（改这个文件前先读）
// - **P-011 · 名义 vs 实际**：**名义基准**与**实际触发时刻**必须分开。
//   错峰抖动**只允许作用于排 Timer 的那一下** ⇒ 间隔恒为 24 h，不逐日累积。
// - **P-014 · 挂住不重排**：作业超时**照样排下一次** ⇒ 一次卡死 ≠ 永久停摆。
// ============================================================

/// 排程策略（N3 的建议值，可由上层覆盖）。
public struct SchedulePolicy: Sendable, Equatable {
    /// 每日间隔（默认 24 h = 每日 1 次）。
    public var dailyInterval: TimeInterval
    /// 全量扫描间隔（默认 7 天；其余为增量）。
    public var fullScanInterval: TimeInterval
    /// 错峰上限：同一时刻不集中开机（默认 1 h 内的确定性抖动）。
    public var jitterMax: TimeInterval

    public init(
        dailyInterval: TimeInterval = 24 * 3600,
        fullScanInterval: TimeInterval = 7 * 24 * 3600,
        jitterMax: TimeInterval = 3600
    ) {
        self.dailyInterval = dailyInterval
        self.fullScanInterval = fullScanInterval
        self.jitterMax = jitterMax
    }

    /// N3 的默认策略。
    public static let `default` = SchedulePolicy()
}

/// 一次排程的**名义时刻**与**计划触发时刻**（P-011：两者必须分开）。
///
/// - `nominal`：**名义计划时刻**（**不含**错峰抖动）—— 排程链的**基准**。
/// - `fireAt`：**计划触发时刻**（**含**错峰抖动）—— 抖动只作用于**这一次**，
///   排 Timer 用它；真正开跑的那一刻由调用方另行记录（`ScheduleDecision.firedAt`）。
public struct FireSlot: Sendable, Equatable {
    /// 名义计划时刻（**不含**错峰抖动）—— 排程链的基准，每轮恰好 +1 个间隔。
    public let nominal: Date
    /// 计划触发时刻（**含**错峰抖动）—— 抖动只作用于这一次。
    public let fireAt: Date

    public init(nominal: Date, fireAt: Date) {
        self.nominal = nominal
        self.fireAt = fireAt
    }
}

/// 一次作业的**执行结果**（P-014）。
public enum ScheduleExecution: Sendable, Equatable {
    /// 正常跑完。
    case completed
    /// 超出预算被放弃（可续扫；**已落盘的记录保留**）。
    case timedOut
}

/// 作业收尾后的**调度决策**（Core 侧的唯一实现处）。
public struct ScheduleDecision: Sendable, Equatable {
    /// 本轮名义基准（写回 `lastRun`）—— 排程链的锚点。
    public let nominal: Date
    /// 本轮**实际**触发时刻（写回 `lastFireAt`）—— 观测值，不是锚点。
    public let firedAt: Date
    /// 下一轮的名义基准。
    public let nextNominal: Date
    /// 下一轮的**计划**触发时刻（**排 Timer 用这个**）。
    public let nextFireAt: Date
    /// 本轮的执行结果（`.timedOut` ⇒ 调用方应报 E-105）。
    public let execution: ScheduleExecution

    public init(
        nominal: Date,
        firedAt: Date,
        nextNominal: Date,
        nextFireAt: Date,
        execution: ScheduleExecution
    ) {
        self.nominal = nominal
        self.firedAt = firedAt
        self.nextNominal = nextNominal
        self.nextFireAt = nextFireAt
        self.execution = execution
    }

    /// 下一次要**排进 Timer 的那一个槽位**。
    ///
    /// 壳层排 Timer 时直接存下它、到点原样沿用 —— 不许在到点后用 `now` 重算
    /// （`now` 已含抖动，重算会把抖动写回基准 ⇒ 逐日累积）。
    public var nextSlot: FireSlot {
        FireSlot(nominal: nextNominal, fireAt: nextFireAt)
    }
}

/// 排程计算（纯函数）。
public enum SchedulePlanner {

    /// 现在是否该跑一次。
    ///
    /// - Parameters:
    ///   - lastRun: 上次成功运行时刻（`nil` = 从未运行 → 首次跑到就跑）。
    ///   - now: 现在。
    public static func isDue(lastRun: Date?, now: Date, policy: SchedulePolicy = .default) -> Bool {
        guard let last = lastRun else { return true }
        // **时钟回拨保护**：`now < last` 说明系统时间被调回去了。
        // 此时不能判「已过 24 h」，否则回拨一年会立刻触发；
        // 也不能永远不跑——按「立即补一次」处理，随后 lastRun 会被更新。
        if now < last { return true }
        return now.timeIntervalSince(last) >= policy.dailyInterval
    }

    /// 下一次应触发的时刻（用于排 Timer）。
    ///
    /// - 从未运行 → 立刻（返回 `now`）。
    /// - 已到期 → 立刻。
    /// - 未到期 → `lastRun + dailyInterval`。
    public static func nextFireDate(
        lastRun: Date?, now: Date, policy: SchedulePolicy = .default
    ) -> Date {
        guard let last = lastRun else { return now }
        if now < last { return now }
        let due = last.addingTimeInterval(policy.dailyInterval)
        return max(due, now)
    }

    /// 本次应跑的模式：**全量每 7 天 1 次，其余增量**（N3）。
    ///
    /// - Parameter lastFullScan: 上次全量扫描时刻（`nil` = 从未全量 → 本次全量）。
    public static func mode(
        lastFullScan: Date?, now: Date, policy: SchedulePolicy = .default
    ) -> ScanEngine.Mode {
        guard let last = lastFullScan else { return .full }
        // 时钟回拨 → 按全量处理（宁可多扫一次，不可漏扫）
        if now < last { return .full }
        return now.timeIntervalSince(last) >= policy.fullScanInterval ? .full : .incremental
    }

    /// 错峰偏移（**确定性**，不是随机）。
    ///
    /// 为什么用「每天变化的确定性偏移」而不是 `random()`：
    /// ① 同一台机器同一天两次计算得到同一时刻（同一轮重排不会换偏移）；
    /// ② 不同机器因安装时刻不同而自然错峰；
    /// ③ 可单测——随机数不可断言。
    ///
    /// 偏移量落在 `[0, jitterMax)`。
    ///
    /// ⚠️ **抖动只允许作用于「排 Timer 的那一下」**（P-011）。
    /// 若把含抖动的时刻当作下一轮的**基准**，基准每轮多含一次抖动 ⇒ 逐日累积。
    /// 基准必须走 `fireSlot(...).nominal`（名义时刻），不是 `fireAt`。
    public static func jitter(for day: Date, policy: SchedulePolicy = .default) -> TimeInterval {
        guard policy.jitterMax > 0 else { return 0 }
        // 用「自 1970 起的天数」做种子：同一天恒定，跨天变化
        let days = Int(day.timeIntervalSince1970 / 86400)
        // 一个便宜的整数散列（FNV-1a 风格），只为把天数摊开
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for shift in stride(from: 0, to: 64, by: 8) {
            h ^= UInt64(truncatingIfNeeded: days >> shift) & 0xFF
            h = h &* 0x0000_0100_0000_01B3
        }
        let ratio = Double(h % 1_000_000) / 1_000_000.0
        return ratio * policy.jitterMax
    }

    /// 本轮的「名义时刻 + 实际触发时刻」。
    ///
    /// ## 为什么必须分开（P-011）
    ///
    /// 错峰抖动**只允许作用于排 Timer 的那一下**。
    /// 若把「实际触发时刻」当成下一轮的**基准**，基准每轮就多含一次抖动 ⇒
    /// **每天都往后推一点**（旧实现实测 30 天平均间隔 24.527 h）。
    ///
    /// - `nominal`：**名义计划时刻**（不含抖动）—— 排程链的基准，每轮恰好 +1 个间隔。
    /// - `fireAt`：**实际触发时刻**（含抖动）—— 只作用于这一次。
    ///
    /// - Parameters:
    ///   - lastNominal: 上一轮的**名义基准**（**不是**实际触发时刻！）。
    ///   - now: 现在。
    public static func fireSlot(
        lastNominal: Date?, now: Date, policy: SchedulePolicy = .default
    ) -> FireSlot {
        let nominal = nextFireDate(lastRun: lastNominal, now: now, policy: policy)
        return FireSlot(
            nominal: nominal,
            fireAt: nominal.addingTimeInterval(jitter(for: nominal, policy: policy))
        )
    }

    /// 作业收尾后的**调度决策**。
    ///
    /// ## 不变量（P-014）：**执行结果不影响排程**
    ///
    /// 「完成」与「超时」必须给出**同一个** `nextFireAt`：
    /// 超时只改变**诊断**（报 E-105），不改变**排程**。
    /// 否则一次卡死就**永久停摆**（壳层只在工作返回后才排下一次）。
    ///
    /// - Parameters:
    ///   - slot: 本轮的「名义时刻 + 计划触发时刻」。
    ///   - firedAt: 本轮的**实际**触发时刻（`Timer` 真正开跑的那一刻）。
    ///   - settledAt: 作业收尾（或超时判定）的时刻。
    ///   - execution: 作业执行结果。
    public static func decision(
        slot: FireSlot,
        firedAt: Date,
        settledAt: Date,
        execution: ScheduleExecution,
        policy: SchedulePolicy = .default
    ) -> ScheduleDecision {
        let next = fireSlot(lastNominal: slot.nominal, now: settledAt, policy: policy)
        return ScheduleDecision(
            nominal: slot.nominal,
            firedAt: firedAt,
            nextNominal: next.nominal,
            nextFireAt: next.fireAt,
            execution: execution
        )
    }

    /// 从**旧语义**的 `lastRun`（= 实际跑完时刻，含抖动）反推名义基准。
    ///
    /// 旧实现把「实际完成时刻」存进 `lastRun` 并当作下一轮基准 ⇒ 抖动逐日累积（P-011）。
    /// 存量 `state/schedule.json` 里就是旧语义的值；直接当基准用，会把**最后一次**的抖动
    /// 也算进名义网格（≤ `jitterMax` 的偏移）。
    ///
    /// **只能还原最后一次**：历史累积的漂移没有留痕，无法反推 ——
    /// 宁可留一个 ≤ `jitterMax` 的残差，也不猜。
    public static func nominalAnchorFromLegacy(
        lastRun: Date, policy: SchedulePolicy = .default
    ) -> Date {
        lastRun.addingTimeInterval(-jitter(for: lastRun, policy: policy))
    }
}
