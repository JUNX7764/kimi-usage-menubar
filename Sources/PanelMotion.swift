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

    /// 切换内容时总错峰有上限，长列表也不会积累等待时间。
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
        // 悬停和按下通过底色透明度区分。挂窗或切换明暗外观只重新解析颜色，直接应用。
        if old?.alpha != new.alpha, old != nil || !(view is NSButton), view.window != nil {
            animate(layer, "backgroundColor", from: shown, to: new, duration: feedback, key: "hover")
        } else {
            // 等透明度的外观校色也要结束旧颜色的展示层插值。
            layer.removeAnimation(forKey: "fusion.hover")
        }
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
