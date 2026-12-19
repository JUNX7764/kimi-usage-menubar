import AppKit

/// 面板结构与背景材质分开记忆。未选择过的安装、未知值均使用经典版。
enum KimiPanelDesign: String, CaseIterable {
    case classic, moon
    static let key = "panel.design.v1"
    var title: String { self == .classic ? "经典" : "月相 · 探索版" }

    static func parse(_ raw: String?) -> Self { raw.flatMap(Self.init(rawValue:)) ?? .classic }
    static func load() -> Self { parse(UserDefaults.standard.string(forKey: key)) }
}

enum MoonPalette {
    static let sky = NSColor(srgbRed: 0.063, green: 0.114, blue: 0.231, alpha: 1)
    static let mist = NSColor(srgbRed: 0.80, green: 0.86, blue: 0.97, alpha: 1)
    static let paper = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.098, green: 0.11, blue: 0.141, alpha: 1)
            : NSColor(srgbRed: 0.988, green: 0.992, blue: 1, alpha: 1)
    }
}

/// 一整块读数区域只提供一个焦点。移动鼠标和 Tab 临时查看，按下后固定比较。
final class MoonReading: NSButton {
    let quota: UsagePanelModel.Quota
    let valueLabel: NSTextField
    let resetLabel: NSTextField
    let meter: MoonQuotaMeter
    let moon: MoonPhaseView?
    var onInspect: ((Bool) -> Void)?
    var onPin: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var hovered = false
    private var focused = false

    init(_ quota: UsagePanelModel.Quota, hero: Bool) {
        self.quota = quota
        let elapsed = quota.resetPresentation?.phase == .elapsed
        let muted = elapsed || quota.notices.contains { $0.level != .info }
        let ratio = elapsed ? nil : quota.remainingRatio.flatMap { (0...1).contains($0) ? $0 : nil }
        let value = Fmt.quotaPct(ratio)
        let accent = RemainingColorTier(remaining: quota.remaining)
        let color: NSColor
        if muted || ratio == nil {
            color = hero ? MoonPalette.mist : KimiPanelMaterial.secondary
        } else if hero {
            switch accent {
            case .red: color = NSColor(srgbRed: 1, green: 0.70, blue: 0.65, alpha: 1)
            case .orange: color = NSColor(srgbRed: 1, green: 0.82, blue: 0.65, alpha: 1)
            case .green, .normal: color = .white
            }
        } else {
            color = accent.color()
        }
        let secondary = hero ? MoonPalette.mist : KimiPanelMaterial.secondary
        let size: CGFloat = hero ? (value.count > 3 ? 46 : 52) : 26
        valueLabel = PanelUI.label(value, size: size, weight: .medium, color: color,
                                   wrapping: false, monospacedDigits: true)
        if value.hasSuffix("%") {
            let text = NSMutableAttributedString(attributedString: valueLabel.attributedStringValue)
            text.addAttribute(.font, value: NSFont.systemFont(ofSize: hero ? 26 : 16, weight: .medium),
                              range: NSRange(location: text.length - 1, length: 1))
            valueLabel.attributedStringValue = text
        }
        let reset = Self.shortReset(quota)
        resetLabel = PanelUI.label(reset, size: hero ? 12 : 11.5, color: secondary,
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
        let warning = quota.comparison?.needsWarning(reset: quota.resetPresentation) == true
        let suffix = muted && !elapsed ? " · 未更新" : warning ? (ratio == 0 ? " · 已用尽" : " · 偏低") : ""
        let label = PanelUI.label(quota.title + "剩余" + suffix, size: hero ? 13 : 12, weight: .medium,
                                  color: secondary, wrapping: false)
        if let moon {
            moon.translatesAutoresizingMaskIntoConstraints = false
            addSubview(moon)
            NSLayoutConstraint.activate([
                moon.topAnchor.constraint(equalTo: topAnchor),
                moon.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
                moon.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.49),
                moon.heightAnchor.constraint(equalToConstant: 118)
            ])
        }
        [label, valueLabel, resetLabel, meter].forEach { addSubview($0) }
        let inset: CGFloat = hero ? 21 : 0
        for field in [label, valueLabel, resetLabel] {
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset).isActive = true
            field.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -inset).isActive = true
            field.setAccessibilityElement(false)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: hero ? 143 : 91),
            label.topAnchor.constraint(equalTo: topAnchor, constant: hero ? 7 : 0),
            valueLabel.topAnchor.constraint(equalTo: label.bottomAnchor, constant: hero ? 0 : 3),
            resetLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: hero ? -37 : 0),
            meter.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            meter.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            meter.bottomAnchor.constraint(equalTo: bottomAnchor, constant: hero ? -10 : -21)
        ])
        setAccessibilityLabel(quota.title + "剩余额度")
        setAccessibilityValue([value, quota.resetDisplayText, quota.paceDetail, quota.comparison?.detail]
            .compactMap { $0 }.joined(separator: "，"))
        setAccessibilityHelp(([quota.allowanceHelp] + quota.notices.map(\.text)).joined(separator: "\n"))
    }

    /// 在半宽列省略星期，临近重置时保留分钟数。辅助功能仍提供完整日期。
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
    override func draw(_ dirtyRect: NSRect) {
        guard moon != nil else { return }
        MoonPalette.sky.setFill()
        bounds.fill()
        NSGradient(starting: NSColor(srgbRed: 0.21, green: 0.34, blue: 0.55, alpha: 1),
                   ending: MoonPalette.sky)?.draw(in: bounds, relativeCenterPosition: NSPoint(x: 0.54, y: 0))
        // 与固定的深蓝页眉相接，避免滚动内容起点出现一道色带。
        NSGradient(starting: MoonPalette.sky, ending: MoonPalette.sky.withAlphaComponent(0))?
            .draw(from: NSPoint(x: 0, y: isFlipped ? 0 : bounds.height),
                  to: NSPoint(x: 0, y: isFlipped ? 47 : bounds.height - 47), options: [])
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

/// 只消费已有的三个窗口，不按告警或余额重排。顶端与头部连续，下方两列等宽。
final class MoonQuotaSection: NSView {
    let readings: [MoonReading]
    let explanation = PanelUI.label("", size: 11.5, wrapping: false, monospacedDigits: true)
    private var pinned: String?
    private var inspected: [String] = []
    private var onPin: (String?) -> Void

    init(quotas: [UsagePanelModel.Quota], pinned: String?, onPin: @escaping (String?) -> Void) {
        self.onPin = onPin
        self.pinned = pinned
        readings = quotas.map { MoonReading($0, hero: $0.windowDuration == QuotaPace.fiveHourDuration) }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let stack = PanelUI.stack(spacing: 0)
        addSubview(stack)
        PanelUI.pin(stack, to: self)
        guard let hero = readings.first(where: { $0.moon != nil }),
              let week = readings.first(where: { $0.quota.windowDuration == QuotaPace.sevenDayDuration }),
              let month = readings.first(where: { $0.quota.windowDuration == QuotaPace.monthDuration }) else { return }
        PanelUI.addFullWidth(hero, to: stack)
        let body = PanelUI.stack(spacing: 10)
        body.edgeInsets = NSEdgeInsets(top: 16, left: 21, bottom: 11, right: 21)
        body.alignment = .leading
        let pair = NSView()
        pair.translatesAutoresizingMaskIntoConstraints = false
        let rule = NSBox()
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.boxType = .separator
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
        body.addArrangedSubview(pair)
        pair.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -42).isActive = true
        for row in readings {
            row.onInspect = { [weak self, weak row] active in
                guard let self, let row, row.quota.comparison != nil else { return }
                self.inspected.removeAll { $0 == row.quota.title }
                if active { self.inspected.append(row.quota.title) }
                self.updateHint()
            }
            row.onPin = { [weak self, weak row] in
                guard let self, let row else { return }
                self.pinned = self.pinned == row.quota.title ? nil : row.quota.title
                self.onPin(self.pinned)
                self.updateHint()
            }
        }
        if quotas.contains(where: { $0.comparison != nil }) {
            explanation.allowsExpansionToolTips = false
            body.addArrangedSubview(explanation)
            explanation.widthAnchor.constraint(equalTo: pair.widthAnchor).isActive = true
        }
        for quota in quotas {
            for var notice in quota.notices {
                notice.text = quota.title + " · " + notice.text
                for view in PanelUI.notices([notice]) {
                    body.addArrangedSubview(view)
                    view.widthAnchor.constraint(equalTo: pair.widthAnchor).isActive = true
                }
            }
        }
        PanelUI.addFullWidth(body, to: stack)
        updateHint()
    }

    func applyContrast(_ increased: Bool) {
        for row in readings {
            row.meter.increasedContrast = increased
            row.moon?.increasedContrast = increased
        }
    }

    @discardableResult func cancelSelection() -> Bool {
        guard pinned != nil else { return false }
        pinned = nil
        onPin(nil)
        updateHint()
        return true
    }

    private func updateHint() {
        let valid = readings.filter { $0.quota.comparison != nil }
        let selected = valid.first { $0.quota.title == (inspected.last ?? pinned) }
        let warning = valid.first { $0.quota.comparison?.needsWarning(reset: $0.quota.resetPresentation) == true }
        guard let row = selected ?? warning ?? valid.first, let comparison = row.quota.comparison else { return }
        let locked = pinned == row.quota.title
        let prefix = locked ? "已固定 " : "▾  "
        let status = comparison.status.replacingOccurrences(of: "参考", with: "匀速")
        explanation.stringValue = prefix + row.quota.title + " · " + status
        if selected != nil {
            let detail = comparison.compactDetail
            let reference = detail.hasPrefix("折合") ? "匀速" : ""
            let text = prefix + row.quota.title + " · " + reference + detail
            let available = explanation.bounds.width
            let font = explanation.font ?? NSFont.systemFont(ofSize: 11.5)
            let width = (text as NSString).size(withAttributes: [.font: font]).width
            explanation.stringValue = available > 0 && width > available - 4
                ? prefix + row.quota.title + " · " + detail : text
        }
        explanation.textColor = comparison.needsWarning(reset: row.quota.resetPresentation)
            ? RemainingColorTier.red.color() : KimiPanelMaterial.secondary
        explanation.setAccessibilityHelp(row.quota.allowanceHelp)
        for r in readings { r.meter.comparing = selected === r }
    }
    required init?(coder: NSCoder) { nil }
}
