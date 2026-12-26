import Foundation

/// 单个额度窗口的匀速参考。参考比例按 0.001 量化，避免 10 秒快轮制造无意义的面板重建。
/// 本类型只做确定性计算，不读取时钟、凭据、网络或偏好；调用方显式传入同一个 now。
struct QuotaPace: Equatable {
    static let fiveHourDuration: TimeInterval = 18_000
    static let sevenDayDuration: TimeInterval = 604_800
    /// 月度窗口的布局标识，也是尚未确认本期起点时的估算时长。
    static let monthDuration: TimeInterval = 2_592_000

    /// 1 - 0.8 与 0.2 只相差一个浮点尾数。过滤相减误差，保留真实的小额差值。
    static func difference(remaining: Double, reference: Double) -> Double {
        let delta = remaining - reference
        return abs(delta) <= Double.ulpOfOne ? 0 : delta * 100
    }

    /// 距离重置的窗口时长占比 T；范围 0…1，已与面板等值比较共用量化结果。
    let referenceRatio: Double
    /// 本期已确认时供匀速折合时长复用。固定窗口和未知起点的月份均为 nil。
    let subscriptionDuration: TimeInterval?

    init(referenceRatio: Double, subscriptionDuration: TimeInterval? = nil) {
        self.referenceRatio = referenceRatio
        self.subscriptionDuration = subscriptionDuration
    }

    /// 只用自然换月确认的起点。重置日期按历史规则比对，计算时取本次显示的截止时间。
    private static func confirmedMonthDuration(_ history: QuotaCycleSnapshot?, reset: Date,
                                               now: Date) -> TimeInterval? {
        guard let history, history.loaded, let current = history.current,
              current.startKind == .observedTransition, !current.incomplete, current.end == nil,
              let start = current.startedAt, start <= now, start <= current.firstObservedAt,
              current.matchesReset(reset) else { return nil }
        let interval = reset.timeIntervalSince(start)
        // 历史来自磁盘，异常大的有限时间也可能让折合时长转整数时溢出。
        return interval > 0 && interval < Double(Int.max) ? interval : nil
    }

    /// T = (reset - now) / duration。任何不可信输入都返回 nil，不把异常硬夹成 0/1。
    static func make(remainingRatio: Double?, reset: Date?, now: Date,
                     duration: TimeInterval, error: String? = nil,
                     stale: Bool = false, monthlyHistory: QuotaCycleSnapshot? = nil) -> QuotaPace? {
        guard error == nil, !stale,
              let remainingRatio, remainingRatio.isFinite,
              (0...1).contains(remainingRatio),
              let reset, duration.isFinite, duration > 0 else { return nil }
        let subscription = duration == monthDuration
            ? confirmedMonthDuration(monthlyHistory, reset: reset, now: now) : nil
        let fullDuration = subscription ?? duration
        let timeRemaining = reset.timeIntervalSince(now)
        guard timeRemaining.isFinite, timeRemaining > 0,
              timeRemaining <= fullDuration else { return nil }
        let rawRatio = timeRemaining / fullDuration
        let quantized = (rawRatio * 1_000).rounded() / 1_000
        return QuotaPace(referenceRatio: quantized, subscriptionDuration: subscription)
    }

    /// 剩余 R 与匀速参考 T 的完整说明。remainingText 由调用方用原始 R 格式化，
    /// 因而 Kimi 的 <1% 只影响展示，不会在差值计算里被当成 0%。
    func detail(remainingRatio: Double, remainingText: String,
                referenceText: String) -> String {
        let base = "剩余 \(remainingText)，匀速参考 \(referenceText)"
        let difference = Self.difference(remaining: remainingRatio, reference: referenceRatio)
        guard difference != 0 else { return base + "，持平" }
        let magnitude = abs(difference)
        // 参考已量化到 0.1 个百分点；更小的原始差值仍须保留方向，不能显示成 0.0。
        let magnitudeText = magnitude < 0.05
            ? "<0.1"
            : String(format: "%.1f", magnitude)
        return base + "，比参考\(difference > 0 ? "多" : "少") \(magnitudeText) 个百分点"
    }
}
