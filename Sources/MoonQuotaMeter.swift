import AppKit

/// 月相面板的连续额度条。圆点等分周期，金色竖线标出匀速参考。
/// 由整块读数接管鼠标和键盘，标尺不增加 Tab 停靠点。
final class MoonQuotaMeter: NSView {
    private let hero: Bool
    private let divisions: Int
    private let remaining: CGFloat?
    private let comparison: QuotaOverview.Comparison?
    private let muted: Bool
    private let tier: RemainingColorTier

    var increasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
        didSet { if increasedContrast != oldValue { needsDisplay = true } }
    }
    var comparing = false {
        didSet { if comparing != oldValue { needsDisplay = true } }
    }

    /// 绘制高度独立于读数区域的交互范围。填充和差值都按原始比例计算。
    var trackRect: NSRect {
        let height: CGFloat = hero ? 4 : 3
        return NSRect(x: 0, y: bounds.midY - height / 2, width: bounds.width, height: height)
    }
    var fillWidth: CGFloat { bounds.width * (remaining ?? 0) }
    var markerX: CGFloat? { comparison.map { bounds.width * CGFloat($0.referenceRatio) } }

    var markerRect: NSRect? {
        guard let x = markerX, bounds.width > 0 else { return nil }
        let width = min(1.5, bounds.width)
        let height: CGFloat = hero ? 11 : 9
        // 端点处把线身收进轨道，0% 和 100% 都能看见完整竖线。
        return NSRect(x: min(max(0, x - width / 2), bounds.width - width),
                      y: bounds.midY - height / 2, width: width, height: height)
    }

    var dotDiameter: CGFloat { hero ? 2.5 : 2 }

    var dotCenters: [CGFloat] {
        // 按圆点边缘避让参考线，尺寸变化时仍留出 1pt。
        let exclusion = markerRect?.insetBy(dx: -(dotDiameter / 2 + 1), dy: 0)
        return (1..<divisions).compactMap { index in
            let x = bounds.width * CGFloat(index) / CGFloat(divisions)
            if let exclusion, x >= exclusion.minX && x <= exclusion.maxX { return nil }
            return x
        }
    }

    init(model: UsagePanelModel.Quota, hero: Bool) {
        self.hero = hero
        divisions = model.divisions
        let elapsed = model.resetPresentation?.phase == .elapsed
        muted = elapsed || model.notices.contains { $0.level != .info }
        remaining = model.remainingRatio.flatMap {
            !elapsed && $0.isFinite && (0...1).contains($0) ? CGFloat($0) : nil
        }
        comparison = model.comparison
        tier = RemainingColorTier(remaining: model.remaining)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: hero ? 22 : 18).isActive = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    private var ink: NSColor {
        if muted { return NSColor.white.withAlphaComponent(increasedContrast ? 0.7 : 0.48) }
        let normal = hero ? MoonPalette.tick : MoonPalette.quietTick
        return MoonPalette.valueColor(tier, normal: increasedContrast ? .white : normal)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !bounds.isEmpty else { return }
        let track = trackRect
        let radius = track.height / 2
        NSColor.white.withAlphaComponent(increasedContrast ? 0.36 : 0.18).setFill()
        NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()

        let dots = NSBezierPath()
        let size = dotDiameter
        for x in dotCenters {
            dots.appendOval(in: NSRect(x: x - size / 2, y: track.midY - size / 2, width: size, height: size))
        }
        NSColor.white.withAlphaComponent(increasedContrast ? 0.8 : 0.52).setFill()
        dots.fill()

        if fillWidth > 0 {
            // 低于 1% 时仍按真实宽度画。跨过填充边界的圆点分两色显示。
            let rect = NSRect(x: 0, y: track.minY, width: fillWidth, height: track.height)
            let fill = NSBezierPath(roundedRect: rect, xRadius: min(radius, fillWidth / 2), yRadius: radius)
            ink.setFill()
            fill.fill()
            NSGraphicsContext.saveGraphicsState()
            fill.addClip()
            MoonPalette.sky.withAlphaComponent(increasedContrast ? 0.75 : 0.44).setFill()
            dots.fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        guard let marker = markerRect else { return }
        // 深色细边让金线在浅色填充、低余额警示色和空轨上都可辨。
        let outline = marker.insetBy(dx: -0.75, dy: -0.75).intersection(bounds)
        MoonPalette.sky.withAlphaComponent(increasedContrast ? 1 : 0.8).setFill()
        NSBezierPath(roundedRect: outline, xRadius: 1.5, yRadius: 1.5).fill()
        MoonPalette.gold.setFill()
        NSBezierPath(roundedRect: marker, xRadius: 0.75, yRadius: 0.75).fill()
        guard comparing, let x = markerX, x != fillWidth else { return }
        let gap = NSRect(x: min(fillWidth, x), y: 0, width: abs(fillWidth - x), height: 1.5)
        NSBezierPath(roundedRect: gap, xRadius: 0.75, yRadius: 0.75).fill()
    }
}
