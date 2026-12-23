import AppKit

private extension NSAppearance {
    var isDarkPanel: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

private func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

/// 实际绘制状态独立于用户选择；显示选项变动只更新背景，不拆掉正在交互的内容。
struct KimiPanelMaterial: Equatable {
    let style: PanelBackgroundStyle
    let increasedContrast: Bool
    static let solid = KimiPanelMaterial(style: .solid, increasedContrast: false)
    static let radius: CGFloat = 12
    static let canvas = NSColor(name: nil) { rgb($0.isDarkPanel ? 0x1C1E23 : 0xF1F2F5) }
    // 使用不透明的冷灰色，避免桌面颜色和多层玻璃降低小字可读性。
    static let secondary = NSColor(name: nil) { appearance in
        switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                            .accessibilityHighContrastDarkAqua]) {
        case .accessibilityHighContrastAqua: return .black
        case .accessibilityHighContrastDarkAqua: return .white
        default: return rgb(appearance.isDarkPanel ? 0xC1C7D1 : 0x595F69)
        }
    }

    func cardColors(dark: Bool) -> [CGColor] {
        if increasedContrast || style == .solid {
            let fill = rgb(dark ? (increasedContrast ? 0x1D2025 : 0x2B2E34) : 0xFFFFFF).cgColor
            return [fill, fill]
        }
        if style == .classicMaterial {
            return dark ? [rgb(0x333941, alpha: 0.82).cgColor, rgb(0x2E333C, alpha: 0.83).cgColor]
                        : [rgb(0xFFFFFF, alpha: 0.83).cgColor, rgb(0xFAFCFF, alpha: 0.82).cgColor]
        }
        return dark ? [rgb(0x263043, alpha: 0.66).cgColor, rgb(0x101622, alpha: 0.74).cgColor]
                    : [rgb(0xFFFFFF, alpha: 0.50).cgColor, rgb(0xF4F8FF, alpha: 0.44).cgColor]
    }
}

/// 页头和页脚没有卡片承托，在两端增加遮罩浓度。中间保留原生玻璃的桌面透色。
final class KimiMaterialVeil: NSView {
    private var material = KimiPanelMaterial.solid
    private var moon = false
    private let tint = CAGradientLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        setAccessibilityElement(false)
        tint.startPoint = CGPoint(x: 0.5, y: 1)
        tint.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.addSublayer(tint)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func apply(_ next: KimiPanelMaterial, moon: Bool = false) {
        guard material != next || self.moon != moon else { return }
        material = next
        self.moon = moon
        isHidden = next.style == .solid
        updateColors()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        guard !isHidden else { return }
        let dark = effectiveAppearance.isDarkPanel
        let liquid = material.style == .liquidGlass
        let middle = rgb(dark ? 0x111624 : 0xCDD7E6,
                         alpha: material.increasedContrast ? 0.92 : (liquid ? 0.38 : 0.60)).cgColor
        let edge = rgb(dark ? 0x191C24 : 0xF3F6FA,
                       alpha: material.increasedContrast ? 0.97 : (liquid ? 0.70 : 0.84)).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if moon {
            // 月相概览没有独立卡片衬底，用一整层浅色雾面保证细刻度和每日柱图清晰。
            let opacity: CGFloat = material.increasedContrast ? 0.97 : (liquid ? 0.62 : 0.78)
            let paper = rgb(dark ? 0x121D2D : 0xF8FAFC, alpha: opacity).cgColor
            tint.colors = [paper, paper, paper, paper, paper, paper]
        } else {
            tint.colors = [edge, edge, middle, middle, edge, edge]
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        guard bounds != tint.frame else { return }
        // 展开卡片不会改变渐变区的实际高度。短面板也要保留头尾的中性色。
        let h = max(180, bounds.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tint.frame = bounds
        tint.locations = [0, 50 / h, 92 / h, 1 - 78 / h, 1 - 36 / h, 1].map { NSNumber(value: Double($0)) }
        CATransaction.commit()
    }
}

/// 独立的非交互底层。玻璃视图只负责折射，边缘和底色在其上绘制，不改变卡片约束。
final class KimiCardSurface: NSView {
    private(set) var material = KimiPanelMaterial.solid
    private let tint = CAGradientLayer()
    private var glass: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
        layer?.masksToBounds = false
        tint.masksToBounds = true
        tint.cornerCurve = .continuous
        tint.cornerRadius = KimiPanelMaterial.radius
        tint.startPoint = CGPoint(x: 0.25, y: 1)
        tint.endPoint = CGPoint(x: 0.72, y: 0)
        tint.zPosition = 1
        layer?.addSublayer(tint)
        updateColors()
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func apply(_ next: KimiPanelMaterial) {
        guard next != material else { return }
        material = next
        if #available(macOS 26.0, *), next.style == .liquidGlass {
            if glass == nil {
                let view = NSGlassEffectView(frame: bounds)
                view.style = .regular
                view.cornerRadius = KimiPanelMaterial.radius
                view.contentView = NSView(frame: bounds)
                view.autoresizingMask = [.width, .height]
                view.setAccessibilityElement(false)
                addSubview(view)
                glass = view
            }
        } else {
            glass?.removeFromSuperview()
            glass = nil
        }
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let dark = effectiveAppearance.isDarkPanel
        let glass = material.style == .liquidGlass
        let contrast = material.increasedContrast
        let edge = (dark || (glass && !contrast)) ? NSColor.white : NSColor.black
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tint.colors = material.cardColors(dark: dark)
        tint.borderColor = edge.withAlphaComponent(contrast ? 0.62 : glass ? (dark ? 0.18 : 0.70) : 0.08).cgColor
        tint.borderWidth = contrast ? 1 : 0.5
        layer?.shadowColor = (dark ? NSColor.black : rgb(0x162C48)).cgColor
        layer?.shadowRadius = glass ? 3.5 : 1
        layer?.shadowOffset = CGSize(width: 0, height: glass ? -1.5 : -0.5)
        layer?.shadowOpacity = contrast || material.style == .solid ? 0 : glass ? 0.12 : 0.06
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        guard tint.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tint.frame = bounds
        let radius = KimiPanelMaterial.radius
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.commit()
    }
}
