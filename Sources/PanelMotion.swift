import AppKit

/// 动画只改变展示层。尺寸、可读值、命中区域和键盘焦点始终使用新的最终状态。
enum PanelMotion {
    static let feedback = 0.12
    static let content = 0.18
    static let move = 0.24
    static let light = 0.48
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
                        duration: TimeInterval, key: String) {
        guard let layer, !reduced else { return }
        let animation = CABasicAnimation(keyPath: path)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.21, 0.78, 0.26, 1)
        layer.add(animation, forKey: "fusion." + key)
    }

    static func appear(_ view: NSView, from opacity: Double = 0.45, offset: CGFloat = 0) {
        guard view.window != nil, !reduced else { return }
        view.wantsLayer = true
        animate(view.layer, "opacity", from: opacity, to: 1, duration: content, key: "appear")
        translate(view, fromTop: offset)
    }

    /// 上沿坐标采用从上向下为正。只让图层让位，不改变 AppKit 的布局和滚动范围。
    static func translate(_ view: NSView, fromTop delta: CGFloat) {
        guard abs(delta) > 0.5, view.window != nil, !reduced else { return }
        view.wantsLayer = true
        let distance = view.superview?.isFlipped == true ? delta : -delta
        animate(view.layer, "transform.translation.y", from: distance, to: 0, duration: move, key: "move")
    }

    static func pulse(_ view: NSView, color: NSColor) {
        guard view.window != nil, !reduced else { return }
        view.wantsLayer = true
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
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
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = new
        CATransaction.commit()
        if view.window != nil {
            animate(layer, "backgroundColor", from: shown, to: new, duration: feedback, key: "hover")
        }
    }

    static func top(_ view: NSView, in container: NSView) -> CGFloat {
        let rect = view.convert(view.bounds, to: container)
        return container.isFlipped ? rect.minY - container.bounds.minY : container.bounds.maxY - rect.maxY
    }

    static func stop(in view: NSView) {
        if let layer = view.layer {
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

    func run(in view: NSView, from start: Double? = nil, to end: Double, duration: TimeInterval) {
        let origin = start ?? value
        target = end
        finish()
        view.needsDisplay = true
        guard origin != end, view.window != nil, !PanelMotion.reduced, duration > 0 else { return }
        value = origin
        let began = CACurrentMediaTime()
        let tick = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self, weak view] timer in
            guard let self, let view, view.window != nil else { timer.invalidate(); self?.finish(); return }
            let t = (CACurrentMediaTime() - began) / duration
            if t >= 1 { self.finish() }
            else { self.value = origin + (end - origin) * PanelMotion.ease(t) }
            view.needsDisplay = true
        }
        timer = tick
        RunLoop.main.add(tick, forMode: .common)
    }
}
