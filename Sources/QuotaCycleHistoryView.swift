import AppKit
import Foundation

// 月度额度回顾的展示与交互。只读取面板注入的快照和读数状态。

// MARK: - 展示模型（纯函数，可离线断言）

enum QuotaCycleVisualMetrics {
    static let canvasHeight: CGFloat = 96
    static let barAreaHeight: CGFloat = 66
    static let moonTrackWidth: CGFloat = 17
    static let moonTrackHeight: CGFloat = 54
    /// 单根额度槽（对齐 GLMUsage v1.5.3，仅色系不同）：灰槽 + 底部已用填充。
    static let trackFillAlpha: CGFloat = 0.25
    static let fillAlpha: CGFloat = 0.72
    static let fillAlphaHighlighted: CGFloat = 1.0
    /// 柔和列底层级（对齐 GLM：悬停 0.11 / 固定选中 0.08 / 当前轮 0.05）。
    static let hoverTintAlpha: CGFloat = 0.11
    static let selectedTintAlpha: CGFloat = 0.08
    static let currentTintAlpha: CGFloat = 0.05
}

/// 每个可展示轮次对应一个额度槽。
struct QuotaCycleItem: Equatable {
    let id: UUID
    let startLabel: String     // 精简开始日期 MM/DD
    let comparisonDate: String // 图下读数和基准保留年份，柱下仍用 MM/dd
    let usedPercent: Double    // 0...100 原始观测值（非四舍五入）
    let usedText: String       // 顶部主数值与逐轮百分比
    let isCurrent: Bool
    let detailTitle: String    // 第一行：日期区间 · 结束/进行状态
    let detailValue: String    // 第二行：已用与剩余（百分比，非 Token）
    let lastObservedAt: Date?  // 最后观测时间（VoiceOver 与 tooltip 完整读值）
    /// VoiceOver 完整选中详情：开始精度、结束状态、已用、剩余与最后观测时间。
    let accessibilityText: String
    let currentSummary: String?
    /// 月相状态行只补充可说明语义的余量。观测缺口、未确认的变化不能当成可用余额。
    let remainderSummary: String?
    var showsLastRecordTime = false
    var comparable = false

    /// 从原始观测百分数相减。缺口、备援旧记录和未确认的换窗均不进入比较。
    func comparison(to baseline: Self?) -> String? {
        guard let baseline else { return nil }
        guard baseline.comparable else { return "比较已暂停，等待本期读数确认" }
        if id == baseline.id { return "已固定 " + comparisonDate + " · 选择另一月比较" }
        guard comparable else { return "记录不完整，无法比较已用比例" }
        let delta = usedPercent - baseline.usedPercent
        let absolute = abs(delta)
        let value = absolute < 0.05 ? "<0.1" : String(format: "%.1f", absolute)
        let change = delta == 0 ? "持平" : (delta > 0 ? "多 " : "少 ") + value + " 个百分点"
        return "已用比 " + baseline.comparisonDate + " " + change
    }
}

enum QuotaCyclePresentation {
    static let pageSize = 6

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM/dd"
        return formatter
    }()

    private static let comparisonFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy/MM/dd"
        return formatter
    }()

    private static let fullFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年MM月dd日 HH:mm"
        return formatter
    }()

    private static func fullLabel(_ date: Date?) -> String {
        guard let date else { return "未知" }
        return fullFormatter.string(from: date)
    }

    private static func dayLabel(_ date: Date?) -> String {
        guard let date else { return "--" }
        return dayFormatter.string(from: date)
    }

    // 已用比例不触发「剩余不足 20%」规则。剩余比例则复用顶部和菜单栏的算法。
    private static func usedText(_ value: Double) -> String {
        if value > 0 && value < 1 { return "<1%" }
        if value >= 99.5 && value < 100 { return ">99%" }
        return String(format: "%.0f%%", value)
    }

    static func archiveLine(_ week: ArchivedQuotaWeek) -> String {
        let dates = "\(dayLabel(week.firstObservedAt))–\(dayLabel(week.lastObservedAt))"
        guard let end = week.end else { return dates + "   规则调整，记录不完整" }
        let used = usedText(week.lastObservedUsedPercent)
        switch end {
        case .natural: return dates + "   最后观测已用 " + used
        case .gap: return dates + "   最后观测已用 " + used + " · 观测缺口"
        case .windowChanged: return dates + "   最后观测已用 " + used + " · 窗口变化"
        }
    }

    /// 全部轮次（已结束 + 当前），按时间旧→新排列；当前轮永远在最后（最新一屏最右）。
    /// 待确认候选不产生新的已确认历史柱，只体现在当前轮详情文案里。
    static func items(from snapshot: QuotaCycleSnapshot, resetElapsed: Bool = false,
                      lastRecordOnly: Bool = false) -> [QuotaCycleItem] {
        var items: [QuotaCycleItem] = []
        for record in snapshot.closed {
            items.append(makeClosedItem(record))
        }
        if let current = snapshot.current {
            items.append(makeCurrentItem(current, pending: snapshot.pendingTransition,
                                         resetElapsed: resetElapsed, lastRecordOnly: lastRecordOnly))
        }
        return items
    }

    // 窗口化浏览的范围/条数计算在 QuotaCycleBrowser 上（纯整数，可离线断言）。

    private static func startPrecision(_ record: QuotaCycleRecord) -> String {
        if let start = record.startedAt { return "订阅周期开始于" + fullLabel(start) }
        return "周期开始时间未知，从" + fullLabel(record.firstObservedAt) + "起记录"
    }

    private static func makeClosedItem(_ record: QuotaCycleRecord) -> QuotaCycleItem {
        let start = dayLabel(record.startedAt ?? record.firstObservedAt)
        let date = comparisonFormatter.string(from: record.startedAt ?? record.firstObservedAt)
        let observedStart = record.startedAt == nil ? start + "起记录" : start
        let used = record.lastObservedUsedPercent
        let formattedUsed = usedText(used)
        let remaining = Fmt.quotaPct(record.remainingAtLastObservation / 100)
        let title: String
        let value: String
        let spokenEnd: String
        var remainderSummary: String?
        switch record.end {
        case .natural:
            // 正常到期：到期时刻 = 接口 reset，非约值。
            let first = record.startedAt == nil ? date + "起记录" : date
            title = "\(first)–\(dayLabel(record.expectedResetAt)) · 正常到期"
            let remainder = record.wasObservedFull ? "已用满" : "到期未用约 \(remaining)"
            // 首月多了“起记录”，窄窗中保留完整年份和“正常到期”，详细读数仍供辅助功能使用。
            remainderSummary = record.startedAt == nil && !record.wasObservedFull ? "约余 \(remaining)" : remainder
            value = "最后观测已用 \(formattedUsed) · \(remainder)"
            spokenEnd = "正常到期"
        case .windowChanged:
            // 异常窗口变化：边界只有观测区间，标（约）；原因未知，不归因。
            title = "\(observedStart)–\(dayLabel(record.boundaryUpper))（约） · 窗口变化（原因未知）"
            value = "最后观测已用 \(formattedUsed) · 窗口变化前剩余约 \(remaining)"
            spokenEnd = "窗口变化，原因未知"
        case .gap:
            // 观测缺口：不计算确定的到期未用百分比。
            title = "\(observedStart)–\(dayLabel(record.boundaryUpper))（约） · 观测缺口"
            value = "最后观测已用 \(formattedUsed) · 观测缺口，剩余无法判定"
            spokenEnd = "观测缺口，剩余无法判定"
        case .none:
            title = "\(observedStart)–\(dayLabel(record.boundaryUpper))（约）"
            value = "最后观测已用 \(formattedUsed)"
            spokenEnd = "结束状态未知"
        }
        let accessibility = "\(startPrecision(record))，\(spokenEnd)，已用 \(formattedUsed)"
            + (record.end == .gap ? "" : "，剩余 \(remaining)")
            + "，最后观测时间 \(fullLabel(record.lastObservedAt))"
        return QuotaCycleItem(
            id: record.id, startLabel: start, comparisonDate: date, usedPercent: used,
            usedText: formattedUsed,
            isCurrent: false, detailTitle: title, detailValue: value,
            lastObservedAt: record.lastObservedAt, accessibilityText: accessibility, currentSummary: nil,
            remainderSummary: remainderSummary, comparable: record.end == .natural)
    }

    private static func makeCurrentItem(_ record: QuotaCycleRecord, pending: PendingQuotaTransition?,
                                        resetElapsed: Bool, lastRecordOnly: Bool) -> QuotaCycleItem {
        let start = dayLabel(record.startedAt ?? record.firstObservedAt)
        let date = comparisonFormatter.string(from: record.startedAt ?? record.firstObservedAt)
        let used = record.lastObservedUsedPercent
        let formattedUsed = usedText(used)
        let remaining = Fmt.quotaPct(record.remainingAtLastObservation / 100)
        // 重置尚未确认时保留最后观测，不能把旧余额当作当前可用额度。
        let pendingText = resetElapsed ? QuotaOverview.awaitingReset
            : pending.map { $0.isProportionFix ? "用量下调待确认" : "窗口变化待确认" }
        // 顶部可切到会员接口，历史只写入带重置时间的 Code 读数。
        // 在两者脱节时显示最后一次确认的时间，不能把上次记录标成实时余额。
        let isCurrent = !lastRecordOnly && pendingText == nil
        let title: String
        let summary: String
        if lastRecordOnly {
            let stamp = "\(dayLabel(record.lastObservedAt)) \(Fmt.time(record.lastObservedAt))"
            title = pendingText.map { "\(stamp) 记录 · \($0)" } ?? "上次记录 \(stamp)"
            summary = pendingText ?? title
        } else {
            let end = dayLabel(record.expectedResetAt)
            let first = isCurrent ? date : start
            title = record.startedAt == nil
                ? "\(first) 起记录 · " + (pendingText ?? "\(end) 重置")
                : "\(first)–\(end) · \(pendingText ?? "本期")"
            summary = pendingText ?? "本期已用 \(formattedUsed)"
        }
        let value = isCurrent
            ? "已用 \(formattedUsed) · 观测剩余 \(remaining)"
            : "上次确认已用 \(formattedUsed) · 当时剩余 \(remaining)"
        let spokenState = pendingText ?? (isCurrent ? "本期进行中" : "上次 Code 记录")
        let accessibility = "\(startPrecision(record))，\(spokenState)，\(value)"
            + "，最后观测时间 \(fullLabel(record.lastObservedAt))"
        return QuotaCycleItem(
            id: record.id, startLabel: start, comparisonDate: date, usedPercent: used,
            usedText: formattedUsed,
            isCurrent: isCurrent, detailTitle: title, detailValue: value,
            lastObservedAt: record.lastObservedAt, accessibilityText: accessibility,
            currentSummary: summary,
            remainderSummary: pendingText == nil ? (isCurrent ? "记录剩余 " : "当时剩余 ") + remaining : nil,
            showsLastRecordTime: lastRecordOnly && pendingText == nil, comparable: isCurrent)
    }
}

// MARK: - 图表画布（灰色槽为上限，蓝色填充为已用比例）
// 经典版保留原生延迟提示，月相版通过图下状态行和辅助功能呈现详情。

final class QuotaCycleChartCanvas: NSView, PanelMotionParticipant {
    private let cursor = PanelTween(0)
    private var hasCursor = false
    private let growth = PanelTween(1)
    var revealing: Bool { growth.active }
    var displayedIndex: Double { cursor.value }
    func moveSelection(from origin: Double) {
        cursor.run(in: self, from: origin, to: cursor.target, duration: PanelMotion.feedback)
    }

    func reveal() {
        guard !visibleRect.isEmpty, items.contains(where: { $0.usedPercent > 0 }) else { return }
        growth.run(in: self, from: 0, to: 1, duration: PanelMotion.light, linear: true)
    }

    func finishMotion() { cursor.finish(); growth.finish(); needsDisplay = true }
    var baseline: QuotaCycleItem?
    var onBaseline: ((UUID?) -> Void)?

    @discardableResult
    func cancelComparison() -> Bool {
        guard moonDetails, baseline != nil else { return false }
        baseline = nil
        onBaseline?(nil)
        syncSelection()
        return true
    }

    private func toggleBaseline(_ item: QuotaCycleItem) {
        // 暂停比较只限制新固定，用户仍可主动解除已有基准。
        guard moonDetails, item.comparable || baseline?.id == item.id else { return }
        baseline = baseline?.id == item.id ? nil : item
        onBaseline?(baseline?.id)
    }

    struct GroupFrame: Equatable {
        var slot: CGRect    // 整列命中区（翻页对齐、日期/百分比都按列）
        var track: CGRect   // 上限槽（恒为 100% 高度，经典 12pt，月相 17pt）
        var fill: CGRect?   // 蓝色已用填充（0–100%，从槽底生长）；0% 不画（不伪造面积）
    }
    struct LabelFrame: Equatable {
        var date: CGRect
        var percent: CGRect
    }

    fileprivate var moonDetails = false
    private static let classicFonts = (
        date: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
        percent: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold))
    private static let moonFonts = (
        date: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
        percent: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold))
    private var fonts: (date: NSFont, percent: NSFont) { moonDetails ? Self.moonFonts : Self.classicFonts }

    var items: [QuotaCycleItem] = []
    /// 固定选择（控制器持久状态）；高亮与详情按「悬停 ?? 固定 ?? 本屏最新」显示。
    private(set) var fallbackID: UUID?
    /// 悬停临时查看的轮次；鼠标移出后清空并恢复固定选择。不发网络、不写盘。
    private(set) var hoveredID: UUID?
    /// 点击固定选择回调（控制器记录稳定 ID）。
    var onPin: ((UUID) -> Void)?
    /// 只发布高亮对应的实际读数，避免状态行、提示与辅助功能各自推算。
    var onDisplay: ((QuotaCycleItem?) -> Void)?
    /// 左右方向键逐组（可能跨页/触发扩展，由控制器裁决）。
    var onStep: ((Int) -> Void)?
    private var trackingArea: NSTrackingArea?

    /// 预览断言：检查画布原生提示和图内浮层子视图。
    var toolTipForPreview: String? { toolTip }
    var canvasSubviewCountForPreview: Int { subviews.count }
    /// 预览断言：点击固定后画布可键盘逐组，但不绘制整幅系统焦点外框。
    var focusRingTypeForPreview: NSFocusRingType { focusRingType }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        // 点击固定后画布是第一响应者（方向键逐组），但不绘制整幅焦点外框；
        // 键盘当前列只由品牌蓝日期/百分比表达，不叠加底板或基线。
        focusRingType = .none
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("月度额度回顾柱状图")
        setAccessibilityHelp("每根灰色槽表示一个订阅月的额度上限，蓝色填充表示已用比例。左右方向键切换订阅月。")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 当前实际高亮的轮次（悬停优先）。
    var effectiveID: UUID? { hoveredID ?? fallbackID }

    private func syncSelection() {
        let item = items.first { $0.id == effectiveID } ?? items.last
        if !moonDetails { toolTip = item.map { "\($0.detailTitle)\n\($0.detailValue)" } }
        if let item, let index = items.firstIndex(where: { $0.id == item.id }) {
            cursor.run(in: self, to: Double(index), duration: hasCursor ? PanelMotion.feedback : 0)
            hasCursor = true
        }
        if moonDetails, let item {
            setAccessibilityHelp([item.detailValue, item.comparison(to: baseline),
                "左右键切换订阅月，空格或回车固定比较基准，Esc 取消"].compactMap { $0 }.joined(separator: "，"))
        }
        setAccessibilityValue(item?.accessibilityText)
        onDisplay?(item)
        needsDisplay = true
    }

    override var acceptsFirstResponder: Bool { true }

    var groupFramesForTest: [GroupFrame] { groupFrames(in: bounds) }
    var labelFramesForTest: [LabelFrame] { labelFrames(in: bounds) }

    private func labelFrames(in rect: CGRect) -> [LabelFrame] {
        zip(items, groupFrames(in: rect)).map { item, group in
            func textFrame(_ text: String, font: NSFont, y: CGFloat) -> CGRect {
                let size = (text as NSString).size(withAttributes: [.font: font])
                let slotX = min(max(group.slot.midX - size.width / 2, group.slot.minX),
                                group.slot.maxX - size.width)
                let x = min(max(rect.minX, slotX), max(rect.minX, rect.maxX - size.width))
                return CGRect(x: x, y: y, width: size.width, height: size.height)
            }
            let date = textFrame(item.startLabel, font: fonts.date,
                                 y: moonDetails ? group.track.maxY + 5 : QuotaCycleVisualMetrics.barAreaHeight + 3)
            let percent = textFrame(item.usedText, font: fonts.percent, y: date.maxY + 2)
            return LabelFrame(date: date, percent: percent)
        }
    }

    private func groupFrames(in rect: CGRect) -> [GroupFrame] {
        guard !items.isEmpty else { return [] }
        let slotWidth = rect.width / CGFloat(QuotaCyclePresentation.pageSize)
        let contentWidth = slotWidth * CGFloat(items.count)
        let originX = rect.maxX - contentWidth
        return items.enumerated().map { index, item in
            let slot = CGRect(x: originX + CGFloat(index) * slotWidth, y: 0,
                              width: slotWidth, height: QuotaCycleVisualMetrics.canvasHeight)
            if moonDetails {
                let width = min(QuotaCycleVisualMetrics.moonTrackWidth, max(0, slot.width - 4))
                let track = CGRect(x: slot.midX - width / 2, y: 5, width: width,
                                   height: QuotaCycleVisualMetrics.moonTrackHeight)
                let filled = track.height * CGFloat(min(100, max(0, item.usedPercent))) / 100
                let fill = filled > 0 ? CGRect(x: track.minX, y: track.maxY - filled,
                                              width: width, height: filled) : nil
                return GroupFrame(slot: slot, track: track, fill: fill)
            }
            // 单根额度槽：绘图区 = 列内 barArea 高度；填充按该轮自身上限归一化，从槽底（视觉底边）生长
            let plotArea = NSRect(x: slot.minX, y: 0, width: slot.width,
                                  height: QuotaCycleVisualMetrics.barAreaHeight)
            let geometry = KimiPanelVisuals.slotBar(in: plotArea, usedPercent: item.usedPercent)
            return GroupFrame(slot: slot, track: geometry.track, fill: geometry.fill)
        }
    }

    /// 仅用刻度切分轨道，填充始终按观测比例裁切，不把余量四舍五入到整格。
    private func drawMoonTrack(_ frame: GroupFrame, selected: Bool) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let contrast = PanelMotion.contrast
        let ink = PanelAccent.codex.color
        let ruler = NSBezierPath()
        let pitch = frame.track.height / 12
        for i in 0..<12 {
            let segment = NSRect(x: frame.track.minX, y: frame.track.maxY - CGFloat(i) * pitch - (pitch - 1),
                                 width: frame.track.width, height: pitch - 1)
            ruler.appendRoundedRect(segment, xRadius: 0.5, yRadius: 0.5)
        }
        let rail = contrast ? NSColor.labelColor.withAlphaComponent(0.19)
            : (dark ? NSColor.white : ink).withAlphaComponent(0.14)
        rail.setFill()
        ruler.fill()
        guard let fill = frame.fill else { return }
        NSGraphicsContext.saveGraphicsState()
        fill.clip()
        ink.withAlphaComponent(selected || contrast ? 1 : (dark ? 0.68 : 0.50)).setFill()
        ruler.fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func draw(_ dirtyRect: NSRect) {
        let frames = groupFrames(in: bounds)
        let effective = effectiveID
        guard !frames.isEmpty else { return }
        let allLabels = labelFrames(in: bounds)
        let slot = frames[0].slot
        let cursorSlot = slot.offsetBy(dx: CGFloat(cursor.value) * slot.width, dy: 0)
        if moonDetails {
            let ink = PanelAccent.codex.color
            ink.withAlphaComponent(hoveredID == nil ? 0.085 : 0.13).setFill()
            let path = NSBezierPath(roundedRect: cursorSlot.insetBy(dx: 1, dy: 0.5), xRadius: 7, yRadius: 7)
            path.fill()
            if PanelMotion.contrast { ink.setStroke(); path.stroke() }
        } else {
            let current = items.firstIndex(where: \.isCurrent).map { frames[$0].slot }
            drawClassicBackground(cursorSlot: cursorSlot, currentSlot: current)
        }
        for (index, (finalFrame, item)) in zip(frames, items).enumerated() {
            var frame = finalFrame
            if growth.active, let fill = frame.fill {
                let progress = PanelMotion.reveal(growth.value, index: index, count: frames.count)
                let h = fill.height * (0.12 + 0.88 * progress)
                frame.fill = CGRect(x: fill.minX, y: fill.maxY - h, width: fill.width, height: h)
            }
            if moonDetails {
                drawMoonTrack(frame, selected: item.id == effective)
                if item.id == baseline?.id {
                    NSColor.labelColor.setFill()
                    NSBezierPath(roundedRect: NSRect(x: frame.track.minX, y: 1, width: frame.track.width, height: 2),
                                 xRadius: 1, yRadius: 1).fill()
                }
            } else {
                drawClassicTrack(frame, highlighted: item.id == effective)
            }
            let labels = allLabels[index]
            // 即使选中了历史记录，当前轮的圆点仍保留。
            if item.isCurrent {
                let x = moonDetails ? min(labels.date.maxX + 1.5, frame.slot.maxX - 3) : labels.date.maxX + 1.5
                let dot = NSRect(x: x, y: labels.date.midY - 1.5, width: 3, height: 3)
                PanelAccent.codex.color.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            let activeDate: NSColor = moonDetails ? MoonDetailSection.ink : .labelColor
            (item.startLabel as NSString).draw(at: labels.date.origin, withAttributes: [
                .font: fonts.date,
                .foregroundColor: item.id == effective ? activeDate : KimiPanelMaterial.secondary
            ])
            (item.usedText as NSString).draw(at: labels.percent.origin, withAttributes: [
                .font: fonts.percent,
                .foregroundColor: item.id == effective
                    ? (moonDetails ? MoonDetailSection.ink : PanelAccent.codex.color) : NSColor.labelColor
            ])
        }
    }

    /// 悬停和固定共用一个移动底色，停下时沿用同一路径。当前轮只补画未被游标覆盖的部分。
    private func drawClassicBackground(cursorSlot: CGRect, currentSlot: CGRect?) {
        func band(_ slot: CGRect) -> NSBezierPath {
            let rect = CGRect(x: slot.minX + 1, y: 0, width: max(0, slot.width - 2),
                              height: QuotaCycleVisualMetrics.barAreaHeight + 2)
            return NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        }
        let ink = PanelAccent.codex.color
        let selection = effectiveID == nil ? nil : band(cursorSlot)
        if let currentSlot, selection == nil || currentSlot != cursorSlot {
            NSGraphicsContext.saveGraphicsState()
            if let selection, currentSlot.intersects(cursorSlot) {
                let outside = NSBezierPath(rect: bounds)
                outside.append(selection)
                outside.windingRule = .evenOdd
                outside.addClip()
            }
            ink.withAlphaComponent(QuotaCycleVisualMetrics.currentTintAlpha).setFill()
            band(currentSlot).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        let tint = hoveredID == nil ? QuotaCycleVisualMetrics.selectedTintAlpha : QuotaCycleVisualMetrics.hoverTintAlpha
        ink.withAlphaComponent(tint).setFill()
        selection?.fill()
    }

    private func drawClassicTrack(_ frame: GroupFrame, highlighted: Bool) {
        let trackPath = NSBezierPath(roundedRect: frame.track,
            xRadius: KimiPanelVisuals.slotCornerRadius,
            yRadius: KimiPanelVisuals.slotCornerRadius)
        NSColor.secondaryLabelColor.withAlphaComponent(QuotaCycleVisualMetrics.trackFillAlpha).setFill()
        trackPath.fill()
        if let fill = frame.fill {
            // 填充与灰槽同位同宽，被槽路径裁剪成同一轮廓；视觉顶边微圆（isFlipped：顶边 = minY）。
            // 填充透明度对齐 GLM：选中/悬停 1.0，其余 0.72。
            NSGraphicsContext.saveGraphicsState()
            trackPath.addClip()
            PanelAccent.codex.color.withAlphaComponent(
                highlighted ? QuotaCycleVisualMetrics.fillAlphaHighlighted
                : QuotaCycleVisualMetrics.fillAlpha).setFill()
            // isFlipped 画布：底边圆角路径渲染为视觉顶边圆角（GLM v1.5.3 同款顶边微圆）
            KimiPanelVisuals.bottomRoundedPath(
                in: fill, radius: KimiPanelVisuals.slotCornerRadius).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    // MARK: 命中、悬停与键盘（整列命中；悬停临时查看，点击固定，方向键逐组）

    private func itemIndex(atX x: CGFloat) -> Int? {
        let frames = groupFrames(in: bounds)
        return frames.firstIndex(where: { $0.slot.contains(CGPoint(x: x, y: bounds.midY)) })
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installTrackingArea()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 面板重建、Popover 关开切换：不依赖 AppKit 时机，入窗/布局时主动重挂
        if window == nil { setHover(nil); finishMotion() }
        installTrackingArea()
    }
    override func layout() {
        super.layout()
        installTrackingArea()
    }
    private func installTrackingArea() {
        if let old = trackingArea { removeTrackingArea(old); trackingArea = nil }
        guard window != nil else { return }
        let area = NSTrackingArea(rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        // 进入图表即高亮光标所在列（用户在列间移动主要靠 mouseMoved，
        // 从图外直接进入同样给出即时详情）。
        updateHover(at: convert(event.locationInWindow, from: nil).x)
    }
    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil).x)
    }
    private func updateHover(at x: CGFloat) {
        // 不足六轮时左侧是空白区，进入空白和离开画布均应恢复固定项。
        setHover(itemIndex(atX: x).map { items[$0].id })
    }
    private func setHover(_ id: UUID?) {
        guard id != hoveredID else { return }
        hoveredID = id
        syncSelection()
    }
    override func mouseExited(with event: NSEvent) {
        setHover(nil)
    }
    override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        guard let index = itemIndex(atX: x) else { setHover(nil); return }
        window?.makeFirstResponder(self)
        select(items[index], toggleComparison: true)
    }

    /// 点击、键盘和辅助功能都从正在读的列起步。只悬停时不改固定选择。
    private func select(_ item: QuotaCycleItem, toggleComparison: Bool) {
        hoveredID = nil
        if toggleComparison { toggleBaseline(item) }
        onPin?(item.id)
        setFallback(item.id)
    }

    private func activateSelection() -> Bool {
        guard moonDetails, let item = items.first(where: { $0.id == effectiveID }) else { return false }
        select(item, toggleComparison: true)
        return true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 49, 76:
            if !event.isARepeat && !activateSelection() { super.keyDown(with: event) }
        case 123: step(-1)   // ← 向更早一组
        case 124: step(1)    // → 向更新一组
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool { activateSelection() }
    override func accessibilityPerformIncrement() -> Bool { step(1) }
    override func accessibilityPerformDecrement() -> Bool { step(-1) }

    @discardableResult
    private func step(_ delta: Int) -> Bool {
        guard let onStep, !items.isEmpty else { return false }
        if moonDetails, let hovered = items.first(where: { $0.id == hoveredID }) {
            select(hovered, toggleComparison: false)
        } else {
            setHover(nil)
        }
        onStep(delta)
        return true
    }

    /// 重建时由上层注入固定选择（nil = 本屏最新一轮为默认）。
    func setFallback(_ id: UUID?) {
        fallbackID = items.first { $0.id == id }?.id ?? items.last?.id
        syncSelection()
    }
}

// MARK: - 板块视图

/// 板块渲染状态：全部由控制器按 QuotaCycleBrowser 计算后注入；视图只持有悬停这类
/// 转瞬即逝的临时状态，翻页/固定选择跨重建保持不变，不存在双状态。
struct QuotaCycleViewState: Equatable {
    /// 本屏可见轮次（旧→新）。
    var visibleItems: [QuotaCycleItem]
    /// 当前页码（0 = 已载入窗口内最新一屏）。
    var pageOffset: Int
    /// 已载入窗口内的总页数。
    var pageCount: Int
    /// 窗口之外是否还有未载入的更早记录（决定「更早记录」是否可用）。
    var hasMoreBeyondWindow: Bool
    /// 固定选择（nil = 默认本屏最新一轮）。
    var pinnedID: UUID?
    /// 折叠时始终显示最近一轮，与当前翻页位置无关。
    let currentSummary: String?
}

/// 月度额度回顾：标题行 + 图例行（图例/更早/翻页）+ 额度槽 + 选中状态行。
/// 图例与分页在图上方。经典版图下只保留轮次状态，月相明细在同一行补充可确认的余量。
/// 交互整列命中：悬停临时详情、点击固定、方向键逐组跨页。
final class QuotaCycleHistorySectionView: NSView {
    private let canvas = QuotaCycleChartCanvas()
    private let statusLabel = PanelUI.label("", size: 11, wrapping: false)
    private var remainderLabel: NSTextField?
    private let comparisonLabel = PanelUI.label("", size: 11, color: MoonDetailSection.ink, wrapping: false,
                                                monospacedDigits: true)
    var comparisonForPreview: String { comparisonLabel.stringValue }
    private let pagerStack = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 4)
    private let pageLabel = PanelUI.label("", size: 10, color: .secondaryLabelColor,
                                          wrapping: false, monospacedDigits: true)
    private let backButton: NSButton
    private let forwardButton: NSButton
    /// 「更早记录」：只在已载入的最旧页且窗口外还有记录时出现，每次扩展 12 条。
    private let earlierButton = QuotaCycleWidget.textLinkButton("更早记录")

    private(set) var viewState: QuotaCycleViewState
    /// 测试断言用：当前展示详情对应的轮次（悬停 ?? 固定 ?? 本屏最新）。
    private(set) var displayedItem: QuotaCycleItem?
    /// 预览断言用：图下状态行文本（与选中联动）。
    var statusTextForPreview: String? {
        statusLabel.stringValue.isEmpty ? nil : statusLabel.stringValue
    }

    func showsInlineDetailsForPreview(_ item: QuotaCycleItem) -> Bool {
        guard let remainderLabel else { return false }
        return canvas.toolTip == nil && statusLabel.toolTip == nil && remainderLabel.toolTip == nil
            && statusLabel.stringValue == item.detailTitle
            && remainderLabel.stringValue == (item.remainderSummary.map { " · " + $0 } ?? "")
            && statusLabel.accessibilityHelp() == item.detailValue
            && canvas.accessibilityValue() as? String == item.accessibilityText
    }

    init(model: QuotaCycleSnapshot, state: QuotaCycleViewState, expanded: Bool,
         target: AnyObject, action: Selector,
         onPin: @escaping (UUID) -> Void,
         onPage: @escaping (Int) -> Void,
         onExtendWindow: @escaping () -> Void,
         onStep: @escaping (Int) -> Void,
         moonDetails: Bool = false, baseline: QuotaCycleItem? = nil,
         onBaseline: @escaping (UUID?) -> Void = { _ in }) {
        viewState = state
        onPageCallback = onPage
        onExtendCallback = onExtendWindow
        let back = QuotaCycleWidget.pagerButton(symbol: "chevron.left")
        let forward = QuotaCycleWidget.pagerButton(symbol: "chevron.right")
        backButton = back
        forwardButton = forward
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        canvas.moonDetails = moonDetails
        canvas.baseline = baseline
        canvas.onBaseline = onBaseline
        canvas.identifier = .init("kimi-row-history")
        back.identifier = .init("kimi-history-back")
        forward.identifier = .init("kimi-history-forward")
        let root = PanelUI.stack(spacing: moonDetails ? 4 : 6)
        let summary: String?
        if model.persistenceFailed {
            // 仅保存失败在正文已有完整说明时收起标题摘要，读取失败仍按原样显示。
            summary = model.loaded ? (expanded ? nil : "历史未保存") : "历史读取失败"
        } else if moonDetails, expanded, let latest = state.visibleItems.last,
                  latest.showsLastRecordTime {
            // 上次记录的时间已在图下显示，展开后标题行改为对应的历史读数。
            summary = "上次已用 \(latest.usedText)"
        } else {
            summary = state.currentSummary
        }
        // 与标题摘要一致，折叠预览固定展示最新记录，不随历史翻页或悬停改变。
        var preview: MoonSectionPreview?
        if moonDetails, !expanded, model.loaded, !model.persistenceFailed {
            let latest = (model.closed.suffix(QuotaCyclePresentation.pageSize) + [model.current].compactMap { $0 })
                .suffix(QuotaCyclePresentation.pageSize)
            if !latest.isEmpty { preview = .cycles(latest.map { $0.lastObservedUsedPercent }) }
        }
        PanelUI.addFullWidth(
            KimiSectionHeading.make(title: "月度额度回顾", icon: "clock.arrow.circlepath",
                                    expanded: expanded, target: target, action: action, summary: summary,
                                    moonDetails: moonDetails, preview: preview), to: root)

        if expanded {
            if !model.loaded {
                // 作用域切换/读取中：中性占位，绝不显示上一账号数据
                let placeholder = PanelUI.label(
                    model.persistenceFailed ? "历史记录读取失败" : "读取历史…", size: 11,
                    color: model.persistenceFailed ? RemainingColorTier.orange.color() : .secondaryLabelColor)
                PanelUI.addFullWidth(placeholder, to: root)
            } else if state.visibleItems.isEmpty {
                // 空态：从首次成功读取后开始记录；不伪造历史柱
                let placeholder = PanelUI.label(
                    "从首次成功读取月度总额度和重置时间后开始记录", size: 11, color: .secondaryLabelColor)
                PanelUI.addFullWidth(placeholder, to: root)
            } else {
                // 上限放在图例行，避免满页时第一根柱遮住 100% 刻度。
                let legendRow = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: moonDetails ? 4 : 6)
                let size: CGFloat = moonDetails ? 10.5 : 10
                legendRow.addArrangedSubview(PanelUI.label("■ 已用", size: size,
                    color: PanelAccent.codex.color, wrapping: false))
                legendRow.addArrangedSubview(PanelUI.label("■ 距上限", size: size,
                    color: .secondaryLabelColor, wrapping: false))
                if state.visibleItems.contains(where: \.isCurrent) {
                    legendRow.addArrangedSubview(PanelUI.label("● 当前", size: size,
                        color: PanelAccent.codex.color, wrapping: false))
                }
                legendRow.addArrangedSubview(PanelUI.spacer())
                // 行高固定：翻页/更早的单页隐藏不得改变卡片高度（短历史等高约束依赖）
                legendRow.heightAnchor.constraint(equalToConstant: 20).isActive = true

                // 「更早记录」只在已载入的最旧一页且窗口外还有记录时出现（隐藏避免高度漂移）；
                // 翻页控件沿用单页隐藏规则（对齐部署版行为）
                earlierButton.isHidden = true
                earlierButton.heightAnchor.constraint(equalToConstant: 18).isActive = true
                if state.pageCount > 1 {
                    if moonDetails {
                        pageLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                        pagerStack.spacing = 1
                        for button in [back, forward] {
                            button.image = button.image?.withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
                        }
                    }
                    pagerStack.addArrangedSubview(back)
                    pagerStack.addArrangedSubview(pageLabel)
                    pagerStack.addArrangedSubview(forward)
                    pageLabel.alignment = .center
                    legendRow.addArrangedSubview(pagerStack)
                }
                legendRow.addArrangedSubview(earlierButton)
                PanelUI.addFullWidth(legendRow, to: root)

                canvas.heightAnchor.constraint(
                    equalToConstant: QuotaCycleVisualMetrics.canvasHeight).isActive = true
                PanelUI.addFullWidth(canvas, to: root)
                if moonDetails {
                    let status = PanelUI.stack(orientation: .horizontal, alignment: .centerY, spacing: 0)
                    let leading = PanelUI.spacer()
                    let trailing = PanelUI.spacer()
                    let remainder = PanelUI.label("", size: 11, color: MoonDetailSection.ink, wrapping: false)
                    remainderLabel = remainder
                    remainder.allowsExpansionToolTips = false
                    statusLabel.allowsExpansionToolTips = false
                    statusLabel.textColor = MoonDetailSection.ink
                    [leading, statusLabel, remainder, trailing].forEach(status.addArrangedSubview)
                    leading.widthAnchor.constraint(equalTo: trailing.widthAnchor).isActive = true
                    PanelUI.addFullWidth(status, to: root)
                    comparisonLabel.alignment = .center
                    comparisonLabel.heightAnchor.constraint(equalToConstant: 16).isActive = true
                    PanelUI.addFullWidth(comparisonLabel, to: root)
                } else {
                    PanelUI.addFullWidth(statusLabel, to: root)
                }

                canvas.items = state.visibleItems
                canvas.onDisplay = { [weak self] item in self?.updateSelectionDisplay(item) }
                canvas.onPin = { [weak self] id in
                    guard let self else { return }
                    onPin(id)   // 控制器记录稳定 ID（不重建，视图就地更新）
                    self.viewState.pinnedID = id
                }
                canvas.onStep = onStep
                back.target = self
                back.action = #selector(pageBack)
                forward.target = self
                forward.action = #selector(pageForward)
                earlierButton.target = self
                earlierButton.action = #selector(extendWindow)

                pageLabel.stringValue = Self.pageLabelText(state)
                backButton.isEnabled = state.pageCount > 1 && state.pageOffset < state.pageCount - 1
                forwardButton.isEnabled = state.pageCount > 1 && state.pageOffset > 0
                // 「更早记录」只在已载入的最旧页且窗口外还有记录时可用。
                let atOldestLoadedPage = state.pageOffset >= state.pageCount - 1
                earlierButton.isHidden = !(state.hasMoreBeyondWindow && atOldestLoadedPage)
                earlierButton.setAccessibilityLabel("更早记录：再载入 12 个周期")
                backButton.setAccessibilityLabel("更早 6 个周期")
                forwardButton.setAccessibilityLabel("更新 6 个周期")
                canvas.setFallback(state.pinnedID)
            }
            // 仅老用户有只读入口。周数据没有月度图表的选中、翻页或结余语义。
            if let weeks = model.archivedWeeks {
                if !weeks.isEmpty {
                    let archive = NSPopUpButton(frame: .zero, pullsDown: true)
                    archive.identifier = NSUserInterfaceItemIdentifier("kimi-quota-history-archive")
                    archive.isBordered = false
                    archive.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                    archive.font = .systemFont(ofSize: 11)
                    archive.contentTintColor = KimiPanelMaterial.secondary
                    archive.addItem(withTitle: "旧周额度记录 · \(weeks.count) 期")
                    archive.menu?.autoenablesItems = false
                    for week in weeks.reversed() {
                        let row = NSMenuItem(title: QuotaCyclePresentation.archiveLine(week),
                                             action: nil, keyEquivalent: "")
                        archive.menu?.addItem(row)
                    }
                    archive.setAccessibilityLabel("旧周额度记录，按观测日期显示，只读")
                    root.addArrangedSubview(archive)
                }
            } else {
                PanelUI.addFullWidth(PanelUI.label("旧周额度记录读取失败", size: 11,
                                                 color: .secondaryLabelColor), to: root)
            }
            if model.loaded && model.persistenceFailed {
                // 写盘失败：保留内存观测，明确提示未落盘（warning 语义色与日图同款橙）
                let notice = PanelUI.label("历史未保存，当前记录仅在本次运行中可见",
                                                    size: 11, color: RemainingColorTier.orange.color())
                PanelUI.addFullWidth(notice, to: root)
            }
        }
        addSubview(root)
        PanelUI.pin(root, to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented")
    }

    static func pageLabelText(_ state: QuotaCycleViewState) -> String {
        guard state.pageCount > 1 else { return "共 \(state.visibleItems.count) 个" }
        return state.pageOffset == 0 ? "最近 \(QuotaCyclePresentation.pageSize) 个"
            : "第 \(state.pageOffset + 1)/\(state.pageCount) 页"
    }

    // MARK: 翻页、扩展与选择显示

    private var onPageCallback: ((Int) -> Void)?
    private var onExtendCallback: (() -> Void)?

    @objc private func pageBack() { onPageCallback?(+1) }

    @objc private func pageForward() { onPageCallback?(-1) }

    @objc private func extendWindow() { onExtendCallback?() }

    /// 主数值、状态条与高亮统一跟随「悬停 ?? 固定 ?? 本屏最新」。
    private func updateSelectionDisplay(_ item: QuotaCycleItem?) {
        if canvas.moonDetails {
            let next = item?.comparison(to: canvas.baseline) ?? (item?.comparable == true
                ? "点选固定基准，比较各月已用比例" : "当前记录不参与已用比例比较")
            if comparisonLabel.stringValue != next {
                comparisonLabel.stringValue = next
                comparisonLabel.textColor = canvas.baseline == nil ? KimiPanelMaterial.secondary : MoonDetailSection.ink
                PanelMotion.appear(comparisonLabel, from: 0.65, offset: 1)
            }
            if item?.id != displayedItem?.id { PanelMotion.appear(statusLabel, from: 0.7) }
        }
        displayedItem = item
        statusLabel.stringValue = item?.detailTitle ?? ""
        if let remainderLabel {
            remainderLabel.stringValue = item?.remainderSummary.map { " · " + $0 } ?? ""
            statusLabel.setAccessibilityHelp(item?.detailValue)
        } else {
            statusLabel.toolTip = item?.detailValue
        }
    }
}

// MARK: - 周期分页控件

private enum QuotaCycleWidget {
    /// 翻到已加载窗口最早一页时提供更多记录。
    static func textLinkButton(_ title: String) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.isBordered = false
        button.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        button.contentTintColor = KimiPanelMaterial.secondary
        return button
    }

    static func pagerButton(symbol: String) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        let button = NSButton(image: image ?? NSImage(), target: nil, action: nil)
        button.isBordered = false
        button.contentTintColor = KimiPanelMaterial.secondary
        button.widthAnchor.constraint(equalToConstant: 22).isActive = true
        button.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return button
    }
}
