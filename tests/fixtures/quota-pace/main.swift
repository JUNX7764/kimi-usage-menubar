import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

let now = Date(timeIntervalSince1970: 1_800_000_000)
func pace(_ remaining: Double?, _ reset: Date?, duration: TimeInterval = 1_000,
          error: String? = nil, stale: Bool = false) -> QuotaPace? {
    QuotaPace.make(remainingRatio: remaining, reset: reset, now: now,
                   duration: duration, error: error, stale: stale)
}

expect(QuotaPace.fiveHourDuration == 18_000, "5h duration changed")
expect(QuotaPace.sevenDayDuration == 604_800, "7d duration changed")
expect(QuotaPace.monthDuration == 2_592_000, "unknown subscription start must fall back to 30d")
expect(pace(0.75, now.addingTimeInterval(4_500), duration: 18_000)?.referenceRatio == 0.25,
       "5h reference mismatch")
expect(pace(0.5, now.addingTimeInterval(302_400), duration: 604_800)?.referenceRatio == 0.5,
       "7d reference mismatch")
expect(pace(0.25, now.addingTimeInterval(1_944_000), duration: 2_592_000)?.referenceRatio == 0.75,
       "month reference mismatch")
expect(pace(0.4, now.addingTimeInterval(123.44))?.referenceRatio == 0.123,
       "reference must quantize to 0.001")
expect(pace(0.4, now.addingTimeInterval(123.6))?.referenceRatio == 0.124,
       "reference quantization must round, not truncate")

// 从真实的两次独立换月确认取得起点。上期仅在最后一分钟观测过，不能用来推算新一期长度。
let day: TimeInterval = 86_400
func monthHistory(_ length: TimeInterval, firstMonth: Bool = false) -> QuotaCycleSnapshot {
    var state = QuotaCycleState()
    let reducer = QuotaCycleReducer()
    func sample(_ offset: TimeInterval, reset: TimeInterval) {
        reducer.ingest(QuotaObservation(requestStartedAt: now.addingTimeInterval(offset - 1),
                                      observedAt: now.addingTimeInterval(offset),
                                      usedPercent: offset < 0 ? 80 : 0,
                                      resetAt: now.addingTimeInterval(reset)), into: &state)
    }
    if !firstMonth { sample(-60, reset: 0) }
    sample(1, reset: length)
    sample(12, reset: length)
    return QuotaCycleSnapshot(loaded: true, closed: state.closed, current: state.current,
                              pendingTransition: state.pendingTransition, persistenceFailed: false)
}

func monthlyPace(_ snapshot: QuotaCycleSnapshot, at elapsed: TimeInterval, drift: TimeInterval = 0,
                 error: String? = nil, stale: Bool = false) -> QuotaPace? {
    QuotaPace.make(remainingRatio: 0.5, reset: snapshot.current?.expectedResetAt.addingTimeInterval(drift),
                   now: now.addingTimeInterval(elapsed), duration: QuotaPace.monthDuration,
                   error: error, stale: stale, monthlyHistory: snapshot)
}
for length in [28 * day, 29 * day, 30 * day, 31 * day, 31 * day - 3_600] {
    let history = monthHistory(length)
    let opening = monthlyPace(history, at: 12)
    expect(opening?.referenceRatio == 1 && opening?.subscriptionDuration == length,
           "confirmed subscription did not start at 100%: \(length)")
    expect(monthlyPace(history, at: length / 2)?.referenceRatio == 0.5,
           "subscription midpoint was based on an assumed length")
    expect(monthlyPace(history, at: length) == nil && monthlyPace(history, at: 12, stale: true) == nil
           && monthlyPace(history, at: 12, error: "offline") == nil,
           "expired, stale or failed monthly reading drew a pace marker")
}

let shortMonth = monthHistory(28 * day)
expect(monthlyPace(shortMonth, at: day, drift: 120)?.subscriptionDuration == 28 * day + 120
       && monthlyPace(shortMonth, at: day, drift: -120)?.subscriptionDuration == 28 * day - 120,
       "valid reset jitter did not use the displayed reset")
let differentPeriod = monthlyPace(shortMonth, at: 14 * day, drift: 121)
expect(differentPeriod?.subscriptionDuration == nil && differentPeriod?.referenceRatio == 0.467,
       "different reset reused a previous subscription start")
let first = monthlyPace(monthHistory(28 * day, firstMonth: true), at: 12)
expect(first?.subscriptionDuration == nil && first?.referenceRatio == 0.933
       && monthlyPace(monthHistory(31 * day, firstMonth: true), at: 12) == nil,
       "partial first month was treated as a complete subscription")
var incomplete = shortMonth
incomplete.current?.incomplete = true
expect(monthlyPace(incomplete, at: 14 * day)?.referenceRatio == 0.467,
       "incomplete cycle should retain the estimate")
var corrupt = shortMonth
corrupt.current?.startedAt = Date(timeIntervalSince1970: -1e100)
expect(monthlyPace(corrupt, at: 14 * day)?.referenceRatio == 0.467,
       "unrepresentable subscription interval used for allowance")
var moved = shortMonth
moved.current?.expectedResetAt = now.addingTimeInterval(28 * day + 100)
expect(monthlyPace(moved, at: day, drift: 100)?.subscriptionDuration == nil,
       "cumulative drift bypassed the original period boundary")
expect(QuotaPace.make(remainingRatio: 0.5, reset: now.addingTimeInterval(28 * day),
                      now: now.addingTimeInterval(28 * day - 9_000),
                      duration: QuotaPace.fiveHourDuration, monthlyHistory: shortMonth)?.referenceRatio == 0.5,
       "monthly history affected a 5h window sharing its reset")

// 合法端点：恰好重置周期得到 100%；极短正剩余时间量化到 0%，仍完整保留几何。
expect(pace(0, now.addingTimeInterval(1_000))?.referenceRatio == 1, "100% endpoint rejected")
expect(pace(1, now.addingTimeInterval(0.1))?.referenceRatio == 0, "0% quantized endpoint rejected")

// 不可信输入一律无线，不能夹成 0/1。
for bad in [Double.nan, .infinity, -.infinity, -0.001, 1.001] {
    expect(pace(bad, now.addingTimeInterval(500)) == nil, "invalid remaining accepted: \(bad)")
}
expect(pace(nil, now.addingTimeInterval(500)) == nil, "missing remaining accepted")
expect(pace(0.5, nil) == nil, "missing reset accepted")
expect(pace(0.5, now) == nil, "reset == now accepted")
expect(pace(0.5, now.addingTimeInterval(-1)) == nil, "expired reset accepted")
expect(pace(0.5, now.addingTimeInterval(1_001)) == nil, "reset beyond duration accepted")
expect(pace(0.5, now.addingTimeInterval(500), duration: 0) == nil, "zero duration accepted")
expect(pace(0.5, now.addingTimeInterval(500), duration: -.infinity) == nil, "invalid duration accepted")
expect(pace(0.5, now.addingTimeInterval(500), error: "offline") == nil, "error window drew pace")
expect(pace(0.5, now.addingTimeInterval(500), stale: true) == nil, "stale window drew pace")

let high = QuotaPace(referenceRatio: 0.25)
let equal = QuotaPace(referenceRatio: 0.5)
let low = QuotaPace(referenceRatio: 0.75)
expect(high.detail(remainingRatio: 0.75, remainingText: "75%", referenceText: "25%")
       == "剩余 75%，匀速参考 25%，比参考多 50.0 个百分点", "above-reference detail wrong")
expect(equal.detail(remainingRatio: 0.5, remainingText: "50%", referenceText: "50%")
       == "剩余 50%，匀速参考 50%，持平", "equal-reference detail wrong")
expect(low.detail(remainingRatio: 0.25, remainingText: "25%", referenceText: "75%")
       == "剩余 25%，匀速参考 75%，比参考少 50.0 个百分点", "below-reference detail wrong")
let lowRemaining = QuotaPace(referenceRatio: 0)
let detail = lowRemaining.detail(remainingRatio: 0.003, remainingText: "<1%", referenceText: "0%")
expect(detail == "剩余 <1%，匀速参考 0%，比参考多 0.3 个百分点",
       "<1% was treated as zero in delta: \(detail)")
let tiny = lowRemaining.detail(remainingRatio: 0.0001, remainingText: "<1%", referenceText: "0%")
expect(tiny.contains("比参考多 <0.1 个百分点"), "tiny nonzero delta was rounded to zero")
let equalAfterSubtraction = QuotaPace(referenceRatio: 0.2)
expect(equalAfterSubtraction.detail(remainingRatio: 1 - 0.8, remainingText: "20%", referenceText: "20%")
       == "剩余 20%，匀速参考 20%，持平", "subtraction noise was reported as a deficit")
expect(QuotaOverview.allowance(remainingRatio: 1, duration: .greatestFiniteMagnitude) == nil,
       "an overflowing duration must not reach the integer formatter")

// 结构等分只由窗口决定，与 pace 是否有效无关。
expect(QuotaOverview.divisions(for: QuotaPace.fiveHourDuration) == 5, "5h must have five divisions")
expect(QuotaOverview.divisions(for: QuotaPace.sevenDayDuration) == 7, "7d must have seven divisions")
expect(QuotaOverview.divisions(for: QuotaPace.monthDuration) == 4, "30d must have four divisions")
expect(QuotaOverview.divisions(for: nil) == 1 && QuotaOverview.divisions(for: 123) == 1,
       "unknown window fabricated structural dots")

// 可用时长使用完整窗口和原始 Double 余量，reset 不截断 allowance。
expect(QuotaOverview.allowance(remainingRatio: 0.94, duration: QuotaPace.fiveHourDuration)
       == "匀速折合 4 小时 42 分", "5h allowance mismatch")
expect(QuotaOverview.allowance(remainingRatio: 0.96, duration: QuotaPace.sevenDayDuration)
       == "匀速折合 6 天 17 小时", "7d allowance mismatch")
expect(QuotaOverview.allowance(remainingRatio: 0.5, duration: QuotaPace.monthDuration)
       == "匀速折合 15 天", "30d allowance mismatch")
expect(QuotaOverview.allowance(remainingRatio: 1, duration: QuotaPace.monthDuration)
       == "匀速折合 30 天", "full 30d allowance mismatch")
expect(QuotaOverview.allowance(remainingRatio: 0.0001, duration: QuotaPace.fiveHourDuration)
       == "匀速折合 不足 1 分钟", "raw <1% allowance was truncated to zero")
expect(QuotaOverview.allowance(remainingRatio: 0, duration: QuotaPace.sevenDayDuration)
       == "本轮额度已用完", "exhausted allowance mismatch")
for invalid in [Double.nan, .infinity, -.infinity, -0.001, 1.001] {
    expect(QuotaOverview.allowance(remainingRatio: invalid, duration: 1_000) == nil,
           "invalid allowance remaining accepted: \(invalid)")
}
expect(QuotaOverview.allowance(remainingRatio: nil, duration: 1_000) == nil
       && QuotaOverview.allowance(remainingRatio: 0.5, duration: 0) == nil
       && QuotaOverview.allowance(remainingRatio: 0.5, duration: .infinity) == nil,
       "missing allowance input or invalid duration accepted")

func comparisonDetail(_ remaining: Double, _ reference: Double,
                      duration: TimeInterval = QuotaPace.fiveHourDuration) -> String? {
    QuotaOverview.comparison(remainingRatio: remaining,
        pace: QuotaPace(referenceRatio: reference), duration: duration)?.detail
}
expect(comparisonDetail(0.94, 0.55) == "匀速折合 4 小时 42 分 · 比参考多 39 个百分点",
       "above-reference Double comparison mismatch")
expect(comparisonDetail(0.5, 0.5) == "匀速折合 2 小时 30 分 · 与参考持平",
       "equal comparison mismatch")
expect(comparisonDetail(1 - 0.8, 0.2)?.hasSuffix("与参考持平") == true,
       "the quota comparison bar must ignore subtraction noise")
expect(comparisonDetail(0.4, 0.5) == "匀速折合 2 小时 · 比参考少 10 个百分点",
       "below-reference comparison mismatch")
expect(comparisonDetail(0.003, 0) == "匀速折合 不足 1 分钟 · 比参考多 0.3 个百分点",
       "<1% was degraded to an Int comparison")
expect(comparisonDetail(0.0001, 0) == "匀速折合 不足 1 分钟 · 比参考多 <0.1 个百分点",
       "tiny nonzero comparison lost its direction")
expect(comparisonDetail(0, 0.5, duration: QuotaPace.sevenDayDuration)
       == "本轮额度已用完 · 比参考少 50 个百分点", "exhausted comparison mismatch")
expect(comparisonDetail(0.5, 0.65, duration: QuotaPace.monthDuration)
       == "匀速折合 15 天 · 比参考少 15 个百分点", "30d comparison used another window")
let rawComparison = QuotaOverview.comparison(remainingRatio: 0.003,
    pace: QuotaPace(referenceRatio: 0), duration: QuotaPace.fiveHourDuration)
expect(rawComparison.map { abs($0.difference - 0.3) < 0.000_001 } == true,
       "comparison did not retain the raw percentage-point delta")
expect(QuotaOverview.comparison(remainingRatio: 0.5,
           pace: QuotaPace(referenceRatio: 0.5), duration: nil) == nil
       && QuotaOverview.comparison(remainingRatio: 0.5,
           pace: QuotaPace(referenceRatio: 0.5), duration: 1_000, resetElapsed: true) == nil
       && QuotaOverview.comparison(remainingRatio: 0.5,
           pace: QuotaPace(referenceRatio: 0.5), duration: 1_000, degraded: true) == nil
       && QuotaOverview.comparison(remainingRatio: 0.5, pace: nil, duration: 1_000) == nil
       && QuotaOverview.comparison(remainingRatio: 0.5,
           pace: QuotaPace(referenceRatio: .nan), duration: 1_000) == nil,
       "unavailable/abnormal comparison did not degrade")

// reset：今天/明天、最后一小时、到期和完整原时间；fresh=false 不制造倒计时。
var calendar = Calendar(identifier: .gregorian)
calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
let resetNow = calendar.date(from: DateComponents(year: 2026, month: 12, day: 15,
                                                  hour: 10, minute: 15))!
let nextMinute = QuotaOverview.resetPresentation(resetNow.addingTimeInterval(1),
                                                 now: resetNow, calendar: calendar)
let oneHour = QuotaOverview.resetPresentation(resetNow.addingTimeInterval(3_600),
                                              now: resetNow, calendar: calendar)
let far = QuotaOverview.resetPresentation(resetNow.addingTimeInterval(3_601),
                                          now: resetNow, calendar: calendar)
let tomorrow = QuotaOverview.resetPresentation(resetNow.addingTimeInterval(86_400),
                                               now: resetNow, calendar: calendar)
let elapsed = QuotaOverview.resetPresentation(resetNow, now: resetNow, calendar: calendar)
func warns(_ remaining: Double, _ reference: Double, _ reset: QuotaOverview.ResetPresentation?) -> Bool {
    QuotaOverview.comparison(remainingRatio: remaining, pace: QuotaPace(referenceRatio: reference),
                             duration: QuotaPace.fiveHourDuration)?.needsWarning(reset: reset) == true
}
expect(warns(0.19, 0.23, far) && warns(0, 0.5, far)
       && !warns(1 - 0.8, 0.23, far) && !warns(0.2, 0.23, far)
       && !warns(0.1, 0.1, far) && !warns(0.19, 0.15, far)
       && !warns(0.1, 0.3, oneHour) && !warns(0.1, 0.3, elapsed)
       && !warns(0.1, 0.3, nil), "tight quota warning boundaries changed")
expect(nextMinute?.text == "1 分钟后重置 · 今天 10:15"
       && nextMinute?.phase == .approaching
       && nextMinute?.originalTime == "12-15 周二 10:15 重置",
       "next-minute reset or original time mismatch: \(String(describing: nextMinute))")
expect(oneHour?.text == "1 小时后重置 · 今天 11:15" && oneHour?.phase == .approaching,
       "one-hour reset boundary mismatch")
expect(far?.text == "今天 11:15 重置" && far?.phase == .scheduled,
       "today reset mismatch")
expect(tomorrow?.text == "明天 10:15 重置" && tomorrow?.phase == .scheduled,
       "tomorrow reset mismatch")
expect(elapsed?.text == "等待重置确认" && elapsed?.phase == .elapsed
       && elapsed?.originalTime == "12-15 周二 10:15 重置",
       "elapsed reset did not retain its original time")
expect(QuotaOverview.resetPresentation(resetNow.addingTimeInterval(30), now: resetNow,
                                       fresh: false, calendar: calendar)?.phase == .scheduled
       && QuotaOverview.resetPresentation(resetNow.addingTimeInterval(-1), now: resetNow,
                                          calendar: calendar)?.phase == .elapsed
       && QuotaOverview.resetPresentation(nil, now: resetNow, calendar: calendar) == nil,
       "stale/elapsed/missing reset presentation mismatch")

print("QuotaPace pure regression: PASS")
