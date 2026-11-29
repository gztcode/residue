## 这个 PR 改了什么

<!-- 一句话说清。涉及契约变更时给出 CR 单号（如 CR-047）。 -->

- 变更单 / 文档：`docs/changes/…` 或 `docs/ledger/…`

## 必勾项

- [ ] **文档已更新**（`docs/changes` 或 `docs/ledger`）—— 契约变更**必须**有变更单，代码与文档对不上就是缺陷
- [ ] **本地等价门禁已全跑并贴原始输出**（见下方清单；**贴原始数字**，不要写「已通过」三个字）
- [ ] **没有放宽任何校验闸门** —— `tests/contract/**`、`scripts/**`、`tools/**`、`.github/workflows/**` 的阈值、脚本、断言逻辑**一行未改**；声明计数只允许**按实测值同步**（见下方「声明计数是否需要同步」）
- [ ] 判定域零改动：`Core/Metrics.swift`、`Core/GateEvaluator.swift`、`Source` 枚举、错误码表**未动**（除非本 PR 就是改它们，且已附变更单）
- [ ] 删除路径仍是 **rename 到废纸篓**（`Core/TrashExecutor.swift` 全文无 `rm` / `unlink`）
- [ ] 「未知」如实显示「无法判定」—— **不显示 0、不猜**（`nil ≠ 0`）

## 风险等级

<!-- P0 / P1 / P2，并写清**后果**（会删错文件 / 静默退化 / 只是文案）。 -->

- 级别：
- 后果：

## 本地等价门禁（逐项贴原始输出）

> **GitHub Actions 不可用时（账户计费、job 起不来），本地这套就是等价门禁。**
> 在 `ResidueApp/` 下跑前三条，在**仓库根**跑后一条；命令**不要加 `| tail -N`**（失败时详情会被截掉）。

```bash
# ① 编译 + 单测（ResidueApp/）
cd ResidueApp && swift build && swift build -c release && swift test

# ② 码表 / 界面禁算术 / 接线自检（ResidueApp/）
cd ResidueApp && python3 scripts/verify_codes.py && ./scripts/verify_a9.sh \
  && swift run --disable-sandbox ResidueApp --verify-wiring /tmp/residue-wiring

# ③ 产物结构（ResidueApp/）
cd ResidueApp && ./scripts/make_app.sh && ./scripts/verify_a5.sh

# ④ 契约基线 + 声明对账 + 自动化脚本自测（仓库根）
cd <repo-root> && ./tests/contract/check_all.sh && python3 tests/contract/verify_r2.py \
  && python3 tests/contract/verify_counts.py && python3 tests/contract/verify_doc_claims.py \
  && ./tools/auto/poll.sh --self-test
```

贴在这里（**原始数字**）：

```
swift build          → OK
swift build -c release → OK
swift test           → Executed N tests, with 0 failures (0 unexpected)
verify_codes         → N/N
verify_a9            → N/N
--verify-wiring      → 通过 N 项 / 失败 0 项
make_app.sh          → OK
verify_a5            → 通过 N 项 / 失败 0 项 / 未覆盖 N 项
check_all            → ✅ 全部校验通过
verify_r2            → ✅
verify_counts        → ✅
verify_doc_claims    → 一致 N 条 / 不一致 0 条
poll.sh --self-test  → 退出码 0
```

## 声明计数是否需要同步

<!--
新增/删除 `docs/` 下的 `.md` 会改变「契约文档总份数」——
`CLAUDE.md` 的两处数字**和** `tests/contract/fixtures/doc_claims.json` 里 `docs_md` 的 `declared`
**都要**按实测改（登记值 ≠ 实测值 ⇒ `verify_doc_claims` 报红）。
同理：单测数、a9 项数、码表项数、接线自检项数 —— 改了代码就要按实测同步。
-->

- [ ] 同步了（列出改了哪些声明、实测值多少）：

## 合并后

- [ ] 合并到 `main` 后**重跑**一遍本地门禁（rebase 后的实测值可能与本 PR 不同）
