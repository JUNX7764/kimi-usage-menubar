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

// 依赖卡片、月相分区和品牌色的动效只随面板材质编译，通用时钟和插值保持独立。
extension PanelMotion {
    /// 独立于控件的装饰层。模型层始终透明，动画结束或被替换后只移除自己。
    private static func ornament(in view: NSView, named name: String) -> CALayer? {
        view.layer?.sublayers?.first { $0.name == name }
    }

    private static func play(_ layer: CALayer, in host: NSView, name: String, start: Sample, delay: TimeInterval = 0,
                             duration: TimeInterval, animations: [CAAnimation]) {
        ornament(in: host, named: name)?.removeFromSuperlayer()
        let group = CAAnimationGroup()
        group.setValue(NSNumber(value: Double(start.position)), forKey: "origin")
        group.setValue(NSNumber(value: start.opacity), forKey: "alpha")
        group.duration = duration
        for animation in animations { animation.duration = duration }
        group.animations = animations
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak layer] in layer?.removeFromSuperlayer() }
        layer.name = name
        layer.opacity = 0
        host.layer?.insertSublayer(layer, at: 0)
        if delay > 0 {
            group.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
            group.fillMode = .backwards
        }
        layer.add(group, forKey: name)
        CATransaction.commit()
    }

    private static func frames(_ path: String, _ values: [Any], times: [NSNumber]) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: path)
        animation.values = values
        animation.keyTimes = times
        // 几何姿态有明确的回弹落点。透明度和选择底色不使用会越界的样条插值。
        animation.calculationMode = path == "opacity" || path == "position.x" ? .linear : .cubic
        return animation
    }

    /// 在一次事件内可能连续重建，未提交时以第一帧为准。只携带无数据的几何和亮度。
    struct Sample {
        let position: CGFloat
        let opacity: Float
    }

    private static func sample(_ host: NSView, name: String, reading: (CALayer) -> CGFloat?) -> Sample? {
        guard let layer = ornament(in: host, named: name),
              let group = layer.animation(forKey: name) as? CAAnimationGroup else { return nil }
        if group.beginTime != 0, let shown = layer.presentation(), let value = reading(shown) {
            return Sample(position: value, opacity: shown.opacity)
        }
        guard let position = group.value(forKey: "origin") as? NSNumber,
              let opacity = group.value(forKey: "alpha") as? NSNumber else { return nil }
        return Sample(position: CGFloat(position.doubleValue), opacity: opacity.floatValue)
    }

    private static func lightHost(_ card: NSView) -> NSView { (card as? PanelCardView)?.surface ?? card }

    static func lightSample(_ card: NSView) -> Sample? {
        sample(lightHost(card), name: "fusion.light") { shown in
            guard let stops = (shown as? CAGradientLayer)?.locations, stops.count == 4 else { return nil }
            return CGFloat(stops[2].doubleValue)
        }
    }

    /// 光带从实际的图表选中列或标题向外展开，收起时向同一处汇聚。
    /// 渐变严格裁在衬底内，文字、读数和鼠标热区不随光带移动。
    static func focus(_ card: NSView, at point: CGPoint, opening: Bool,
                      from prior: Sample? = nil, delay: TimeInterval = 0) {
        let host = lightHost(card)
        guard !reduced, !contrast, host.window != nil, !host.visibleRect.isEmpty,
              host is KimiCardSurface || host is MoonDetailSection else { return }
        let bounds = host.bounds
        let origin = host.convert(point, from: card)
        let spot = CAGradientLayer()
        spot.frame = bounds
        spot.type = .radial
        if host is KimiCardSurface {
            spot.zPosition = 2 // 在材质层之上，仍在所有文字和控件之下
            spot.cornerRadius = KimiPanelMaterial.radius
            spot.cornerCurve = .continuous
        }
        // 用不随开合变化的宽度定义波前半径，避免高度变化时相同进度对应不同的可见距离。
        let radius = bounds.width * 1.1
        spot.startPoint = CGPoint(x: origin.x / bounds.width, y: origin.y / bounds.height)
        spot.endPoint = CGPoint(x: spot.startPoint.x + radius / bounds.width,
                                y: spot.startPoint.y + radius / bounds.height)
        host.effectiveAppearance.performAsCurrentDrawingAppearance {
            let ink = PanelAccent.codex.color
            spot.colors = [0.015, 0.075, 0.19, 0].map { ink.withAlphaComponent($0).cgColor }
        }
        func stops(_ edge: CGFloat) -> [NSNumber] {
            [0, max(0, edge - 0.24), edge, min(1, edge + 0.13)].map { NSNumber(value: Double($0)) }
        }
        let start = prior ?? Sample(position: opening ? 0.035 : 0.98, opacity: 0)
        let end: CGFloat = opening ? 0.98 : 0.035
        guard abs(start.position - end) > 0.001 || start.opacity > 0 else { return }
        let sweep = CABasicAnimation(keyPath: "locations")
        sweep.fromValue = stops(start.position)
        sweep.toValue = stops(end)
        sweep.timingFunction = CAMediaTimingFunction(controlPoints: 0.24, 0.66, 0.34, 1)
        spot.locations = stops(end)
        let glow = frames("opacity", [start.opacity, 1, 0.78, 0], times: [0, 0.2, 0.52, 1])
        play(spot, in: host, name: "fusion.light", start: start, delay: delay, duration: number, animations: [sweep, glow])
    }

    /// 仅让经典卡片的独立材质向前落定。锚点沿用 AppKit 的值，内容始终位于最终位置。
    static func enter(_ card: NSView, at point: CGPoint, depth: Int, delay: TimeInterval) {
        guard !reduced, !contrast, !card.visibleRect.isEmpty else { return }
        if let surface = (card as? PanelCardView)?.surface, let layer = surface.layer {
            let x = (0.5 - layer.anchorPoint.x) * layer.bounds.width
            let y = (0.5 - layer.anchorPoint.y) * layer.bounds.height
            let inset = min(0.054, 0.028 + CGFloat(depth) * 0.009)
            let poses = [1 - inset, 1.009, 0.998, 1].map { scale -> NSValue in
                var matrix = CATransform3DMakeScale(scale, scale, 1)
                matrix.m41 = x * (1 - scale)
                matrix.m42 = y * (1 - scale)
                return NSValue(caTransform3D: matrix)
            }
            let rise = frames("transform", poses, times: [0, 0.56, 0.83, 1])
            rise.duration = move
            rise.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
            rise.fillMode = .backwards
            layer.add(rise, forKey: "fusion.depth")
        }
        focus(card, at: point, opening: true, delay: delay)
    }

    static func pressSample(_ view: NSView) -> Sample? {
        sample(view, name: "fusion.press") { (view.bounds.width - $0.bounds.width) / 2 }
    }

    /// 回弹只作用于边框。按下、释放、两次幅度递减的反向运动均在原点击范围内。
    static func press(_ view: NSView, from prior: Sample? = nil) {
        guard !reduced, !contrast, view.window != nil, !view.visibleRect.isEmpty,
              (view as? NSControl)?.isEnabled != false, view.bounds.height >= 14 else { return }
        let start = prior ?? pressSample(view) ?? Sample(position: 1, opacity: 0)
        let rim = CALayer()
        rim.frame = view.bounds
        rim.cornerRadius = max(5, (view.layer?.cornerRadius ?? 6) - 1)
        rim.cornerCurve = .continuous
        rim.borderWidth = 1.25
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            rim.borderColor = PanelAccent.codex.color.withAlphaComponent(0.53).cgColor
        }
        let sizes = [start.position, 3.4, 0.18, 1.55, 0.86, 1].map { inset in
            NSValue(size: view.bounds.insetBy(dx: inset, dy: inset * 0.72).size)
        }
        let squeeze = frames("bounds.size", sizes, times: [0, 0.20, 0.44, 0.65, 0.84, 1])
        let fade = frames("opacity", [start.opacity, 1, 0.86, 0], times: [0, 0.18, 0.56, 1])
        play(rim, in: view, name: "fusion.press", start: start, duration: move, animations: [squeeze, fade])
    }

    static func settle(_ chip: CALayer, from x: CGFloat, to end: CGFloat) {
        let direction = max(-1.5, min(1.5, (end - x) * 0.04))
        guard !reduced, abs(end - x) > 0.01 else { return }
        let slide = frames("position.x", [x, end + direction, end - direction * 0.32, end],
                           times: [0, 0.56, 0.81, 1])
        slide.timingFunctions = [.init(name: .easeOut), .init(name: .easeInEaseOut), .init(name: .easeInEaseOut)]
        slide.duration = move
        chip.add(slide, forKey: "fusion.select")
    }
}
