# CR-047 · 上游命令边等边抽干输出 · P1 · 管道写满即死锁

> 状态：已实施（2026-11-29 合入 `main` · PR #14 · commit `2f4974e`）
> 变更类型：**修产品代码**（Core 上游命令执行路径）+ **加单测**（6 例）+ 导航项数同步
> 影响面：`ResidueCore/UpstreamCommand.swift`、`ResidueCore/UpstreamPipeDrainer.swift`（新增）、`ResidueCoreTests/UpstreamPipeDrainTests.swift`（新增）
> 风险等级：**P1** —— 触及「按上游命令定位缓存目录」这条真实路径：白名单内的 `npm cache ls` 实测输出 **352101 B / 3498 行** ≫ 管道缓冲 ⇒ 原实现**必然**拖到超时，并把这次定位判成失败
> 回填：**2026-11-29** 补记本单（PR #14 已合入 `main`，但当时缺变更单）—— 补记时按当时实测复核了 RED（见 §五），**未改动任何生产代码**

---

## 一、缺陷

`ResidueApp/Sources/ResidueCore/UpstreamCommand.swift` 的 `UpstreamRunner.run()`（基线 `0e2e096`）是「**先等退出、后一次性读**」：

```swift
while proc.isRunning && Date() < deadline { usleep(10_000) }   // 等待期间一次都不读
…
let data = outPipe.fileHandleForReading.readDataToEndOfFile()  // 退出之后才读
```

两处同源缺陷：

| # | 现象 | 后果 |
|---|---|---|
| 1 | stdout：**等待子进程退出期间一次都不读** | 子进程写满管道缓冲后阻塞在 `write`、**永不退出**；父进程又在等它退出 ⇒ 父子互等 |
| 2 | stderr：`errPipe` **建了却从头到尾没读过** | 子进程往 stderr 写满缓冲一样堵死（「只抽 stdout 而 stderr 照样能堵死」） |

## 二、根因

1. **管道缓冲只有 64 KB 量级**（macOS 惯例），而 `UpstreamRunner` 的保留上限原本也只有 64 KB —— 两个量级撞在一起。
2. ⇒ 子进程写满 ⇒ 阻塞在 `write` ⇒ 永不退出；父进程在等它退出 ⇒ **必然**拖到 `perProbeTimeout`（默认 2 s）。
3. ⇒ 然后**只读到半截输出**（PR #14 实测旧实现 5 s 超时、只读到 12774 行），**并把这次调用判成失败/超时** —— 「白跑一趟」还「查不到」。
4. 这不是理论问题：`npm cache ls` 实测输出 **352101 B / 3498 行**，而这条命令**在 `UpstreamWhitelist` 白名单里** ⇒ 随时会被调用 ⇒ 真实会踩。

## 三、修法

### 3.1 抽干原语（`ResidueCore/UpstreamPipeDrainer.swift`，新增）

一条管道（stdout / stderr）的**后台抽干**读取器：

| 成员 | 语义 |
|---|---|
| `struct Output { let retained: Data; let truncated: Bool }` | 抽干快照：保留的前缀 + 是否**不完整** |
| `static let chunkBytes = 64 * 1024` | 单次 `read` 的字节数 |
| `init(handle: FileHandle, cap: Int)` | `cap = 0` ⇒ 只抽干、**不保留** |
| `func start()` | 起一条后台 `Thread` 持续读 |
| `func waitForCompletion(timeout: TimeInterval) -> Bool` | 等读到 EOF；`false` = 超时（输出可能不完整） |
| `var currentOutput: Output` | **边读边发布**（`NSLock` 保护累计量）—— 调用方随时能看到「已经收到多少」 |
| `func stop()` | 兜底：请求停止抽干 |

**超过 `cap` 之后只停止保留、继续抽干** —— 停了读，子进程照样堵死在 `write` 上，问题原样复现。⇒ **上限只约束内存，不约束读取**。

### 3.2 `run()` 改为「边等边抽干」

- stdout / stderr **各一条**抽干线程；主循环只负责等退出与判超时；
- `perProbeTimeout` / `totalBudget` **判定口径不变**（N6 总预算仍照旧）；
- 保留上限 `maxOutputBytes`：64 KB → **8 MiB**（`UpstreamRunner.init(perProbeTimeout:totalBudget:consumed:maxOutputBytes:)`，默认 `8 * 1024 * 1024`）—— `npm cache ls` 实测 352 KB ⇒ 约 23 倍余量，真实命令不会被截断；又远小于「无上限」，单次探测内存上界可控。

### 3.3 截断：独立事实位，不掺标记串

`RunOutcome.stdoutTruncated: Bool` 单独表达「输出**不完整**」。

**不往 stdout 里塞标记串**（如 `[truncated]`）—— stdout 会被喂给 `SourceRoots.resolve` 当路径用，掺标记会**污染路径**。

### 3.4 超时与收尾

- 超时时**已经收到的输出保留**（`stdout` = 已收到的部分）—— 原实现直接丢成 `nil` ⇒ 丢证据；
- 收尾链：`terminate()` → `stoppedWithin(proc, seconds: 0.5)` 宽限 → 仍不退则 `kill(proc.processIdentifier, SIGKILL)` → `proc.waitUntilExit()` **收尸**（原实现超时不收尸 ⇒ 子进程可能留成僵尸）；
- `drainJoinSeconds = 1.0` 等 EOF。

### 3.5 测试入口

新增 `func execute(cmd:path:args:started:now:) -> RunOutcome`，供测试注入任意可执行文件。**生产唯一调用点仍是 `run()`**，白名单仍**先判、再执行**（不构成绕过）。

## 四、设计取舍

### 4.1 兜底为什么「只请求停止、绝不关读端」

`FileHandle` 抛的是 ObjC 异常（`NSFileHandleOperationException`），**Swift 的 `catch` 接不住** ⇒ 关一个正被阻塞读取的读端，可能让**下一次** `read` 直接崩。
⇒ 兜底只能「请求停止抽干」，让线程最多挂在一次 `read` 上。代价是「最多多挂一条后台线程」，比崩好。

### 4.2 stderr 只抽干、不保留

§5.4 载体 `UpstreamCommand` 字段**一个没动** ⇒ `scan.jsonl.upstreamCommands` **格式不变**。既然载体没有 stderr 字段，保留 stderr 只会变成「内存里有一份、落盘时丢掉」的不一致 —— 故 `cap: 0` 只抽干。

### 4.3 两条线程 vs 一条

stdout / stderr 分开抽干：**合并成一条**会引入「一条慢的拖住另一条」的耦合，且 stderr 写满照样堵死 ⇒ 分开是更小的失败面。

### 4.4 抖动/超时口径一律不动

本单**只修「读管道」这一处**，不碰判定、不碰门槛、不碰错误码表：`perProbeTimeout` / `totalBudget` / `maxOutputBytes` 是**上限**，不是判定口径。

## 五、测试证据

新增 `ResidueApp/Tests/ResidueCoreTests/UpstreamPipeDrainTests.swift`（150 行 / 6 例）：

| # | 用例 | 断言要点 |
|---|---|---|
| ① | 大 stdout 完整且不超时 | `/usr/bin/seq 1 200000`（≈ 1.29 MB）⇒ 200001 行一行不少、`stdoutTruncated == false`、`exitCode == 0`、耗时 < 超时预算 |
| ② | 大 stderr 不死锁 | `sh -c 'seq 1 200000 >&2'` ⇒ 不失败、不超时 |
| ③ | 超上限截断 + 有标记 + **命令仍正常结束** | `cap = 1024` ⇒ `stdoutTruncated == true`、只保留 1024 字节、保留的是**前缀**、`exitCode == 0`（抽干没停） |
| ④ | 超时**保留已收输出** | `printf 'hello\n'; sleep 5`、`perProbeTimeout = 0.5` ⇒ failure 含「超时」、`exitCode == nil`、`stdout == "hello"`、耗时 < 3000 ms |
| ⑤ | 抽干原语超限仍抽干 | 直接测 `UpstreamPipeDrainer`：写端不被堵死（子进程退出码 0）、`truncated == true`、只保留 1024 字节 |
| ⑥ | 兜底不崩 | 写端一直开着 ⇒ 等不到 EOF ⇒ `stop()` 只停「保留」，如实标「不完整」 |

**RED 验证**（**2026-11-29 回填复核**：把 `execute()` 里的 `outDrainer.start()` / `errDrainer.start()` 临时停用 ⇒ 等价旧实现「等待期间不读、事后一次性读」；跑完立刻还原源文件并核对 `git diff` 干净）：

```
$ swift test --filter UpstreamPipeDrainTests/testLargeStdoutIsFullyDrainedAndDoesNotTimeOut   → exit=1
  XCTAssertNil failed: "超时（>5.0 s，N6 单探测预算）" - 大输出不该被判失败（原实现必然超时）
  XCTAssertEqual failed: ("1") is not equal to ("200001") - 200000 行 + 末尾空串，一行都不能少
$ swift test --filter UpstreamPipeDrainTests/testLargeStderrDoesNotDeadlock                    → exit=1
  XCTAssertNil failed: "超时（>5.0 s，N6 单探测预算）" - stderr 写满缓冲一样会堵死子进程 ⇒ 必须抽干 stderr
  XCTAssertLessThan failed: ("7150") is not less than ("5000")
$ swift test --filter UpstreamPipeDrainTests/testOutputBeyondCapIsTruncatedMarkedAndStillFinishes → exit=1
  XCTAssertNil failed: "超时（>5.0 s，N6 单探测预算）" - 抽干若在上限处停下，子进程会堵死 ⇒ 必然超时
  XCTAssertEqual failed: ("Optional(0)") is not equal to ("Optional(1024)") - 只保留上限内的字节
$ swift test --filter UpstreamPipeDrainTests/testTimeoutKeepsAlreadyReceivedOutput            → exit=1
  XCTAssertEqual failed: ("Optional("")") is not equal to ("Optional("hello")") - 超时时已收到的输出必须保留
$ swift test --filter UpstreamPipeDrainTests/testDrainerKeepsDrainingAfterCapReached           → exit=0
$ swift test --filter UpstreamPipeDrainTests/testStopWithoutEOFDoesNotCrash                    → exit=0
```

① ② ③ **必然超时**（等待期不读 ⇒ 子进程写满 64 KB 缓冲后阻塞在 `write` ⇒ 父子互等）⇒ RED 成立；④ 的「超时保留已收输出」在旧实现下拿到的是空串 ⇒ RED 成立；⑤ ⑥ 直接测抽干原语本身，**不受「停用抽干」影响** ⇒ 在 RED 态仍绿（符合预期）。

**GREEN**（PR #14 实测）：

```
swift test  →  Executed 605 tests, with 0 failures (0 unexpected)
```

大输出实测：**1.29 MB / 200000 行耗时 149 ms**（旧实现：5 s 超时 + 只读到 12774 行）。

## 六、契约同步

| 文件 | 改动 |
|---|---|
| `docs/ledger/Residue-Phase3-闸门台账.md` | 增「四之九」节（2026-11-28 · P-012 上游命令边等边抽干）；**2026-11-29 回填**：该节补上指向本单的变更单链接 |
| `CLAUDE.md` / `README.md` / `README.en.md` / `ARCHITECTURE.md` / `.github/workflows/ci.yml` / `release.yml` | 单测数 599 → 605（全局声明行同步） |
| `tests/contract/fixtures/doc_claims.json` | 5 处 `declared` → 605（声明 ↔ 实测登记） |

**契约条文未改**：§5.4 载体字段、`UpstreamWhitelist` 白名单、`perProbeTimeout` / `totalBudget` 口径均未动 ⇒ PRD / R2 无需变更单外的改动。

## 七、影响面与风险

| 项 | 评估 |
|---|---|
| 判定 / 门槛 / `T` / `K` / `J` / `Source` 枚举 | **未改** —— 本变更不碰任何判定 |
| 错误码表 | **未改**（`DiagnosticCode.swift` 一行未动）⇒ `verify_codes.py` 不动 |
| §5.4 载体 | `UpstreamCommand` 字段**一个没动** ⇒ `scan.jsonl.upstreamCommands` 格式不变 |
| 白名单 | 仍在 `run()` 里**先判、再执行**；新增的 `execute(...)` 只是测试入口，生产唯一调用点仍是 `run()` |
| 成功路径 | 行为**不变**（小输出仍照旧拿到）；变的是「大输出**不再必然超时**」 |
| 内存上界 | 单次探测保留 ≤ 8 MiB（stdout）+ 0（stderr）⇒ 上界可控 |
| 进程卫生 | 超时路径现在会 `SIGKILL` + `waitUntilExit()` **收尸** ⇒ 不再留僵尸 |
| 线程 | 每次探测多两条后台线程（探测串行 ⇒ 峰值 2 条） |

## 八、未解决 / 后续

1. **stderr 的内容不保留、不落盘** —— 载体无该字段；上游命令若把关键信息写 stderr，本产品**看不到**（如实不猜）。
2. **`maxOutputBytes` 是固定上限**，不随命令变化 —— 白名单命令的输出量级已知（最大 352 KB 量级），8 MiB 余量充足；真出现超大输出的白名单命令需**另开变更单**调上限。
3. **抽干线程在极端情况下可能停在一次 `read` 上**（兜底路径）—— 代价是「多挂一条线程」，不影响进程退出（§4.1 已说明为何不能关读端）。
