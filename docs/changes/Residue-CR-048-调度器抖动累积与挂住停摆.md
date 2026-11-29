# CR-048 · 调度器抖动累积与挂住停摆 · P1 · 排程链基准与结算权

> 状态：已实施（2026-11-29 合入 `main` · PR #17 · commit `411778f`）
> 变更类型：**修产品代码**（Core 排程纯函数 + App 排程壳层）+ **加单测**（10 例）+ **接线自检增 3 项** + **台账口径更正**（P-033）
> 影响面：`ResidueCore/SchedulePlanner.swift`、`ResidueApp/ScheduledRunner.swift`、`ResidueApp/AppModel.swift`、`ResidueApp/WiringSelfCheck.swift`、`ResidueCoreTests/SchedulePlannerDriftTests.swift`（新增）、`docs/ledger/Residue-A10-发布准入执行单-v1.0.md`
> 风险等级：**P1** —— P-011 让排程**逐日漂移**（实测旧语义 30 天平均间隔 24.527 h）；P-014 让一次卡死**此后永不执行**。两者都只表现为「排程不再按承诺发生」，**不报错、不崩溃** ⇒ 静默退化
> 回填：**2026-11-29** 补记本单（PR #17 已合入 `main`，但当时缺变更单）—— 补记只写文档，**未改动任何生产代码**；文中代码符号与数字均按合入后的源码与实测复核

---

## 一、缺陷

### P-011 · 错峰抖动逐日累积

排程链的**基准**里混进了**抖动**，每轮多含一次 ⇒ 每天都往后推一点。根因**有两层**：

| 层 | 位置 | 行为 |
|---|---|---|
| Core | `SchedulePlanner` | 把「**实际触发时刻**」（含抖动）当成下一轮的基准 |
| 壳层 | `ScheduledRunner` | Timer 到点时又用 `now`（**已含抖动**）**重算** slot ⇒ 抖动被写回基准**一次** |

⇒ 实测旧语义 30 天平均间隔 **24.527 h**（名义间隔 24 h）⇒ 排程越跑越偏。

### P-014 · 一旦挂住就永久停摆

- 排程壳层原先只在**工作正常返回**之后才排下一次 ⇒ 作业卡死 ⇒ **此后永不执行**，且**无任何报错**；
- 单次作业的超时判定用的是壳层里一个**零使用的孤立常量** `executionTimeout = 5 * 60`（与扫描侧的 600 s 预算**不同源**、也不同值）—— 实际是「既没有真正的超时兜底，又留着一个误导性的常量」。

### P-033 · 台账口径不实（文档缺陷，非代码缺陷）

`docs/ledger/Residue-A10-发布准入执行单-v1.0.md` 与 Phase3 闸门台账写着「`SMAppService` **0 处**」「Scheduler / Timer **0 处**」「登录项与定时任务**未实现**」。实测**不是这样** ⇒ 台账口径失真（详见 §三.3）。

## 二、根因

1. **「基准」与「实际触发时刻」是同一个值** —— 排程链需要前者（网格），抖动只该作用于后者（这一次）。混成一个 ⇒ 抖动每轮被写回一次。
2. **结算权没有归属** —— 「完成」和「超时」是两条独立路径，只有完成路会排下一次；作业不返回就永远不排。
3. **口径没人复核** —— 台账数字是 2026-11-08 的实测快照，之后代码长出来了，文档没跟上（**代码与文档对不上就是缺陷**，见 CLAUDE.md §五）。

## 三、修法

### 3.1 P-011 · 名义基准与实际触发时刻分开存

| 位置 | 含义 |
|---|---|
| `state.lastRun` | **名义基准**（不含抖动）—— 排程链的基准，每轮恰好 +1 个间隔 |
| `state.lastFireAt`（新增） | **实际触发时刻**（含抖动）—— **到期判定用它**（`isDue(lastRun: state.lastFireAt, …)`） |

新增 Core 类型（`ResidueCore/SchedulePlanner.swift`）：

```swift
public struct FireSlot: Sendable, Equatable { public var nominal: Date; public var fireAt: Date }
public enum ScheduleExecution: Sendable, Equatable { case completed; case timedOut }
public struct ScheduleDecision: Sendable, Equatable {
    public var nominal: Date        // 本轮名义时刻
    public var firedAt: Date        // 本轮实际触发时刻（写回 lastFireAt）
    public var nextNominal: Date    // 下一轮名义时刻
    public var nextFireAt: Date     // 下一轮实际触发时刻
    public var execution: ScheduleExecution
    public var nextSlot: FireSlot { … }
}
```

新增纯函数：

- `SchedulePlanner.fireSlot(lastNominal:now:policy:) -> FireSlot` —— **名义基准**进、**名义 + 抖动**出；
- `SchedulePlanner.decision(slot:firedAt:settledAt:execution:policy:) -> ScheduleDecision` —— 作业收尾后的调度决策；
- `SchedulePlanner.nominalAnchorFromLegacy(lastRun:policy:) -> Date` —— 从**旧语义**的 `lastRun`（= 实际跑完时刻，含抖动）反推名义基准。

旧接口 `nextFireDateWithJitter` **删除**（避免第二套口径）。

壳层（`ResidueApp/ScheduledRunner.swift`）：

- `armTimer(slot:from:)` **记住这个槽位**（`private(set) var armedSlot: FireSlot?`），Timer 到点时**原样沿用** `armedSlot` —— **不再用 `now` 重算**；
- ⇒ **抖动只作用于排 Timer 的那一下**。

**存量状态迁移**：`migrateLegacyStateIfNeeded()` 仅当 `state.lastFireAt == nil` 时按 `nominalAnchorFromLegacy` 反推**最后一次**抖动（历史累积的漂移没有留痕，**无法反推** ⇒ 宁可留一个 ≤ `jitterMax` 的残差，也不猜）。**只改内存**，下次自然写盘才落新格式 —— **不主动改用户数据**。

### 3.2 P-014 · 结算权 + 同源预算

- **删掉**零使用的 `executionTimeout = 5 * 60`（孤立常量），改用 `executionBudget`，**默认 = `ScanEngine.fullScanTimeout`（600 s，`ResidueCore/ScanEngine.swift` 唯一定义处）** ⇒ 预算与扫描侧**同源**；
- **完成路与超时路抢同一结算权**（`@MainActor private final class SettlementGate { func claim() -> Bool }`）⇒ **只结算一次**（作业超时后才姗姗返回时，不能再改状态、再排一次）；
- `settle(...)` 统一记账并排下一次：**无论完成还是超时都 `armTimer(slot: decision.nextSlot, from: settledAt)`**；
- 超时额外回调 `onTimeout` ⇒ `AppModel.reportScheduleTimeout()` 报 **E-105**（`DiagnosticCode.e105`，summary「已超时，可续扫」）；
- **超时不取消作业**：作业跑在非结构化 `Task` 里会自己跑到底 —— 扫描侧自己落断点、写 `scan.jsonl`（PRD N4「留痕」，已写记录**不回滚**），断点靠 `CheckpointStore` ⇒ **可续扫**。

`ScheduledRunner.init(directory:policy:executionBudget:onTimeout:work:)` —— `onTimeout` 放在 `work` **之前**，尾随闭包才仍然绑定 `work`。

### 3.3 P-033 · 台账口径改成如实

`docs/ledger/Residue-A10-发布准入执行单-v1.0.md` 文首加「**口径更正（2026-11-28 复核 · P-033）**」：

| 原口径（2026-11-08 快照） | 更正为（实测） |
|---|---|
| 「`SMAppService` **0 处**」 | **11 处** —— `LoginItemManager.swift` 已封装 `status` / `…` |
| 「`Scheduler` / `Timer` **0 处**」 | **`ScheduledRunner` 10 处、`Timer` 21 处**（`grep -ro … ResidueApp/Sources \| wc -l`，含注释） |
| 「登录项与定时任务**未实现**」 | **已实现，但有前提**：① 定时任务**只在 App 运行时**发生 —— `LaunchAgent` / `launchctl` **仍是 0 处** ⇒ **没有后台常驻作业**；② App 生命周期里有 **1 处**启动点（`AppModel.init` → `startScheduler()` → `ScheduledRunner.start()`，受 ADR-02 门控：登录项非 `.enabled` 不排程） |

同时改台账 §5 的 A-5 行措辞（SMAppService 一项由「未实现」改为「已实现（11 处），但 ad-hoc 下必抛 kSMErrorInvalidSignature」）与 D4 条目。

> ⇒ **两种「启动点」必须分开说**：App 生命周期里有 1 处（用户开着 App 才会跑）；**无人值守启动点仍是 0 处**（App 不开着 ⇒ 定时任务不会发生）。
>
> ⇒ **A-10 不得签「通过」的阻塞结论不变** —— 只是阻塞理由从「未实现」更正为「**未实测 + 无后台常驻作业**」。

## 四、设计取舍

### 4.1 为什么保留「名义 + 抖动」两套时刻，而不是一个

排程链要的是**网格**（基准），错峰要的是**这一次落在哪**（抖动）。合成一个值 ⇒ 每轮把抖动写回基准一次（P-011 的原样复发）。两套时刻各自只有一个用途 ⇒ 判定只有一处实现。

### 4.2 为什么抖动是「确定性」而不是随机

`jitter(for:policy:)` 用「自 1970 起的天数」做种子做整数散列 ⇒ **同一天恒定、跨天变化**。理由：① 同一轮重排不会换偏移；② 不同机器因安装时刻不同而自然错峰；③ **可单测**（随机数不可断言）。

### 4.3 为什么超时不取消作业

作业是重 I/O（实测两来源合计约 13 s，最长 600 s 预算）。取消它 ⇒ 扫描侧来不及落断点、已写 `scan.jsonl` 的记录与实际状态不一致。⇒ **让它跑到底**，断点由 `CheckpointStore` 兜底；壳层这边只做「不再等待 + 如实报 E-105 + 排下一次」。

### 4.4 为什么用「抢结算权」而不是「一个锁 / 一个 flag」

完成路与超时路是**两条独立的异步路径**，谁先到谁算。`SettlementGate.claim()` 是**一次性门闩**（`claimed` 标志）⇒ 语义直白，且判定只有一处。

### 4.5 迁移为什么只改内存

存量 `state/schedule.json` 是旧语义。**主动改写用户的状态文件**属于「未经用户同意动用户数据」；只改内存、下次自然写盘才落新格式 ⇒ 迁移风险只在一次运行期，且用户随时能看到状态文件的变化。

## 五、测试证据

新增 `ResidueApp/Tests/ResidueCoreTests/SchedulePlannerDriftTests.swift`（259 行 / 10 例）：

| 用例 | 断言要点 |
|---|---|
| `testNominalChainAdvancesExactlyOneIntervalPerRound` | 新链每轮名义基准**恰好 +1 个间隔**（无累积） |
| `testDriftStaysBoundedOverOneHundredEightyDays` | 180 天链的漂移**有界**（不线性增长） |
| `testLegacyChainAccumulatesWhileNewChainDoesNot` | **新旧链对照**：旧语义累积、新语义不累积 |
| `testEachIntervalStaysWithinOneJitterOfOneDay` | 每个间隔落在「1 天 ± 一次抖动」内 |
| `testNominalAnchorFromLegacyRemovesLastJitter` | 旧语义反推能去掉**最后一次**抖动 |
| `testRecomputingAtFireTimeDriftsWhileCarryingArmedSlotDoesNot` | **到点重算会漂移 / 沿用槽位不漂移**（P-011 的直接对照） |
| `testTimedOutStillSchedulesNextRun` | **超时仍然排下一次**（P-014） |
| `testTimeoutDoesNotShiftNominalChain` | 超时**不挪动**名义链 |
| `testOverdueRunReanchorsToNow` | 逾期补跑重锚到 now |
| `testFireSlotSeparatesNominalFromActualFireTime` | `FireSlot` 名义与实际分离 |

`SchedulePlannerTests.swift` 随接口变更改 4 行。

**`--verify-wiring` 第 6 节补 3 项**（接线自检 117 → **125** 项）：

1. 已排槽位的**名义**时刻 = 基准 + 24 h；
2. 抖动**只**落在当次 `[0, jitterMax)`；
3. 偏移量**无第二套算法**。

**GREEN**（PR #17 rebase 到含 #14/#15/#16 的 main 后实测）：

```
swift test         →  Executed 655 tests, with 0 failures (0 unexpected)
--verify-wiring    →  通过 125 项 / 失败 0 项
```

## 六、契约同步

| 文件 | 改动 |
|---|---|
| `docs/ledger/Residue-A10-发布准入执行单-v1.0.md` | 文首加「口径更正（2026-11-28 复核 · P-033）」；§10.1 第 7 条 ④、§阻塞结论、D4 条目同步 |
| `docs/ledger/Residue-Phase3-闸门台账.md` | §5 A-5 行措辞 + D4 条目同步（接线自检项数 125） |
| `CLAUDE.md` / `README.md` / `README.en.md` / `ARCHITECTURE.md` / `.github/workflows/ci.yml` / `release.yml` | 单测数 → 655、接线自检 → 125 |
| `tests/contract/fixtures/doc_claims.json` | 声明 ↔ 实测登记同步（655 / 125） |

**判定域零改动**：`Metrics.swift` / `GateEvaluator` / `Source` 枚举 / 错误码表**一行未动**（E-105 是**已有**码，不是新增）。

## 七、影响面与风险

| 项 | 评估 |
|---|---|
| 判定 / 门槛 / `T` / `K` / `J` / `Source` 枚举 | **未改** |
| 错误码表 | **未改**（沿用 E-105）⇒ `verify_codes.py` 不动 |
| 排程链基准 | 改为**名义基准**（`lastRun`）+ 实际触发时刻（`lastFireAt`）**分存** |
| 存量状态文件 | **不主动改写**（只在内存迁移，下次自然写盘才落新格式） |
| 超时行为 | 新增：到预算未返回 ⇒ 报 **E-105** + **照样排下一次**（不再永久停摆） |
| 超时中的作业 | **不取消**（自己跑到底 + 落断点 + 写 `scan.jsonl`）⇒ 可续扫 |
| 无人值守 | **仍不支持**（`LaunchAgent` / `launchctl` 0 处）⇒ A-10 阻塞结论**不变** |
| 界面 | 新增一条超时提示（E-105 文案），其余界面与文案未动 |

## 八、未解决 / 后续

1. **无人值守启动仍是 0 处** —— App 不开着就不会触发定时任务。这是 A-10 的**真阻塞**之一，需要另开变更单（引入 `LaunchAgent` 属于架构级变更）。
2. **历史漂移无法反推** —— 存量 `lastRun` 只带**最后一次**抖动，累积的漂移没有留痕 ⇒ 迁移后仍可能残留 ≤ `jitterMax` 的偏移（一次抖动量级），**如实不猜**。
3. **超时上限 600 s 与扫描侧同源** —— 若将来扫描侧改预算，壳层**自动跟随**（同一个定义处），无需再改这里。
