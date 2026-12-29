import AppKit

/// 探索版统一按主次读数区分轨道粗细，参考线尺寸包含描边。
enum ExplorerQuotaBarMetrics {
    static let primaryHeight: CGFloat = 7
    static let secondaryHeight: CGFloat = 6
    static let dotDiameter: CGFloat = 3.2
    static let markerWidth: CGFloat = 4
    static let markerHeight: CGFloat = 16
    static let markerBorder: CGFloat = 1
    static let gapHeight: CGFloat = 2
    static let horizontalInset: CGFloat = 21
    static let canvasHeight = markerHeight + 2 * (gapHeight + 1)
}

/// 月相面板的连续额度条。圆点等分周期，金色竖线标出匀速参考。
/// 由整块读数接管鼠标和键盘，标尺不增加 Tab 停靠点。
final class MoonQuotaMeter: NSView, PanelMotionParticipant {
    private let fillMotion: PanelTween
    private let gapMotion = PanelTween(0)
    private let light = PanelTween(1)
    var revealing: Bool { light.active }

    func illuminate() {
        guard !muted, let remaining, remaining > 0, !increasedContrast, !light.active, !visibleRect.isEmpty else { return }
        light.run(in: self, from: 0, to: 1, duration: PanelMotion.light, linear: true)
    }
    var shownRatio: Double? { remaining == nil ? nil : fillMotion.value }

    func transition(from ratio: Double) {
        guard let remaining, !muted else { return }
        illuminate()
        fillMotion.run(in: self, from: ratio, to: Double(remaining), duration: PanelMotion.move)
    }

    func finishMotion() {
        fillMotion.finish()
        gapMotion.finish()
        light.finish()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { finishMotion() }
    }

    private typealias Metrics = ExplorerQuotaBarMetrics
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
        didSet {
            if comparing != oldValue {
                gapMotion.run(in: self, to: comparing ? 1 : 0, duration: PanelMotion.content)
            }
        }
    }

    /// 绘制高度独立于读数区域的交互范围。填充和差值都按原始比例计算。
    var trackRect: NSRect {
        let height = hero ? Metrics.primaryHeight : Metrics.secondaryHeight
        return NSRect(x: 0, y: bounds.midY - height / 2, width: bounds.width, height: height)
    }
    var fillWidth: CGFloat { bounds.width * (remaining ?? 0) }
    var markerX: CGFloat? { comparison.map { bounds.width * CGFloat($0.referenceRatio) } }

    var markerRect: NSRect? {
        guard let x = markerX, bounds.width > 0 else { return nil }
        let width = min(Metrics.markerWidth, bounds.width)
        let height = Metrics.markerHeight
        // 端点处把描边一并收进轨道，不改变比较使用的原始比例。
        return NSRect(x: min(max(0, x - width / 2), bounds.width - width),
                      y: bounds.midY - height / 2, width: width, height: height)
    }

    var markerCoreRect: NSRect? {
        guard let marker = markerRect, marker.width > 2 * Metrics.markerBorder else { return nil }
        return marker.insetBy(dx: Metrics.markerBorder, dy: Metrics.markerBorder)
    }

    var gapRect: NSRect? {
        guard comparing, let x = markerX, x != fillWidth else { return nil }
        return NSRect(x: min(fillWidth, x), y: 0, width: abs(fillWidth - x), height: Metrics.gapHeight)
    }

    var dotDiameter: CGFloat { Metrics.dotDiameter }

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
        fillMotion = PanelTween(Double(remaining ?? 0))
        comparison = model.comparison
        tier = RemainingColorTier(remaining: model.remaining)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        // 居中竖线和底部差值线间保留 1pt，整块读数仍负责命中。
        heightAnchor.constraint(equalToConstant: Metrics.canvasHeight).isActive = true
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

        // 保持整条真实余量可读，银光沿填充扫过，始终不越过读数或盖住金线。
        let fillWidth = bounds.width * CGFloat(fillMotion.value)
        if fillWidth > 0 {
            // 低于 1% 时仍按真实宽度画。跨过填充边界的圆点分两色显示。
            let rect = NSRect(x: 0, y: track.minY, width: fillWidth, height: track.height)
            let fill = NSBezierPath(roundedRect: rect, xRadius: min(radius, fillWidth / 2), yRadius: radius)
            ink.setFill()
            if muted || increasedContrast { fill.fill() }
            else {
                NSGradient(starting: ink.blended(withFraction: 0.23, of: MoonPalette.rgb(0x669FE0)) ?? ink,
                           ending: ink)?.draw(in: fill, angle: 0)
            }
            NSGraphicsContext.saveGraphicsState()
            fill.addClip()
            if light.active, !increasedContrast {
                let t = PanelMotion.reveal(light.value, index: hero ? 0 : 1, count: 2)
                MoonPalette.sky.withAlphaComponent(0.48).setFill()
                NSRect(x: t * fillWidth, y: rect.minY, width: fillWidth * (1 - t), height: rect.height).fill()
                let x = (fillWidth + 84) * light.value - 42
                let glow = MoonPalette.silver
                NSGradient(colorsAndLocations: (glow.withAlphaComponent(0), 0),
                    (glow.withAlphaComponent(0.88), 0.5), (glow.withAlphaComponent(0), 1))?
                    .draw(from: NSPoint(x: x - 42, y: 0), to: NSPoint(x: x + 42, y: 0), options: [])
            }
            MoonPalette.sky.withAlphaComponent(increasedContrast ? 0.75 : 0.44).setFill()
            dots.fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        guard let marker = markerRect, let core = markerCoreRect else { return }
        // 深色细边让金线在浅色填充、低余额警示色和空轨上都可辨。
        MoonPalette.sky.withAlphaComponent(increasedContrast ? 1 : 0.8).setFill()
        NSBezierPath(roundedRect: marker, xRadius: 1, yRadius: 1).fill()
        MoonPalette.gold.setFill()
        NSGraphicsContext.saveGraphicsState()
        if !increasedContrast, gapMotion.value > 0 {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 5
            shadow.shadowOffset = .zero
            shadow.shadowColor = MoonPalette.gold.withAlphaComponent(0.75 * gapMotion.value)
            shadow.set()
        }
        core.fill()
        NSGraphicsContext.restoreGraphicsState()
        guard let x = markerX, gapMotion.value > 0 else { return }
        let tip = x + (fillWidth - x) * CGFloat(gapMotion.value)
        let gap = NSRect(x: min(tip, x), y: 0, width: abs(tip - x), height: Metrics.gapHeight)
        guard gap.width > 0 else { return }
        NSBezierPath(roundedRect: gap, xRadius: min(gap.width, gap.height) / 2, yRadius: gap.height / 2).fill()
    }
}
