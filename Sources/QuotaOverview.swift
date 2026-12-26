import Foundation

/// 额度窗口的结构刻度、匀速可用时长和 reset 展示。所有输入均由调用方显式传入；
/// 不读取时钟、凭据、网络或偏好，也不把剩余比例取整后再参与计算。
enum QuotaOverview {
    static let awaitingReset = "等待重置确认"

    // 已用 80% 时 1 - 0.8 略小于 0.2，展示、着色和提醒共用同一边界。
    static func belowWarningThreshold(_ ratio: Double) -> Bool { ratio < 0.2 - 1e-12 }

    struct ResetPresentation: Equatable {
        enum Phase: Equatable {
            case scheduled
            case approaching
            case elapsed
        }

        let phase: Phase
        let text: String
        /// 不受今天/明天或倒计时缩写影响的完整 reset 时间，供 tooltip 与 VoiceOver 使用。
        let originalTime: String
    }

    struct Comparison: Equatable {
        let remainingRatio: Double
        let referenceRatio: Double
        let allowance: String

        /// 原始剩余比例与匀速参考之间的百分点差；不使用 Int 百分比。
        var difference: Double { QuotaPace.difference(remaining: remainingRatio, reference: referenceRatio) }

        var status: String {
            let difference = self.difference
            guard difference != 0 else { return "与参考持平" }
            let magnitude = abs(difference)
            // 与 QuotaPace.detail 一致：微小但非零的差值不能显示成 0，也不能误报进度正常。
            let text: String
            if magnitude < 0.05 {
                text = "<0.1"
            } else {
                let oneDecimal = String(format: "%.1f", magnitude)
                text = oneDecimal.hasSuffix(".0") ? String(oneDecimal.dropLast(2)) : oneDecimal
            }
            return "比参考\(difference > 0 ? "多" : "少") \(text) 个百分点"
        }

        var detail: String { allowance + " · " + status }

        /// 缩写时间，保留差值单位，不把百分点误作相对变化率。
        var compactDetail: String {
            let time = allowance.replacingOccurrences(of: "匀速折合 ", with: "折合")
                .replacingOccurrences(of: "小时", with: "h")
                .replacingOccurrences(of: "分钟", with: "分")
                .replacingOccurrences(of: " ", with: "")
            let shortStatus = status.replacingOccurrences(of: "比参考", with: "")
                .replacingOccurrences(of: " ", with: "")
            return time + " · " + shortStatus
        }

        /// 有效窗口最后一小时已有倒计时。仅当余额不足两成且用得比匀速快时主动提示。
        func needsWarning(reset: ResetPresentation?) -> Bool {
            reset?.phase == .scheduled && belowWarningThreshold(remainingRatio) && difference < -1e-10
        }
    }

    /// 圆点属于窗口结构而非 pace：5h / 7d / Kimi 月度 30d 分别为 5 / 7 / 4 等分。
    static func divisions(for duration: TimeInterval?) -> Int {
        switch duration {
        case QuotaPace.fiveHourDuration?: return 5
        case QuotaPace.sevenDayDuration?: return 7
        case QuotaPace.monthDuration?: return 4
        default: return 1
        }
    }

    /// 按完整窗口的标准速度折算余量；reset 只影响匀速差值，不截断可用时长。
    static func allowance(remainingRatio: Double?, duration: TimeInterval) -> String? {
        guard let remainingRatio, remainingRatio.isFinite, (0...1).contains(remainingRatio),
              duration.isFinite, duration > 0, duration < Double(Int.max) else { return nil }
        if remainingRatio == 0 { return "本轮额度已用完" }
        return "匀速折合 " + timeText(duration * remainingRatio)
    }

    static func comparison(remainingRatio: Double?, pace: QuotaPace?, duration: TimeInterval?,
                           resetElapsed: Bool = false, degraded: Bool = false) -> Comparison? {
        guard !resetElapsed, !degraded, let duration,
              let remainingRatio, remainingRatio.isFinite, (0...1).contains(remainingRatio),
              let pace, pace.referenceRatio.isFinite, (0...1).contains(pace.referenceRatio),
              let allowance = allowance(remainingRatio: remainingRatio, duration: duration) else { return nil }
        return Comparison(remainingRatio: remainingRatio,
                          referenceRatio: pace.referenceRatio,
                          allowance: allowance)
    }

    private static func timeText(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "不足 1 分钟" }
        let minutes = Int((seconds / 60).rounded())
        if minutes >= 1_440 {
            let hours = Int((seconds / 3_600).rounded())
            let rest = hours % 24
            return "\(hours / 24) 天" + (rest == 0 ? "" : " \(rest) 小时")
        }
        if minutes >= 360 { return "\(Int((seconds / 3_600).rounded())) 小时" }
        if minutes < 60 { return "\(minutes) 分钟" }
        let rest = minutes % 60
        return "\(minutes / 60) 小时" + (rest == 0 ? "" : " \(rest) 分")
    }

    private static func formatted(_ date: Date, _ format: String, calendar: Calendar) -> String {
        // 每次仅构造展示所需的轻量 formatter，并显式绑定调用方日历，便于固定时区离线回归。
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    static func resetPresentation(_ reset: Date?, now: Date, fresh: Bool = true,
                                  calendar: Calendar = .autoupdatingCurrent) -> ResetPresentation? {
        guard let reset else { return nil }
        let remaining = reset.timeIntervalSince(now)
        guard remaining.isFinite else { return nil }
        let originalTime = formatted(reset, "MM-dd EEE HH:mm", calendar: calendar) + " 重置"
        if remaining <= 0 {
            return .init(phase: .elapsed, text: awaitingReset, originalTime: originalTime)
        }

        let displayTime: String
        if calendar.isDate(reset, inSameDayAs: now) {
            displayTime = "今天 \(formatted(reset, "HH:mm", calendar: calendar))"
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
                  calendar.isDate(reset, inSameDayAs: tomorrow) {
            displayTime = "明天 \(formatted(reset, "HH:mm", calendar: calendar))"
        } else {
            displayTime = formatted(reset, "MM-dd EEE HH:mm", calendar: calendar)
        }

        // 数据已过期时不制造不断倒数的新鲜感；今天/明天与完整原时间仍然保留。
        if fresh && remaining <= 3_600 {
            let minutes = Int(ceil(remaining / 60))
            let interval = minutes == 60 ? "1 小时后重置" : "\(minutes) 分钟后重置"
            return .init(phase: .approaching,
                         text: "\(interval) · \(displayTime)", originalTime: originalTime)
        }
        return .init(phase: .scheduled, text: displayTime + " 重置", originalTime: originalTime)
    }
}
