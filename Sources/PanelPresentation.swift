import AppKit
import Foundation

// MARK: - 阅读位置（只记录卡片标识与相对偏移，不持有视图或账号数据）

struct KimiPanelReadingPosition {
    let card: KimiPanelCardID?
    let distance: CGFloat
    let scrollY: CGFloat

    static func top(of view: NSView, in stack: NSStackView) -> CGFloat {
        stack.isFlipped ? view.frame.minY - stack.bounds.minY : stack.bounds.maxY - view.frame.maxY
    }

    init(stack: NSStackView, cards: [KimiPanelCardID: NSView], clip: NSClipView) {
        // 当前面板文档上沿锚定 clip 顶部，向底部阅读时 bounds.origin.y 为负。
        let y = clip.bounds.minY
        let first = cards.filter {
            Self.top(of: $0.value, in: stack) + $0.value.frame.height > -y
        }.min {
            Self.top(of: $0.value, in: stack) < Self.top(of: $1.value, in: stack)
        }
        scrollY = y
        card = y >= -0.5 ? nil : first?.key
        distance = first.map { Self.top(of: $0.value, in: stack) + y } ?? 0
    }

    func target(in stack: NSStackView, cards: [KimiPanelCardID: NSView]) -> CGFloat {
        guard let card, let view = cards[card] else { return scrollY }
        // 原锚点已滚出该卡时回到卡头顶部并留出卡片间距；否则精确恢复相对位置。
        let relative = -distance >= view.frame.height ? 8 : distance
        return relative - Self.top(of: view, in: stack)
    }
}

// MARK: - 每日基准日比较（Kimi 的完整 covered 历史日可以来自本机扫描）

enum KimiDailyComparison {
    struct Reading: Equatable {
        let covered: Bool
        let isToday: Bool
        let total: Double
    }

    static func comparableAmount(_ reading: Reading) -> Double? {
        guard reading.covered, !reading.isToday,
              reading.total.isFinite, reading.total >= 0 else { return nil }
        return reading.total
    }

    static func difference(from baseline: Reading, to current: Reading) -> Double? {
        guard let base = comparableAmount(baseline), let value = comparableAmount(current) else { return nil }
        return value - base
    }
}

// MARK: - 手动刷新忙碌状态（受理立即防重入，忙碌文案延迟出现）

struct KimiManualRefreshState {
    private(set) var isActive = false
    private(set) var showsBusy = false

    /// false 表示重复点击，不能排队出额外刷新轮。
    mutating func begin() -> Bool {
        guard !isActive else { return false }
        isActive = true
        return true
    }

    /// 由约 0.2 秒延迟任务调用；快速完成时该任务会被取消，不产生闪屏。
    mutating func delayElapsed() -> Bool {
        guard isActive, !showsBusy else { return false }
        showsBusy = true
        return true
    }

    /// 返回值表示忙碌文案曾可见，需要立即更新 UI 清除。
    mutating func finish() -> Bool {
        let wasVisible = showsBusy
        isActive = false
        showsBusy = false
        return wasVisible
    }
}

// MARK: - 刷新回执（输入已经过各窗口有效性校验，纯展示比较）

struct KimiPanelRefreshResult: Equatable {
    struct Window: Equatable {
        let title: String
        let remaining: Double?
        let valid: Bool

        init(title: String, remaining: Double?, valid: Bool = true) {
            self.title = title
            self.remaining = remaining
            self.valid = valid
        }
    }

    let text: String
    let changedWindows: [String]

    static func comparing(_ before: [Window], _ after: [Window], format: (Double) -> String) -> Self? {
        func usable(_ window: Window) -> Bool {
            guard window.valid, let remaining = window.remaining else { return false }
            return (0...1).contains(remaining)
        }
        guard !before.isEmpty, before.map(\.title) == after.map(\.title),
              before.allSatisfy(usable), after.allSatisfy(usable) else { return nil }
        let changes = zip(before, after).compactMap { old, new -> (title: String, detail: String)? in
            guard let from = old.remaining, let to = new.remaining else { return nil }
            let a = format(from), b = format(to)
            if a != b { return (new.title, "\(new.title) \(a) → \(b)") }
            // Ignore floating-point noise, not real changes hidden by whole-percentage labels.
            guard abs(to - from) > 8 * Double.ulpOfOne else { return nil }
            return (new.title, "\(new.title)余量\(to > from ? "增加" : "减少")")
        }
        guard let first = changes.first else { return Self(text: "额度无变化", changedWindows: []) }
        let titles = changes.map(\.title)
        if changes.count == 1 { return Self(text: first.detail, changedWindows: titles) }
        let labels = ["5 小时": "5H", "7 天": "7D", "月度": "1M"]
        let names = titles.map { labels[$0] ?? $0 }
        return Self(text: names.joined(separator: "/") + " 已变", changedWindows: titles)
    }
}
