import Foundation
import ResidueCore

// ============================================================
// Residue · 定时任务壳（Timer + 落盘），排程计算在 Core
//
// ## 分工
// - **算**该不该跑、下次何时跑 → `SchedulePlanner`（Core，纯函数，有单测）
// - **跑**与**排** → 本文件（依赖 Timer / 文件系统，测不了的部分如实标注）
//
// ## 三条契约硬约束
// 1. **ADR-02**：登录项非 `.enabled` → **定时任务不执行**（不是「跑了再报错」）
// 2. **N3**：每日 1 次、错峰、增量优先；全量每 7 天 1 次
// 3. **N1**：单次**扫描**预算 600 s（`ScanEngine.fullScanTimeout`，**唯一定义处**）
//    —— 本文件的**外层作业预算对齐它**，不另立数字（理由见 `fire()`）
//
// ## 一条**尚未实现**的契约（别混淆）
// **N4**「单次执行超时 ≤ 5 min，超时整体回到执行前状态」里的「执行」=
// **删除动作批次**（R1-15：不含扫描）。批次级超时 + 事务回退**本文件不负责**
// （那是 `executeBatch` 的事，尚未实现）。这里的 600 s 只是**防停摆兜底**：
// 卡住时放弃等待、报 E-105、排下一次 —— **不动已落盘的删除记录**。
//
// ## 两条不变量（本文件守护）
// - **P-011 名义 vs 实际**：**名义基准**与**实际触发时刻**分开存。
//   抖动只作用于排 Timer 的那一下 ⇒ 间隔恒为 24 h，不再逐日累积。
// - **P-014 挂住不重排**：作业超时**照样排下一次** ⇒ 一次卡死 ≠ 永久停摆。
//
// ## 为什么 lastRun 不写进 `state.residue`
// 载体 schema 已冻结（§5.1 有 CRC 与尺寸恒等式），为一个排程字段动它不划算。
// 排程状态属**运行期态**，按 §5.5 落在 `state/` 下、**不计入 M6 计量**。
// ============================================================

/// 排程运行期态（落 `state/schedule.json`，**不计入 N7 的 `.jsonl` 计量**）。
struct ScheduleState: Codable, Sendable, Equatable {
    /// **名义基准**：上一轮作业的**名义**计划时刻（**不含**错峰抖动）。
    ///
    /// 排程链以它为基准（每轮恰好 +1 个间隔）⇒ 抖动**不会逐日累积**（P-011）。
    ///
    /// ⚠️ 旧实现这里存的是「实际跑完时刻」（含抖动）—— 存量文件是旧语义，
    /// 读进来时按 `SchedulePlanner.nominalAnchorFromLegacy` 迁移（见 `loadState()`）。
    var lastRun: Date?
    /// **实际触发时刻**（含抖动）：上一轮作业被触发的那一刻。
    ///
    /// 与 `lastRun` 分开存：前者是**基准**（排程用），后者是**观测**（到期判定用）。
    /// 混为一谈 ⇒ 基准每轮多含一次抖动 ⇒ 逐日后推（P-011）。
    var lastFireAt: Date?
    /// 上次全量扫描时刻（决定本次 full / incremental）。
    var lastFullScanAt: Date?

    static let empty = ScheduleState()
}

/// 定时任务壳。
@MainActor
final class ScheduledRunner {

    private let policy: SchedulePolicy
    private let stateURL: URL
    private var timer: Timer?

    private(set) var state: ScheduleState = .empty

    /// 真正要跑的那件事（由 AppModel 注入，避免本文件依赖扫描实现）。
    private let work: (_ mode: ScanEngine.Mode) async -> Void

    /// 作业超时时的回调（由 AppModel 注入：把超时变成**用户看得见**的诊断 —— E-105）。
    ///
    /// 超时**不等于停摆**：下一次已经排好了（`settle` 负责）。这里只负责「让用户知道」。
    private let onTimeout: () -> Void

    /// 单次作业的**执行预算**（秒）。超了就放弃等待 → 报 E-105 → 照排下一次。
    ///
    /// **默认 = `ScanEngine.fullScanTimeout`**（唯一定义处，`ResidueCore/ScanEngine.swift`）。
    /// 注入点**只给 `--verify-wiring` 自检用**（它需要秒级的预算才能演示「卡住」）；
    /// 生产路径**不传** ⇒ 不存在第二套预算。
    private let executionBudget: TimeInterval

    /// 下一次排程的**计划触发时刻**（`nil` = 当前没有排下一次）。
    ///
    /// 暴露出来是为了让自检能断言「作业卡住之后**仍然排了下一次**」（P-014）——
    /// 否则「排下一次」这件事在 App 层**没有任何可观测证据**。
    private(set) var nextScheduledAt: Date?

    /// **当前已排程的那一次**（名义时刻 + 计划触发时刻）。
    ///
    /// ⚠️ 到点触发时**必须沿用它**，不能拿 `now` 重算（P-011）：
    /// `now` 已经是「名义时刻 + 抖动」，再喂回 `fireSlot(lastNominal:now:)`
    /// 会被 `nextFireDate` 的 `max(due, now)` 选中 ⇒ 抖动重新渗进基准 ⇒ 逐日累积。
    /// 这正是旧壳层的缺陷：Core 算得对，壳层在到点那一刻又把抖动写回去了。
    private(set) var armedSlot: FireSlot?

    /// - Parameters:
    ///   - directory: `schedule.json` 所在目录（默认 `…/Residue/state`）。
    ///   - policy: 排程策略。
    ///   - executionBudget: 单次作业的执行预算。**生产路径用默认值**（与扫描侧同源）。
    ///   - onTimeout: 超时回调。**放在 `work` 之前**，尾随闭包才仍然绑定 `work`。
    ///   - work: 本轮要跑的那件事。
    init(
        directory: URL? = nil,
        policy: SchedulePolicy = .default,
        executionBudget: TimeInterval = ScanEngine.fullScanTimeout,
        onTimeout: @escaping () -> Void = {},
        work: @escaping (_ mode: ScanEngine.Mode) async -> Void
    ) {
        self.policy = policy
        let dir = directory ?? StateFile.defaultDirectory().appendingPathComponent("state", isDirectory: true)
        self.stateURL = dir.appendingPathComponent("schedule.json")
        self.work = work
        self.onTimeout = onTimeout
        self.executionBudget = executionBudget
        loadState()
    }

    // MARK: - 启停

    /// 启动排程。
    ///
    /// - Parameter loginItemAllows: 登录项是否 `.enabled`。
    ///   **`false` 时直接不排**（ADR-02：非 enabled 不执行）——不是「排了但跳过」，
    ///   因为「排了」意味着界面上会显示「已排程」，那是在假装。
    /// 启动定时任务。
    ///
    /// - Parameters:
    ///   - loginItemAllows: 登录项是否为 `.enabled`（ADR-02：非 enabled 一律不排）。
    ///   - allowsCollection: **采集是否被允许**（AC-10）。
    ///
    /// ## `allowsCollection` 为什么是独立参数
    ///
    /// AC-10：用户**关闭自动删除后**，四档采集全部停止，且「关闭后定时任务
    /// **不跑采集**、仅按 N3 保留配置」。
    ///
    /// 但**观察期必须能继续采集** —— 否则用户永远攒不够样本、永远点不亮
    /// （那是把产品锁死）。所以条件不是「autoDeleteEnabled」这么简单：
    ///
    /// | 状态 | 采集 |
    /// |---|---|
    /// | 从未启用过（观察期中） | **要采集** —— 否则永远达不到点亮条件 |
    /// | 已启用 | 要采集 |
    /// | 曾启用、现已关闭 | **不采集**（AC-10 的 Then） |
    ///
    /// 这个判断由 `AppModel` 算好传进来（它持有 `preferences.everEnabledAutoDelete`），
    /// 本类不自己推断 —— 避免「同一判定两处实现必然分叉」。
    func start(loginItemAllows: Bool, allowsCollection: Bool = true, now: Date = Date()) {
        stop()
        guard loginItemAllows else { return }
        guard allowsCollection else {
            // 不排程，但不是「故障」——AC-10 的预期状态。**界面要能说清为什么不动**。
            return
        }

        // **补跑**：App 可能昨天没开。`isDue` 为真则立刻补一次。
        //
        // 到期判定用**实际触发时刻**（`lastFireAt`）——那是「上次作业真正跑起来的时间」；
        // 排程链用**名义基准**（`lastRun`）——抖动**不许**渗进基准（P-011）。
        if SchedulePlanner.isDue(lastRun: state.lastFireAt, now: now, policy: policy) {
            // 补跑时 `now` 就是本轮的名义时刻（已逾期，不补多轮）。
            let slot = SchedulePlanner.fireSlot(
                lastNominal: state.lastRun, now: now, policy: policy
            )
            fire(slot: slot, now: now)
        } else {
            armTimer(
                slot: SchedulePlanner.fireSlot(lastNominal: state.lastRun, now: now, policy: policy),
                from: now
            )
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        armedSlot = nil
        nextScheduledAt = nil
    }

    // MARK: - 内部

    /// 把下一次排到 `slot.fireAt`，并**记住这个槽位**。
    ///
    /// 到点触发时原样交给 `fire(slot:now:)` —— 见 `armedSlot` 的注释（P-011）。
    private func armTimer(slot: FireSlot, from now: Date) {
        let interval = max(1, slot.fireAt.timeIntervalSince(now))
        timer?.invalidate()
        armedSlot = slot
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.fire(slot: slot, now: Date())
            }
        }
        nextScheduledAt = slot.fireAt
    }

    /// 触发一轮作业。
    ///
    /// ## P-014：作业卡住也不能停摆
    ///
    /// 两条路**抢同一个结算权**（`SettlementGate`）：
    /// - **完成路**：作业返回 → 立即结算（记账 + 排下一次）。
    /// - **超时路**：到预算仍未返回 → 判定超时 → **照样结算**（记账 + 排下一次 + 报 E-105）。
    ///
    /// 超时路**不取消**作业：作业跑在非结构化 `Task` 里，会自己跑到底 ——
    /// 扫描侧自己落断点、写 `scan.jsonl`（PRD N4 的「留痕」，已写记录**不回滚**）。
    ///
    /// 结算权保证**只结算一次**：作业超时后才姗姗返回时，不能再改状态、再排一次。
    private func fire(slot: FireSlot, now: Date) {
        // 已排的那一次被消费掉了：从这一刻起没有「已排程」的槽位。
        armedSlot = nil
        let mode = SchedulePlanner.mode(
            lastFullScan: state.lastFullScanAt, now: now, policy: policy
        )
        let gate = SettlementGate()
        // 预算与扫描侧**同一个来源**（`executionBudget` 默认 = `ScanEngine.fullScanTimeout`，
        // 唯一定义处在 `ResidueCore/ScanEngine.swift`）：
        //
        // ① **不另立数字**：外层再定一个 5 min，就会出现「两套预算」，
        //    两者不一致时说不清是谁在管；改一个地方漏一个地方 ⇒ 又一次静默退化。
        // ② **外层不得早于内层**：扫描侧自己的 deadline 也是 600 s，
        //    外层若更早，就会把扫描「本该优雅中断（落断点 + 报 E-105）」的机会掐掉 ——
        //    断点没了，续扫也就没了（E-105 的「可续扫」才成立）。
        // ③ **它是兜底不是判据**：PRD N4 的 5 min 是**删除批次**预算（R1-15：不含扫描），
        //    尚未实现；这里的 600 s 只保证「卡住 ≠ 永久停摆」。
        //
        // （`executionBudget` 允许注入，**只为自检能演示「卡住」**；生产路径不传。）
        let deadline = now.addingTimeInterval(executionBudget)
        // **实际触发时刻**（与名义基准分开记，P-011）。
        let triggeredAt = now

        // 超时路（**先建**：完成路要能取消它）
        let timeoutTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let remaining = deadline.timeIntervalSinceNow
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            guard !Task.isCancelled else { return }
            guard gate.claim() else { return }
            self.settle(
                slot: slot, mode: mode, execution: .timedOut,
                triggeredAt: triggeredAt, settledAt: Date()
            )
        }

        // 完成路
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.work(mode)
            timeoutTask.cancel()
            guard gate.claim() else { return }
            self.settle(
                slot: slot, mode: mode, execution: .completed,
                triggeredAt: triggeredAt, settledAt: Date()
            )
        }
    }

    /// 结算一轮：记账 + 排下一次（**完成与超时走同一条路**，P-014）。
    ///
    /// 超时只多两件事：报 E-105（`onTimeout`）、把执行结果如实带出去。
    /// **排程本身完全一样** —— 超时不是停摆的理由。
    ///
    /// - Parameters:
    ///   - triggeredAt: 本轮**实际**触发时刻（写回 `lastFireAt`）。
    ///   - settledAt: 收尾时刻（决定下一轮基准的「已到期」判定）。
    private func settle(
        slot: FireSlot,
        mode: ScanEngine.Mode,
        execution: ScheduleExecution,
        triggeredAt: Date,
        settledAt: Date
    ) {
        let decision = SchedulePlanner.decision(
            slot: slot, firedAt: triggeredAt, settledAt: settledAt,
            execution: execution, policy: policy
        )
        // 名义基准与实际触发时刻**分开记**（P-011）：基准恒为名义时刻，抖动不渗进去。
        state.lastRun = decision.nominal
        state.lastFireAt = decision.firedAt
        if mode == .full { state.lastFullScanAt = decision.firedAt }
        saveState()
        if execution == .timedOut { onTimeout() }
        // **无论完成还是超时都排下一次**（P-014）。
        armTimer(slot: decision.nextSlot, from: settledAt)
    }

    // MARK: - 落盘

    private func loadState() {
        guard let data = try? Data(contentsOf: stateURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let s = try? dec.decode(ScheduleState.self, from: data) {
            state = s
        }
        migrateLegacyStateIfNeeded()
    }

    /// **旧语义迁移**（P-011）：旧版本把「实际跑完时刻」存进 `lastRun`。
    ///
    /// - 旧文件里**没有** `lastFireAt` ⇒ 是旧语义（`lastRun` = 实际跑完时刻，含抖动）。
    /// - 新语义：`lastRun` = 名义基准、`lastFireAt` = 实际触发时刻。
    ///
    /// **只改内存，不动用户现有的 `state/schedule.json`** —— 下次自然写盘才落新格式，
    /// 不为「干净」去改用户的状态文件。
    ///
    /// 能还原的只有**最后一次**的抖动：历史累积的漂移没有留痕，反推不出来 ——
    /// 宁可留一个 ≤ `jitterMax` 的残差，也不猜。
    private func migrateLegacyStateIfNeeded() {
        guard state.lastFireAt == nil, let legacy = state.lastRun else { return }
        state.lastRun = SchedulePlanner.nominalAnchorFromLegacy(lastRun: legacy, policy: policy)
        state.lastFireAt = legacy
    }

    private func saveState() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(state) else { return }
        try? FileManager.default.createDirectory(
            at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        // 原子写：半份 schedule.json 会让「上次运行时刻」读不出来 → 每启动都补跑一次
        try? data.write(to: stateURL, options: [.atomic])
    }
}

/// 「结算权」闸：完成路与超时路**只有一条**能结算（P-014 的竞态收敛点）。
///
/// 全程在主 actor 上读写 ⇒ 不需要锁。
@MainActor
private final class SettlementGate {
    private var claimed = false

    /// 尝试取得结算权。返回 `true` = 本方是第一个，应当结算。
    func claim() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
