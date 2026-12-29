import AppKit

/// 动画只改变展示层。尺寸、可读值、命中区域和键盘焦点始终使用新的最终状态。
enum PanelMotion {
    // 只缩放视觉时间。悬停开关、刷新忙碌提示、回执和网络时钟保持原值。
    static let speed = 0.75
    static let feedback = 0.12 / speed
    static let content = 0.18 / speed
    static let move = 0.24 / speed
    static let number = 0.32 / speed
    static let light = 0.48 / speed
    static let receipt = 0.80 / speed
    static let exit = 0.15 / speed

    /// 阶梯入场总错峰有上限，长列表也不会积累等待时间。
    static func stagger(_ index: Int) -> TimeInterval {
        min(4, Double(max(0, index))) * 0.026 / speed
    }

    /// 全组共用一个线性时钟。首尾柱在同一个有限窗口内依次生长。
    static func reveal(_ progress: Double, index: Int, count: Int) -> CGFloat {
        let phase = Double(index) / Double(max(1, count - 1))
        return CGFloat(ease((progress - phase * 0.38) / 0.62))
    }

    static var reduced: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ||
            CommandLine.arguments.contains("--visual-preview-reduce-motion")
    }
    static var contrast: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ||
            CommandLine.arguments.contains("--visual-preview-increase-contrast")
    }

    static func ease(_ fraction: Double) -> Double {
        let t = 1 - min(1, max(0, fraction))
        return 1 - t * t * t
    }

    static func animate(_ layer: CALayer?, _ path: String, from: Any, to: Any,
                        duration: TimeInterval, key: String, delay: TimeInterval = 0) {
        guard let layer else { return }
        guard !reduced else { layer.removeAnimation(forKey: "fusion." + key); return }
        let animation = CABasicAnimation(keyPath: path)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        if delay > 0 {
            animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
            animation.fillMode = .backwards
        }
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.21, 0.78, 0.26, 1)
        layer.add(animation, forKey: "fusion." + key)
    }

    /// AppKit 管理的图层往往以左下角为锚点。围绕符号自身中心旋转，避免绕角甩出按钮。
    /// 不改图层的锚点、frame 和命中区。
    static func turn(_ view: NSView, from angle: Double, duration: TimeInterval) {
        guard view.window != nil, let layer = view.layer, !reduced else { return }
        let x = (0.5 - layer.anchorPoint.x) * layer.bounds.width
        let y = (0.5 - layer.anchorPoint.y) * layer.bounds.height
        let rotation = CAKeyframeAnimation(keyPath: "transform")
        rotation.duration = duration
        rotation.values = (0...32).map { step in
            let t = ease(Double(step) / 32)
            let start = CATransform3DMakeTranslation(x, y, 0)
            let turn = CATransform3DRotate(start, angle * (1 - t), 0, 0, 1)
            return NSValue(caTransform3D: CATransform3DTranslate(turn, -x, -y, 0))
        }
        layer.add(rotation, forKey: "fusion.turn")
    }

    /// 重建前的可见转角。同一轮事件内可能尚未提交，或新图层还没有展示帧，此时沿用记录的起点。
    static func activeTurn(of view: NSView, origin: Double) -> (angle: Double, animation: CAAnimation)? {
        guard let layer = view.layer, let animation = layer.animation(forKey: "fusion.turn") else { return nil }
        let shown = animation.beginTime == 0 ? nil : layer.presentation()?.transform
        return (shown.map { atan2($0.m12, $0.m11) } ?? origin, animation)
    }

    static func appear(_ view: NSView, from opacity: Double = 0.45, offset: CGFloat = 0, delay: TimeInterval = 0) {
        guard view.window != nil, !reduced else { return }
        view.wantsLayer = true
        let layer = view.layer
        let start = layer?.animation(forKey: "fusion.appear") == nil ? opacity :
            Double(layer?.presentation()?.opacity ?? Float(opacity))
        animate(layer, "opacity", from: contrast ? max(0.85, start) : start, to: 1,
                duration: content, key: "appear", delay: delay)
        // offset 只用于不可交互的文字和装饰。整卡、行与控件不能平移出 AppKit 命中区。
        guard abs(offset) > 0.5 else { return }
        let distance = view.superview?.isFlipped == true ? offset : -offset
        animate(view.layer, "transform.translation.y", from: distance, to: 0, duration: move, key: "move", delay: delay)
    }

    static func pulse(_ view: NSView, color: NSColor) {
        guard view.window != nil, !reduced else { return }
        view.wantsLayer = true
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.layer?.removeAnimation(forKey: "fusion.hover")
            animate(view.layer, "backgroundColor", from: color.withAlphaComponent(0.21).cgColor,
                    to: view.layer?.backgroundColor ?? NSColor.clear.cgColor, duration: light, key: "pulse")
        }
    }

    static func tint(_ view: NSView, _ color: NSColor) {
        guard let layer = view.layer else { return }
        let old = layer.backgroundColor
        let new = color.cgColor
        guard old != new else { return }
        let shown = layer.presentation()?.backgroundColor ?? old ?? NSColor.clear.cgColor
        if old != nil { layer.removeAnimation(forKey: "fusion.pulse") }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = new
        CATransaction.commit()
        if old != nil || !(view is NSButton), view.window != nil {
            animate(layer, "backgroundColor", from: shown, to: new, duration: feedback, key: "hover")
        }
    }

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

    static func top(_ view: NSView, in container: NSView) -> CGFloat {
        let rect = view.convert(view.bounds, to: container)
        return container.isFlipped ? rect.minY - container.bounds.minY : container.bounds.maxY - rect.maxY
    }

    static func stop(in view: NSView) {
        if let layer = view.layer {
            for sublayer in layer.sublayers ?? [] where sublayer.name == "fusion.light" || sublayer.name == "fusion.press" {
                sublayer.removeAllAnimations()
                sublayer.removeFromSuperlayer()
            }
            for key in layer.animationKeys() ?? [] where key.hasPrefix("fusion.") || key == "panel.refresh" {
                layer.removeAnimation(forKey: key)
            }
        }
        (view as? PanelMotionParticipant)?.finishMotion()
        view.subviews.forEach { stop(in: $0) }
    }
}

protocol PanelMotionParticipant: AnyObject {
    func finishMotion()
}

/// 仅自绘的月面、刻度和图表光标需要短时逐帧重绘。每次重定向从当前展示值开始，
/// 不捕获视图，不保留完成回调，失去窗口或切换辅助功能时由控制器直接结束。
final class PanelTween {
    private var timer: Timer?
    private(set) var value: Double
    private(set) var target: Double
    var active: Bool { timer != nil }

    init(_ value: Double) { self.value = value; target = value }
    deinit { timer?.invalidate() }

    func finish() {
        timer?.invalidate()
        timer = nil
        value = target
    }

    func run(in view: NSView, from start: Double? = nil, to end: Double, duration: TimeInterval,
             linear: Bool = false) {
        let origin = start ?? value
        target = end
        finish()
        view.needsDisplay = true
        guard origin != end, view.window != nil, !view.isHiddenOrHasHiddenAncestor, !PanelMotion.reduced, duration > 0 else { return }
        value = origin
        let began = CACurrentMediaTime()
        let tick = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self, weak view] timer in
            guard let self, let view, view.window != nil, !view.isHiddenOrHasHiddenAncestor else { timer.invalidate(); self?.finish(); return }
            let t = (CACurrentMediaTime() - began) / duration
            if t >= 1 { self.finish() }
            else { self.value = origin + (end - origin) * (linear ? t : PanelMotion.ease(t)) }
            view.needsDisplay = true
        }
        timer = tick
        RunLoop.main.add(tick, forMode: .common)
    }
}
