import AppKit

/// 月相面板的额度标尺。长刻度分隔窗口，倒三角标出匀速参考。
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

    /// 始终使用原始比例，不将小于 1% 的余额舍入成空条或一整格。
    var fillWidth: CGFloat { bounds.width * (remaining ?? 0) }
    var markerX: CGFloat? { comparison.map { bounds.width * CGFloat($0.referenceRatio) } }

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
        heightAnchor.constraint(equalToConstant: 18).isActive = true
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

    private func ink(onDark dark: Bool) -> NSColor {
        if muted { return (dark ? NSColor.white : .black).withAlphaComponent(0.45) }
        switch tier {
        case .red, .orange:
            if hero {
                return tier == .red ? NSColor(srgbRed: 1, green: 0.66, blue: 0.61, alpha: 1)
                                    : NSColor(srgbRed: 1, green: 0.81, blue: 0.58, alpha: 1)
            }
            return tier.color(for: effectiveAppearance)
        case .normal, .green:
            if increasedContrast { return dark ? .white : .black }
            if hero { return NSColor(srgbRed: 0.84, green: 0.90, blue: 1, alpha: 1) }
            return dark ? NSColor(srgbRed: 0.63, green: 0.75, blue: 1, alpha: 1)
                        : NSColor(srgbRed: 0.25, green: 0.37, blue: 0.58, alpha: 1)
        }
    }

    private func ticks() -> NSBezierPath {
        // 主表盘每小时十小格。半宽标尺按窗口等分，保持每格约 4–5pt。
        let steps = hero ? 10 : max(1, 28 / divisions)
        let count = steps * divisions
        let scale = window?.backingScaleFactor ?? 2
        let width = min((CGFloat(hero ? 2.5 : 2) * scale).rounded() / scale, bounds.width / CGFloat(count + 1))
        let pitch = (bounds.width - width) / CGFloat(count)
        let path = NSBezierPath()
        for index in 0...count {
            let major = index.isMultiple(of: steps)
            let height: CGFloat = (hero ? 7 : 5) + (major ? 3 : 0)
            let x = (CGFloat(index) * pitch * scale).rounded() / scale
            let rect = NSRect(x: x, y: bounds.midY - height / 2, width: width, height: height)
            path.appendRoundedRect(rect, xRadius: 0.75, yRadius: 0.75)
        }
        return path
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !bounds.isEmpty else { return }
        let dark = hero || effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let foreground: NSColor = dark ? .white : .black
        let scale = ticks()
        foreground.withAlphaComponent(increasedContrast ? 0.32 : dark ? 0.22 : 0.13).setFill()
        scale.fill()
        if fillWidth > 0 {
            NSGraphicsContext.saveGraphicsState()
            NSRect(x: 0, y: 0, width: fillWidth, height: bounds.height).clip()
            ink(onDark: dark).setFill()
            scale.fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        guard let x = markerX, let comparison else { return }
        // 只平移三角形底边，尖端和差值线在 0% 与 100% 仍对准真实端点。
        let half = min(3, bounds.width / 2)
        let center = min(max(x, half), bounds.width - half)
        let marker = NSBezierPath()
        marker.move(to: NSPoint(x: center - half, y: bounds.maxY))
        marker.line(to: NSPoint(x: center + half, y: bounds.maxY))
        marker.line(to: NSPoint(x: x, y: bounds.maxY - 3.5))
        marker.close()
        foreground.setFill()
        marker.fill()
        guard comparing, comparison.difference != 0 else { return }
        let gap = NSRect(x: min(fillWidth, x), y: 0, width: abs(fillWidth - x), height: 1.5)
        let ahead = comparison.difference > 0
        let tint: NSColor = dark
            ? (ahead ? NSColor(srgbRed: 0.55, green: 0.88, blue: 0.75, alpha: 1)
                     : NSColor(srgbRed: 1, green: 0.76, blue: 0.53, alpha: 1))
            : (ahead ? RemainingColorTier.green : .orange).color(for: effectiveAppearance)
        tint.setFill()
        NSBezierPath(roundedRect: gap, xRadius: 0.75, yRadius: 0.75).fill()
    }
}
