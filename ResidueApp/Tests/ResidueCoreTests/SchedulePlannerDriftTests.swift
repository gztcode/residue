import XCTest
@testable import ResidueCore

/// P-011（错峰抖动逐日累积）与 P-014（挂住不重排）的可测原语。
///
/// 这两件事都发生在 Core 的纯函数里，所以能在**秒级**内把 30 天 / 180 天跑完，
/// 不必等真跑一天（真跑一天只能证明「没漂」，证不了「漂了多少」）。
final class SchedulePlannerDriftTests: XCTestCase {

    private let day: TimeInterval = 24 * 3600
    /// 一天的正中间（UTC 12:00 附近），保证「名义基准 + 抖动」不跨天桶。
    private let midDay = Date(timeIntervalSince1970: 1_700_049_600)
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - P-011 · 抖动不累积

    /// 逐轮排程：**名义基准每轮恰好 +1 个间隔**，抖动只落在当次那一格。
    func testNominalChainAdvancesExactlyOneIntervalPerRound() {
        let policy = SchedulePolicy.default
        var nominal: Date? = nil
        var fireAt = t0

        for round in 0..<30 {
            let slot = SchedulePlanner.fireSlot(lastNominal: nominal, now: fireAt, policy: policy)
            if let previous = nominal {
                XCTAssertEqual(
                    slot.nominal.timeIntervalSince(previous), policy.dailyInterval, accuracy: 0.001,
                    "第 \(round) 轮的名义基准不是恰好 +24 h（抖动渗进了基准）"
                )
            }
            let offset = slot.fireAt.timeIntervalSince(slot.nominal)
            XCTAssertEqual(offset, SchedulePlanner.jitter(for: slot.nominal, policy: policy), accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(offset, 0, "抖动不得为负")
            XCTAssertLessThan(offset, policy.jitterMax, "抖动必须落在 [0, jitterMax)")
            nominal = slot.nominal
            fireAt = slot.fireAt
        }
    }

    /// 180 天：实际触发时刻相对「名义网格」的偏移**恒定有界**，不随天数增长。
    ///
    /// 旧实现（基准 = 实际触发时刻）的偏移是**逐日累加**的（每天 +≈30 min），
    /// 30 天就是 +15.8 h。这里断言 180 天后偏移仍在 `jitterMax` 之内。
    func testDriftStaysBoundedOverOneHundredEightyDays() {
        let policy = SchedulePolicy.default
        var nominal: Date? = nil
        var fireAt = t0
        var worstDrift: TimeInterval = 0

        for round in 0..<180 {
            let slot = SchedulePlanner.fireSlot(lastNominal: nominal, now: fireAt, policy: policy)
            // 理想网格：t0 + round × 24 h（抖动不该让它越走越远）
            let ideal = t0.addingTimeInterval(Double(round) * day)
            worstDrift = max(worstDrift, abs(slot.fireAt.timeIntervalSince(ideal)))
            nominal = slot.nominal
            fireAt = slot.fireAt
        }

        XCTAssertLessThan(
            worstDrift, policy.jitterMax,
            "180 天后的漂移必须仍在一次抖动之内（旧实现 30 天就 +15.8 h）"
        )
    }

    /// 新旧两条链的对照：旧链（基准 = 实际触发时刻）**逐日累积**，新链不累积。
    ///
    /// 旧公式用**生产原语**按旧顺序组合（`nextFireDate` → `jitter`），
    /// 不是把生产逻辑抄一份 —— 这里要证明的是「顺序」本身就会累积。
    ///
    /// 均值口径：**30 个间隔**（31 个槽位），即 `(F_30 − F_0) / 30`。
    func testLegacyChainAccumulatesWhileNewChainDoesNot() {
        let policy = SchedulePolicy.default

        // 旧链：`lastRun` 存的是**实际触发时刻**，下一轮的基准又从它出发
        var legacyActual = t0
        for _ in 0..<30 {
            let base = SchedulePlanner.nextFireDate(lastRun: legacyActual, now: legacyActual, policy: policy)
            legacyActual = base.addingTimeInterval(SchedulePlanner.jitter(for: base, policy: policy))
        }
        let legacyMean = legacyActual.timeIntervalSince(t0) / 30

        // 新链：基准恒为名义时刻。31 个槽位 = 30 个间隔。
        var nominal: Date? = nil
        var fireAt = t0
        var firstFireAt: Date?
        for _ in 0..<31 {
            let slot = SchedulePlanner.fireSlot(lastNominal: nominal, now: fireAt, policy: policy)
            nominal = slot.nominal
            fireAt = slot.fireAt
            if firstFireAt == nil { firstFireAt = fireAt }
        }
        guard let first = firstFireAt else { return XCTFail("新链没有排出任何一轮") }
        let newMean = fireAt.timeIntervalSince(first) / 30

        XCTAssertGreaterThan(legacyMean, day + 60, "旧链的间隔均值必须大于 24 h（这正是缺陷本身）")
        XCTAssertEqual(newMean, day, accuracy: policy.jitterMax / 30, "新链的间隔均值必须仍是 24 h")
    }

    /// 抖动只作用于**当次**：相邻两次实际触发时刻的间隔必须落在 `24 h ± jitterMax` 内。
    ///
    /// 旧实现里这个间隔是 `24 h + 当次抖动`，逐轮把基准往后推；新实现里
    /// 基准恒为名义时刻 ⇒ 间隔只被**两次抖动的差**影响（有界，不增长）。
    func testEachIntervalStaysWithinOneJitterOfOneDay() {
        let policy = SchedulePolicy.default
        var nominal: Date? = nil
        var fireAt = t0
        var previousFireAt: Date?

        for _ in 0..<31 {
            let slot = SchedulePlanner.fireSlot(lastNominal: nominal, now: fireAt, policy: policy)
            nominal = slot.nominal
            fireAt = slot.fireAt
            if let previous = previousFireAt {
                let interval = fireAt.timeIntervalSince(previous)
                XCTAssertGreaterThan(interval, day - policy.jitterMax, "间隔不得短于 24 h − jitterMax")
                XCTAssertLessThan(interval, day + policy.jitterMax, "间隔不得长于 24 h + jitterMax")
            }
            previousFireAt = fireAt
        }
    }

    /// 旧语义迁移：把「实际跑完时刻」反推成名义基准。
    ///
    /// 旧文件里的 `lastRun` = 实际跑完时刻（含最后一次抖动）⇒ 直接当基准用会多出 ≤ `jitterMax`。
    /// 迁移后应还原到名义基准（同一「天桶」下精确，跨桶时留 ≤ `jitterMax` 的残差）。
    func testNominalAnchorFromLegacyRemovesLastJitter() {
        let policy = SchedulePolicy.default
        let jitter = SchedulePlanner.jitter(for: midDay, policy: policy)
        let legacy = midDay.addingTimeInterval(jitter)

        let anchor = SchedulePlanner.nominalAnchorFromLegacy(lastRun: legacy, policy: policy)

        XCTAssertEqual(anchor.timeIntervalSince(midDay), 0, accuracy: 1)
        XCTAssertLessThanOrEqual(anchor.timeIntervalSince(legacy), 0)
        XCTAssertGreaterThan(anchor.timeIntervalSince(legacy), -policy.jitterMax)
    }

    /// **壳层纪律**：到点触发时必须沿用排 Timer 时算好的槽位，不能拿 `now` 重算。
    ///
    /// 到点那一刻 `now = 名义时刻 + 抖动`，而 `fireSlot(lastNominal:now:)` 内部的
    /// `nextFireDate` 会 `max(due, now)` 选中 `now` ⇒ 抖动被当成新的名义基准。
    /// 这条用例把两种纪律并排跑：重算的那条**必然漂**，沿用的那条均值恒为 24 h。
    ///
    /// （这条用例是从壳层缺陷反推出来的：Core 一直算得对，是 `ScheduledRunner`
    /// 在到点后重算才把抖动写回基准 —— 见 `ScheduledRunner.armedSlot`。）
    func testRecomputingAtFireTimeDriftsWhileCarryingArmedSlotDoesNot() {
        let policy = SchedulePolicy.default
        let rounds = 30

        // 反例：到点用 now 重算（旧壳层的行为）
        var recomputedNominal = t0
        var clock = t0
        for _ in 0..<rounds {
            let armed = SchedulePlanner.fireSlot(
                lastNominal: recomputedNominal, now: clock, policy: policy
            )
            clock = armed.fireAt
            let atFire = SchedulePlanner.fireSlot(
                lastNominal: recomputedNominal, now: clock, policy: policy
            )
            XCTAssertEqual(atFire.nominal, clock, "反例成立的前提：重算会把抖动读成新的名义时刻")
            recomputedNominal = atFire.nominal
        }
        let driftedMean = clock.timeIntervalSince(t0) / Double(rounds)

        // 规格：沿用已排槽位，下一轮用 `decision.nextSlot`
        // 与壳层同构：`start()` 排 slot_0，到点后由 `settle` 交回 slot_1 …
        var slot = SchedulePlanner.fireSlot(lastNominal: t0, now: t0, policy: policy)
        let firstArmedFireAt = slot.fireAt
        for _ in 0..<rounds {
            let decision = SchedulePlanner.decision(
                slot: slot, firedAt: slot.fireAt, settledAt: slot.fireAt,
                execution: .completed, policy: policy
            )
            slot = decision.nextSlot
            XCTAssertEqual(
                slot.fireAt.timeIntervalSince(slot.nominal),
                SchedulePlanner.jitter(for: slot.nominal, policy: policy),
                accuracy: 0.001, "下一槽位的偏移只能来自抖动，不能来自上一轮"
            )
        }
        // 均值口径与旧链一致：**30 个间隔**（首尾两次实际触发时刻之差 / 30）。
        let carriedMean = slot.fireAt.timeIntervalSince(firstArmedFireAt) / Double(rounds)

        XCTAssertGreaterThan(driftedMean, day + 600, "到点重算必须可复现地漂（否则这条用例失去意义）")
        XCTAssertEqual(carriedMean, day, accuracy: policy.jitterMax / Double(rounds))
    }

    // MARK: - P-014 · 挂住也要排下一次

    /// 超时**照样排下一次**：完成与超时给出**同一个** `nextFireAt`。
    ///
    /// 两条路的收尾时刻**故意不同**（跑完 30 s vs 卡满预算 600 s），
    /// 断言「执行结果不影响排程」在真实时序下依然成立。
    func testTimedOutStillSchedulesNextRun() {
        let policy = SchedulePolicy.default
        let slot = SchedulePlanner.fireSlot(lastNominal: t0, now: t0, policy: policy)

        let completed = SchedulePlanner.decision(
            slot: slot, firedAt: slot.fireAt,
            settledAt: slot.fireAt.addingTimeInterval(30),
            execution: .completed, policy: policy
        )
        let timedOut = SchedulePlanner.decision(
            slot: slot, firedAt: slot.fireAt,
            settledAt: slot.fireAt.addingTimeInterval(ScanEngine.fullScanTimeout),
            execution: .timedOut, policy: policy
        )

        XCTAssertEqual(timedOut.nextNominal, completed.nextNominal, "超时不许改变下一次的名义时刻")
        XCTAssertEqual(timedOut.nextFireAt, completed.nextFireAt, "超时不许改变下一次的触发时刻")
        XCTAssertEqual(timedOut.execution, .timedOut, "执行结果必须如实带出去（调用方据此报 E-105）")
        XCTAssertGreaterThan(timedOut.nextFireAt, timedOut.firedAt, "下一次必须排到将来")
    }

    /// 超时不许把名义链推后 —— 否则「超时一次」就等于「漂一次」。
    func testTimeoutDoesNotShiftNominalChain() {
        let policy = SchedulePolicy.default
        let slot = SchedulePlanner.fireSlot(lastNominal: t0, now: t0, policy: policy)

        let decision = SchedulePlanner.decision(
            slot: slot, firedAt: slot.fireAt,
            settledAt: slot.fireAt.addingTimeInterval(ScanEngine.fullScanTimeout),
            execution: .timedOut, policy: policy
        )

        XCTAssertEqual(
            decision.nextNominal.timeIntervalSince(slot.nominal), policy.dailyInterval, accuracy: 0.001,
            "超时后名义链仍应恰好 +24 h"
        )
    }

    /// 晚了很多才结束（补跑）⇒ 名义基准**重锚到当下**，而不是追补多轮。
    func testOverdueRunReanchorsToNow() {
        let policy = SchedulePolicy.default
        let slot = SchedulePlanner.fireSlot(lastNominal: t0, now: t0, policy: policy)
        let late = t0.addingTimeInterval(3 * day)

        let decision = SchedulePlanner.decision(
            slot: slot, firedAt: slot.fireAt, settledAt: late,
            execution: .timedOut, policy: policy
        )

        XCTAssertEqual(decision.nextNominal, late, "补跑只补一次，不追补 3 轮")
    }

    /// 名义基准与实际触发时刻必须**分开**：同一轮里两者差一次抖动。
    func testFireSlotSeparatesNominalFromActualFireTime() {
        let policy = SchedulePolicy.default
        let slot = SchedulePlanner.fireSlot(lastNominal: nil, now: t0, policy: policy)

        XCTAssertEqual(slot.nominal, t0, "从未运行时名义基准就是当下")
        XCTAssertEqual(
            slot.fireAt.timeIntervalSince(slot.nominal),
            SchedulePlanner.jitter(for: t0, policy: policy),
            accuracy: 0.001
        )
    }
}
