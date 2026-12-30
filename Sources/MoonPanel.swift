import AppKit

/// 面板结构与背景材质分开记忆。无记录时用月相，未知值仍回退经典。
enum KimiPanelDesign: String, CaseIterable {
    case classic, moon
    static let key = "panel.design.v1"
    var title: String { self == .classic ? "经典" : "月相 · 探索版" }

    static func parse(_ raw: String?) -> Self {
        guard let raw else { return .moon }
        return Self(rawValue: raw) ?? .classic
    }
    static func load() -> Self { parse(UserDefaults.standard.string(forKey: key)) }
}

enum MoonPalette {
    static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    static let sky = rgb(0x101D34)
    static let mist = rgb(0xB8CCE3)
    static let caption = rgb(0xC7DBF3)
    static let reset = rgb(0xB6CBE3)
    static let silver = rgb(0xF6FAFF)
    static let gold = rgb(0xFFE3AA)
    static let caution = rgb(0xFFD1A6)
    static let warning = rgb(0xFFB59F)
    static let tick = rgb(0xE9F4FF)
    static let quietTick = rgb(0xBFD9F6)
    static let paper = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? rgb(0x121D2D) : rgb(0xF8FAFC)
    }

    // 各组额度都是深色底，保留低余量风险分级，充足的额度使用统一月白色。
    static func valueColor(_ tier: RemainingColorTier, normal: NSColor) -> NSColor {
        switch tier {
        case .green, .normal: return normal
        case .orange: return caution
        case .red: return warning
        }
    }
}

/// 一整块读数区域只提供一个焦点。移动鼠标和 Tab 临时查看，按下后固定比较。
final class MoonReading: NSButton {
    enum Layout { case hero, fullWidth, column }

    let quota: UsagePanelModel.Quota
    let valueLabel: NSTextField
    let resetLabel: NSTextField
    let meter: MoonQuotaMeter
    let moon: MoonPhaseView?
    private let caption: NSTextField
    private let pinMark = PanelUI.symbol("pin.fill", size: 10, color: MoonPalette.gold)
    var onInspect: ((Bool) -> Void)?
    var onPin: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var hovered = false
    private var focused = false

    init(_ quota: UsagePanelModel.Quota, layout: Layout) {
        self.quota = quota
        let hero = layout == .hero
        let elapsed = quota.resetPresentation?.phase == .elapsed
        let muted = elapsed || quota.notices.contains { $0.level != .info }
        let ratio = elapsed ? nil : quota.remainingRatio.flatMap { (0...1).contains($0) ? $0 : nil }
        let value = Fmt.quotaPct(ratio)
        let color = muted || ratio == nil ? MoonPalette.mist :
            MoonPalette.valueColor(RemainingColorTier(remaining: quota.remaining), normal: MoonPalette.silver)
        let warning = quota.comparison?.needsWarning(reset: quota.resetPresentation) == true
        let state: String?
        if muted && !elapsed { state = quota.readingIssue == .stale ? "已过期" : "未更新" }
        else if ratio == 0 && (warning || quota.windowDuration == QuotaPace.monthDuration) { state = "已用尽" }
        else { state = warning ? "偏低" : nil }
        let titleText = state.map { layout == .fullWidth || quota.usesReadingDetails ? $0 : "剩余 · " + $0 } ?? "剩余"
        caption = PanelUI.label(quota.title + titleText, size: hero ? 13 : 12, weight: .medium,
                                color: MoonPalette.caption, wrapping: false)
        let size: CGFloat = hero ? (value.count > 3 ? 51 : 57) : (layout == .fullWidth ? 25 : 28)
        valueLabel = PanelUI.label(value, size: size, weight: NSFont.Weight(0.11), color: color,
                                   wrapping: false, monospacedDigits: true)
        if value.hasSuffix("%") {
            let text = NSMutableAttributedString(attributedString: valueLabel.attributedStringValue)
            text.addAttribute(.kern, value: hero ? -1.5 : -0.6,
                              range: NSRange(location: 0, length: text.length - 2))
            text.addAttribute(.font, value: NSFont.systemFont(ofSize: hero ? 26 : 16, weight: .regular),
                              range: NSRange(location: text.length - 1, length: 1))
            valueLabel.attributedStringValue = text
        }
        let reset = Self.shortReset(quota)
        resetLabel = PanelUI.label(reset, size: hero ? 12 : 11.5, color: MoonPalette.reset,
                                   wrapping: false, monospacedDigits: true)
        meter = MoonQuotaMeter(model: quota, hero: hero)
        moon = hero ? MoonPhaseView(remainingRatio: muted ? nil : ratio) : nil
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        (cell as? NSButtonCell)?.highlightsBy = []
        target = self
        action = #selector(pin)
        focusRingType = .default
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier("kimi-moon-\(quota.title)")
        if let moon {
            addSubview(moon)
            NSLayoutConstraint.activate([
                moon.topAnchor.constraint(equalTo: topAnchor),
                moon.trailingAnchor.constraint(equalTo: trailingAnchor),
                moon.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.56),
                moon.heightAnchor.constraint(equalToConstant: 130)
            ])
        }
        pinMark.isHidden = true
        pinMark.setAccessibilityElement(false)
        [caption, pinMark, valueLabel, resetLabel, meter].forEach { addSubview($0) }
        let inset: CGFloat = hero ? ExplorerQuotaBarMetrics.horizontalInset : 0
        [caption, valueLabel, resetLabel].forEach { $0.setAccessibilityElement(false) }
        NSLayoutConstraint.activate([
            caption.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            meter.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            meter.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset)
        ])
        if layout == .fullWidth {
            // 保留固定图钉的位置，悬停与钉选不移动百分比或重置时间。
            resetLabel.alignment = .right
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: 53),
                valueLabel.leadingAnchor.constraint(equalTo: caption.trailingAnchor, constant: 7),
                valueLabel.firstBaselineAnchor.constraint(equalTo: topAnchor, constant: 25),
                caption.firstBaselineAnchor.constraint(equalTo: valueLabel.firstBaselineAnchor, constant: -2),
                pinMark.leadingAnchor.constraint(equalTo: valueLabel.trailingAnchor, constant: 3),
                pinMark.centerYAnchor.constraint(equalTo: caption.centerYAnchor),
                resetLabel.leadingAnchor.constraint(greaterThanOrEqualTo: pinMark.trailingAnchor, constant: 5),
                resetLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
                resetLabel.firstBaselineAnchor.constraint(equalTo: caption.firstBaselineAnchor),
                meter.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        } else {
            for field in [caption, valueLabel, resetLabel] {
                field.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -inset).isActive = true
            }
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: hero ? 153 : 91),
                caption.topAnchor.constraint(equalTo: topAnchor, constant: hero ? 14 : 0),
                pinMark.leadingAnchor.constraint(equalTo: caption.trailingAnchor, constant: 4),
                pinMark.centerYAnchor.constraint(equalTo: caption.centerYAnchor),
                // 100% 的字号略小，使用固定基线使各状态切换时不推挤重置时间和标尺。
                valueLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
                valueLabel.firstBaselineAnchor.constraint(equalTo: topAnchor, constant: hero ? 82 : 44),
                resetLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
                resetLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: hero ? -41 : 0),
                meter.bottomAnchor.constraint(equalTo: bottomAnchor, constant: hero ? -6 : -18)
            ])
        }
        setAccessibilityLabel(quota.title + "剩余额度")
        display(comparing: false, pinned: false, highContrast: meter.increasedContrast)
        setAccessibilityHelp(([quota.allowanceHelp] + quota.notices.map(\.text)).joined(separator: "\n"))
    }

    /// 省略星期，临近重置时保留分钟数。辅助功能仍提供完整日期。
    private static func shortReset(_ q: UsagePanelModel.Quota) -> String {
        if q.resetPresentation?.phase == .approaching {
            let parts = q.resetDisplayText.components(separatedBy: " · ")
            if parts.count == 2, let time = parts[1].split(separator: " ").last {
                return parts[0].replacingOccurrences(of: "分钟", with: "分") + " · " + time
            }
        }
        return q.resetDisplayText.replacingOccurrences(of: #" 周[一二三四五六日天]"#, with: "",
            options: .regularExpression).replacingOccurrences(of: #"(?<=\d)-(?=\d)"#, with: "/", options: .regularExpression)
    }

    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    override var acceptsFirstResponder: Bool { quota.comparison != nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview, !isHidden, bounds.contains(convert(point, from: parent)) else { return nil }
        return self
    }
    override func draw(_ dirtyRect: NSRect) {} // 各窗口共用父视图的夜空底色。

    func display(comparing: Bool, pinned: Bool, highContrast: Bool) {
        let changed = comparing != meter.comparing
        meter.comparing = comparing
        let newPin = pinned && pinMark.isHidden
        pinMark.isHidden = !pinned
        if newPin {
            PanelMotion.appear(pinMark, offset: -4)
            meter.illuminate()
        }
        if changed {
            PanelMotion.appear(resetLabel, from: 0.65)
            if comparing { moon?.illuminate() }
        }
        caption.textColor = comparing ? MoonPalette.gold : highContrast ? .white : MoonPalette.caption
        resetLabel.textColor = comparing ? MoonPalette.gold : highContrast ? .white : MoonPalette.reset
        setAccessibilityValue([pinned ? "已固定" : nil, quota.compactIssue, valueLabel.stringValue, quota.resetDisplayText,
                               quota.paceDetail, quota.comparison?.detail].compactMap { $0 }.joined(separator: "，"))
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let next = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(next)
        tracking = next
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; onInspect?(true) }
    override func mouseExited(with event: NSEvent) { hovered = false; onInspect?(focused) }
    override func becomeFirstResponder() -> Bool {
        guard acceptsFirstResponder, super.becomeFirstResponder() else { return false }
        focused = true
        onInspect?(true)
        return true
    }
    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        focused = false
        onInspect?(hovered)
        return true
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 49: if !event.isARepeat { pin() }
        default: super.keyDown(with: event)
        }
    }
    @objc private func pin() { if quota.comparison != nil { onPin?() } }
}

/// 5 小时主读数下方为通栏月度。仅在模型明确提供周额度时把下方分成两列。
final class MoonQuotaSection: NSView {
    let readings: [MoonReading]
    let explanation = PanelUI.label("", size: 11.5, wrapping: false, monospacedDigits: true)
    private let indicator = PanelUI.symbol("sparkle", size: 9, color: MoonPalette.gold)
    private let divider = NSView()
    private let rule = NSView()
    private var highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    private(set) var isComparisonPinned = false
    private var pinned: String?
    private var inspected: [String] = []
    private var onPin: (String?) -> Void

    init(quotas: [UsagePanelModel.Quota], pinned: String?, onPin: @escaping (String?) -> Void) {
        self.onPin = onPin
        self.pinned = pinned
        let hasWeek = quotas.contains { $0.windowDuration == QuotaPace.sevenDayDuration }
        readings = quotas.map { quota in
            let layout: MoonReading.Layout = quota.windowDuration == QuotaPace.fiveHourDuration
                ? .hero : (hasWeek ? .column : .fullWidth)
            return MoonReading(quota, layout: layout)
        }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        let stack = PanelUI.stack(spacing: 0)
        addSubview(stack)
        PanelUI.pin(stack, to: self)
        guard let hero = readings.first(where: { $0.moon != nil }),
              let month = readings.first(where: { $0.quota.windowDuration == QuotaPace.monthDuration }) else { return }
        PanelUI.addFullWidth(hero, to: stack)
        let body = PanelUI.stack(spacing: 11)
        let showsComparison = quotas.contains { $0.comparison != nil }
        let pad: CGFloat = showsComparison && quotas.allSatisfy({ $0.notices.isEmpty || $0.usesReadingDetails }) ? 0 : 12
        let inset = ExplorerQuotaBarMetrics.horizontalInset
        body.edgeInsets = NSEdgeInsets(top: 12, left: inset, bottom: pad, right: inset)
        body.alignment = .leading
        for line in [rule, divider] {
            line.translatesAutoresizingMaskIntoConstraints = false
            line.wantsLayer = true
            line.setAccessibilityElement(false)
        }
        let secondary = secondaryRow(month: month)
        body.addArrangedSubview(secondary)
        secondary.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -2 * inset).isActive = true
        for row in readings {
            row.onInspect = { [weak self, weak row] active in
                guard let self, let row, row.quota.comparison != nil else { return }
                self.inspected.removeAll { $0 == row.quota.title }
                if active { self.inspected.append(row.quota.title) }
                self.updateHint(animated: true)
            }
            row.onPin = { [weak self, weak row] in
                guard let self, let row else { return }
                self.pinned = self.pinned == row.quota.title ? nil : row.quota.title
                self.onPin(self.pinned)
                self.updateHint(animated: true)
            }
        }
        if showsComparison {
            let hint = NSView()
            hint.translatesAutoresizingMaskIntoConstraints = false
            indicator.setAccessibilityElement(false)
            explanation.allowsExpansionToolTips = false
            [divider, indicator, explanation].forEach { hint.addSubview($0) }
            body.addArrangedSubview(hint)
            NSLayoutConstraint.activate([
                hint.widthAnchor.constraint(equalTo: secondary.widthAnchor),
                hint.heightAnchor.constraint(equalToConstant: 38),
                divider.leadingAnchor.constraint(equalTo: hint.leadingAnchor),
                divider.trailingAnchor.constraint(equalTo: hint.trailingAnchor),
                divider.topAnchor.constraint(equalTo: hint.topAnchor),
                divider.heightAnchor.constraint(equalToConstant: 1),
                indicator.widthAnchor.constraint(equalToConstant: 12),
                indicator.leadingAnchor.constraint(equalTo: hint.leadingAnchor),
                indicator.centerYAnchor.constraint(equalTo: hint.centerYAnchor),
                explanation.leadingAnchor.constraint(equalTo: indicator.trailingAnchor, constant: 6),
                explanation.trailingAnchor.constraint(equalTo: hint.trailingAnchor),
                explanation.centerYAnchor.constraint(equalTo: hint.centerYAnchor)
            ])
        }
        for quota in quotas where !quota.usesReadingDetails {
            for notice in quota.notices {
                let color: NSColor
                switch notice.level {
                case .info: color = MoonPalette.mist
                case .warning: color = MoonPalette.caution
                case .error: color = MoonPalette.warning
                }
                let view = PanelUI.label(quota.title + " · " + notice.text, size: 11, color: color)
                body.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: secondary.widthAnchor).isActive = true
            }
        }
        PanelUI.addFullWidth(body, to: stack)
        applyContrast(highContrast)
    }

    struct Snapshot {
        let quota: UsagePanelModel.Quota
        let ratio: Double?
    }

    var motionSnapshot: [Snapshot] {
        readings.map { Snapshot(quota: $0.quota, ratio: $0.meter.shownRatio) }
    }

    func updateMotion(from old: [Snapshot]?, manual: Bool, highlights: [String]) {
        guard let old, window != nil, !PanelMotion.reduced else { return }
        let now = Date()
        for row in readings {
            guard let prior = old.first(where: { $0.quota.title == row.quota.title }) else { continue }
            let change = row.quota.change(from: prior.quota, now: now)
            switch change {
            case .interpolate where manual:
                if let ratio = prior.ratio {
                    row.meter.transition(from: ratio)
                    row.moon?.transition(from: ratio, change: change)
                }
            case .expired:
                if let ratio = prior.ratio { row.moon?.transition(from: ratio, change: change) }
            case .reset:
                row.meter.illuminate()
                row.moon?.illuminate()
                PanelMotion.pulse(row.resetLabel, color: MoonPalette.gold)
            default: break
            }
            if highlights.contains(row.quota.title) { QuotaSectionView.flash(row.valueLabel) }
        }
    }

    private func secondaryRow(month: MoonReading) -> NSView {
        guard let week = readings.first(where: { $0.quota.windowDuration == QuotaPace.sevenDayDuration })
            else { return month }
        let pair = NSView()
        pair.translatesAutoresizingMaskIntoConstraints = false
        [week, rule, month].forEach { pair.addSubview($0) }
        NSLayoutConstraint.activate([
            week.leadingAnchor.constraint(equalTo: pair.leadingAnchor),
            week.trailingAnchor.constraint(equalTo: pair.centerXAnchor, constant: -17),
            month.leadingAnchor.constraint(equalTo: pair.centerXAnchor, constant: 17),
            month.trailingAnchor.constraint(equalTo: pair.trailingAnchor),
            week.topAnchor.constraint(equalTo: pair.topAnchor),
            week.bottomAnchor.constraint(equalTo: pair.bottomAnchor),
            month.topAnchor.constraint(equalTo: week.topAnchor),
            rule.centerXAnchor.constraint(equalTo: pair.centerXAnchor),
            rule.widthAnchor.constraint(equalToConstant: 1),
            rule.topAnchor.constraint(equalTo: pair.topAnchor),
            rule.bottomAnchor.constraint(equalTo: pair.bottomAnchor)
        ])
        return pair
    }

    func applyContrast(_ increased: Bool) {
        highContrast = increased
        let color = MoonPalette.mist.withAlphaComponent(increased ? 0.42 : 0.18).cgColor
        rule.layer?.backgroundColor = color
        divider.layer?.backgroundColor = color
        for row in readings {
            row.meter.increasedContrast = increased
            row.moon?.increasedContrast = increased
        }
        needsDisplay = true
        // 重开时已固定的提示会根据实际宽度从短句切换为完整文案，布局和校色不播放交互动效。
        updateHint(animated: false)
    }

    @discardableResult func cancelSelection() -> Bool {
        guard pinned != nil else { return false }
        pinned = nil
        onPin(nil)
        updateHint(animated: true)
        return true
    }

    private func updateHint(animated: Bool) {
        let valid = readings.filter { $0.quota.comparison != nil }
        let selected = valid.first { $0.quota.title == (inspected.last ?? pinned) }
        let warning = valid.first { $0.quota.comparison?.needsWarning(reset: $0.quota.resetPresentation) == true }
        guard let row = selected ?? warning ?? valid.first, let comparison = row.quota.comparison else { return }
        isComparisonPinned = pinned == row.quota.title
        let symbol = isComparisonPinned ? "pin.fill" : "sparkle"
        indicator.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: isComparisonPinned ? 11 : 9, weight: .medium))
        let status = comparison.status.replacingOccurrences(of: "参考", with: "匀速")
        let prefix = row.quota.title + " · "
        var detail = status
        if selected != nil {
            let full = comparison.allowance + " · " + comparison.status.replacingOccurrences(of: "比参考", with: "")
            let available = max(232, explanation.bounds.width - 4)
            let font = explanation.font ?? NSFont.systemFont(ofSize: 11.5)
            let width = ((prefix + full) as NSString).size(withAttributes: [.font: font]).width
            detail = width <= available ? full : comparison.compactDetail
        }
        if explanation.stringValue != prefix + detail {
            explanation.stringValue = prefix + detail
            if animated { PanelMotion.appear(explanation, from: 0.66, offset: 2) }
        }
        explanation.textColor = comparison.needsWarning(reset: row.quota.resetPresentation)
            ? MoonPalette.warning : (highContrast ? .white : MoonPalette.rgb(0xCBDCF2))
        explanation.setAccessibilityValue((isComparisonPinned ? "已固定 " : "") + explanation.stringValue)
        explanation.setAccessibilityHelp(row.quota.allowanceHelp)
        for r in readings {
            r.display(comparing: selected === r, pinned: pinned == r.quota.title, highContrast: highContrast)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        MoonPalette.sky.setFill()
        bounds.fill()
        guard !highContrast, !bounds.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        // macOS 14 起 NSView 并不总会裁剪子视图。渐变的延展只覆盖本区附加的提示。
        ctx.clip(to: bounds)
        if !isFlipped {
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)
        }
        // 亮区锚定在月球与标尺之间。下方失败提示换行时，天空不会随之拉伸。
        let height: CGFloat = 305
        let base = NSGradient(colorsAndLocations:
            (MoonPalette.sky, 0), (MoonPalette.rgb(0x142642), 0.12),
            (MoonPalette.rgb(0x253F63), 0.42), (MoonPalette.rgb(0x152D4B), 0.66),
            (MoonPalette.rgb(0x12253E), 1))
        base?.draw(from: .zero, to: NSPoint(x: 0, y: height), options: .drawsAfterEndingLocation)
        let ratio = readings.first(where: { $0.moon != nil })?.quota.freshRatio
        let glow = NSGradient(colorsAndLocations:
            (MoonPalette.rgb(0x5276A2), 0), (MoonPalette.rgb(0x304D75), 0.46),
            (MoonPalette.rgb(0x304D75).withAlphaComponent(0), 1))
        ctx.saveGState()
        ctx.setAlpha(ratio.map { 0.36 + 0.64 * $0 } ?? 0)
        ctx.translateBy(x: bounds.width * 0.79, y: 79)
        ctx.scaleBy(x: bounds.width * 0.54, y: height * 0.42)
        glow?.draw(fromCenter: .zero, radius: 0, toCenter: .zero, radius: 1, options: [])
        ctx.restoreGState()
        NSGradient(starting: MoonPalette.sky, ending: MoonPalette.sky.withAlphaComponent(0))?
            .draw(from: .zero, to: NSPoint(x: 0, y: 45), options: [])
        let edge = MoonPalette.quietTick
        let end = bounds.height
        NSGradient(starting: edge.withAlphaComponent(0), ending: edge.withAlphaComponent(0.085))?
            .draw(from: NSPoint(x: 0, y: end - 24), to: NSPoint(x: 0, y: end), options: [])
        ctx.clip(to: CGRect(x: 0, y: end - 1, width: bounds.width, height: 1))
        NSGradient(colorsAndLocations: (edge.withAlphaComponent(0.08), 0),
                   (edge.withAlphaComponent(0.52), 0.72), (edge.withAlphaComponent(0.12), 1))?
            .draw(in: bounds, angle: 0)
    }
    required init?(coder: NSCoder) { nil }
}

/// 只补齐顶部下拉露出的夜空，不占文档高度或接管额度行的点击。
final class MoonPullBackground: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        wantsLayer = true
        layer?.backgroundColor = MoonPalette.sky.cgColor
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 与滚动区首行共用夜空底色，避免浮窗的材质影响账号对比度。
final class MoonHeaderBackground: NSView {
    var enabled = false { didSet { needsDisplay = true } }
    var contrast = false { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        guard enabled else { return }
        MoonPalette.sky.setFill()
        bounds.fill()
        guard !contrast else { return }
        NSGradient(starting: MoonPalette.rgb(0x233955), ending: MoonPalette.sky)?
            .draw(in: bounds, angle: -90)
        MoonPalette.silver.withAlphaComponent(0.17).setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }
}
