import AppKit

extension NSTextField {
    /// 月相只在文字被截断时由 AppKit 展示全文，宽度或内容变化后也无需重算。
    func setPanelTextHelp(_ fullText: String, moon: Bool) {
        if moon { allowsExpansionToolTips = true }
        else { toolTip = fullText }
    }
}

/// 卡头只有一个键盘和辅助功能入口。鼠标可点整行，内嵌周期选择器独立响应。
final class KimiSectionHeading: NSStackView {
    let disclosure = KimiDisclosureButton()
    private weak var accessory: NSView?
    private var tracking: NSTrackingArea?
    private var pressed = false { didSet { updateTint() } }
    private var hovered = false { didSet { updateTint() } }
    private func updateTint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            PanelMotion.tint(self, NSColor.labelColor.withAlphaComponent(pressed ? 0.17 : hovered ? 0.085 : 0))
        }
    }

    static func make(title: String, icon: String, expanded: Bool, target: AnyObject,
                     action: Selector, accessory: NSView? = nil, summary: String? = nil,
                     moonDetails: Bool = false, preview: MoonSectionPreview? = nil,
                     leadingContent: NSView? = nil) -> NSStackView {
        let row = KimiSectionHeading()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = leadingContent == nil ? 6 : 3
        row.wantsLayer = true
        row.layer?.cornerRadius = 6
        if let leadingContent {
            // 月海首行和概览共用同一个读数布局，整行仍由 disclosure 控制开合。
            row.addArrangedSubview(leadingContent)
            row.heightAnchor.constraint(equalTo: leadingContent.heightAnchor).isActive = true
        } else {
            row.heightAnchor.constraint(equalToConstant: moonDetails ? (expanded ? 34 : 41) : 24).isActive = true
            if !moonDetails {
                let symbol = PanelUI.symbol(icon, size: 14, color: KimiPanelMaterial.secondary)
                symbol.widthAnchor.constraint(equalToConstant: 18).isActive = true
                symbol.setAccessibilityElement(false)
                row.addArrangedSubview(symbol)
            }
            let visibleTitle = moonDetails && title == KimiPanelCardID.brief.title ? "每日趋势" : title
            let name = PanelUI.label(visibleTitle, size: moonDetails ? 13 : 12, weight: .semibold,
                color: moonDetails && expanded ? MoonDetailSection.ink : .labelColor, wrapping: false)
            name.setContentCompressionResistancePriority(.required, for: .horizontal)
            name.setAccessibilityElement(false)
            row.addArrangedSubview(name)
            row.addArrangedSubview(PanelUI.spacer())
        }
        let button = row.disclosure
        if expanded, let accessory {
            // 只有周期控件有独立动作；日期和数值仍属于整行开合热区。
            if accessory is KimiPeriodSelector { row.accessory = accessory }
            row.addArrangedSubview(accessory)
        } else if !expanded || moonDetails, let summary, !summary.isEmpty {
            if moonDetails, !expanded, let preview, preview.hasContent {
                row.addArrangedSubview(MoonSummaryGraphic(preview))
            }
            let text = PanelUI.label(summary, size: moonDetails ? 11.5 : 11, color: KimiPanelMaterial.secondary,
                                     wrapping: false, monospacedDigits: true)
            if moonDetails { text.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal) }
            text.alignment = .right
            text.setPanelTextHelp(summary, moon: moonDetails)
            text.setAccessibilityElement(false)
            button.setAccessibilityValue(summary)
            row.addArrangedSubview(text)
        }
        button.identifier = NSUserInterfaceItemIdentifier("kimi-heading-\(title)")
        button.target = target
        button.action = action
        button.isBordered = false
        button.wantsLayer = true
        button.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right",
                               accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: moonDetails ? 10 : 12, weight: .regular))
        button.contentTintColor = KimiPanelMaterial.secondary
        button.setAccessibilityExpanded(expanded)
        button.setAccessibilityLabel((expanded ? "折叠" : "展开") + title)
        button.setButtonType(.momentaryChange)
        button.widthAnchor.constraint(equalToConstant: moonDetails ? 18 : 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        row.addArrangedSubview(button)
        return row
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if let accessory, hit === accessory || hit.isDescendant(of: accessory) { return hit }
        if hit.identifier?.rawValue == "kimi-trend-range" { return hit }
        return hit === disclosure ? hit : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { pressed = true }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        guard pressed, let parent = superview,
              hitTest(parent.convert(event.locationInWindow, from: nil)) === self else { return }
        disclosure.performClick(nil)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    private var turnOrigin = 0.0
    var displayedTurn: Double { PanelMotion.activeTurn(of: disclosure, origin: turnOrigin)?.angle ?? 0 }

    func lightOrigin(in card: NSView) -> CGPoint {
        disclosure.convert(CGPoint(x: disclosure.bounds.midX, y: disclosure.bounds.midY), to: card)
    }

    func animateToggle(expanding: Bool, priorTurn: Double) {
        guard window != nil else { return }
        PanelMotion.pulse(self, color: .controlAccentColor)
        // 窗口坐标下右为 0°、下为 −90°。换符号后只转回上次已经走过的角度。
        let quarter = Double.pi / 2
        let remaining = quarter - abs(priorTurn)
        guard remaining > 0 else { return }
        turnOrigin = expanding ? remaining : -remaining
        PanelMotion.turn(disclosure, from: turnOrigin, duration: PanelMotion.content * remaining / quarter)
    }
}

final class KimiDisclosureButton: NSButton {
    override var acceptsFirstResponder: Bool { isEnabled }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 49: performClick(nil)
        default: super.keyDown(with: event)
        }
    }
}
