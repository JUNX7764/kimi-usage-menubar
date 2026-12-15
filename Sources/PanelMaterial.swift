import AppKit

/// 实际绘制状态独立于用户选择；显示选项变动只更新背景，不拆掉正在交互的内容。
struct KimiPanelMaterial: Equatable {
    let style: PanelBackgroundStyle
    let increasedContrast: Bool
    static let solid = KimiPanelMaterial(style: .solid, increasedContrast: false)
    static let radius: CGFloat = 12
}

/// 独立的非交互底层。玻璃视图只负责折射，边缘和底色在其上绘制，不改变卡片约束。
final class KimiCardSurface: NSView {
    private(set) var material = KimiPanelMaterial.solid
    private let tint = CALayer()
    private var glass: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
        layer?.masksToBounds = false
        tint.cornerCurve = .continuous
        tint.cornerRadius = KimiPanelMaterial.radius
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
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let glass = material.style == .liquidGlass
        let contrast = material.increasedContrast
        let opacity: CGFloat = contrast || material.style == .solid ? 1 : glass ? (dark ? 0.55 : 0.40) : 0.83
        let edge = contrast ? (dark ? NSColor.white : .black) : (glass || dark ? .white : .black)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tint.backgroundColor = NSColor(srgbRed: dark ? 0.19 : 1, green: dark ? 0.195 : 1,
                                       blue: dark ? 0.21 : 1, alpha: opacity).cgColor
        tint.borderColor = edge.withAlphaComponent(contrast ? 0.58 : glass ? (dark ? 0.32 : 0.93) : 0.10).cgColor
        tint.borderWidth = contrast || glass ? 1 : 0.5
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowRadius = glass ? 3.5 : 1
        layer?.shadowOffset = CGSize(width: 0, height: glass ? -1.5 : -0.5)
        layer?.shadowOpacity = contrast ? 0 : glass ? 0.14 : 0.045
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
