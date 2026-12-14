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
expect(QuotaPace.monthDuration == 2_592_000, "month must use fixed 30d")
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

print("QuotaPace pure regression: PASS")
