import AppKit

/// 月相的明细共用面板底色。外层与原卡片一样参与滚动、排序和焦点恢复，
/// 内容边线与上方 5 小时轨道对齐（16pt + 5pt）。
final class MoonDetailSection: NSView {
    let rule = PanelUI.separator()
    override func draw(_ dirtyRect: NSRect) {
        guard rule.isHidden, !PanelMotion.contrast else { return }
        let ink = MoonDetailSection.ink
        NSGradient(starting: ink.withAlphaComponent(0.065), ending: ink.withAlphaComponent(0))?
            .draw(from: NSPoint(x: 0, y: bounds.maxY), to: NSPoint(x: 0, y: bounds.maxY - 34), options: [])
    }

    init(containing content: NSView, expanded: Bool, followsQuota: Bool = false) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        addSubview(rule)
        rule.isHidden = followsQuota
        addSubview(content)
        NSLayoutConstraint.activate([
            rule.topAnchor.constraint(equalTo: topAnchor),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            content.leadingAnchor.constraint(equalTo: rule.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: rule.trailingAnchor),
            content.topAnchor.constraint(equalTo: followsQuota ? topAnchor : rule.bottomAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: expanded ? -12 : 0)
        ])
    }

    required init?(coder: NSCoder) { nil }

    static let ink = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark ? NSColor(srgbRed: 0.69, green: 0.81, blue: 1, alpha: 1)
                    : NSColor(srgbRed: 0.13, green: 0.25, blue: 0.46, alpha: 1)
    }
}

/// 缩略图仅辅助扫读。精确数字和可访问性描述均保留在同一行。
enum MoonSectionPreview {
    case trend([Double?])
    case cycles([Double?])
    case tools([Double])
    case cache(Double)

    var hasContent: Bool {
        switch self {
        case .trend(let v), .cycles(let v):
            return v.compactMap { $0 }.contains { $0.isFinite && $0 > 0 }
        case .tools(let shares):
            return !shares.isEmpty && shares.allSatisfy { $0.isFinite && $0 >= 0 } && shares.contains { $0 > 0 }
        case .cache(let ratio): return (0...1).contains(ratio)
        }
    }
}

final class MoonSummaryGraphic: NSView {
    let preview: MoonSectionPreview
    init(_ preview: MoonSectionPreview) {
        self.preview = preview
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        setContentCompressionResistancePriority(.init(300), for: .horizontal)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 0).isActive = true
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 44, height: 14) }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width >= 20, preview.hasContent else { return }
        let ink = PanelAccent.codex.color
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let dim = ink.withAlphaComponent(contrast ? 0.55 : 0.30)
        func paint(_ rect: NSRect, _ color: NSColor) {
            guard !rect.isEmpty else { return }
            color.setFill()
            let radius = min(1, rect.width / 2, rect.height / 2)
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        func bars(_ values: [Double?], peak: Double) {
            guard peak > 0, !values.isEmpty else { return }
            let step = bounds.width / CGFloat(values.count)
            for (i, value) in values.enumerated() {
                guard let value, value.isFinite, value >= 0 else { continue }
                let height = max(1, bounds.height * CGFloat(min(value / peak, 1)))
                paint(NSRect(x: step * CGFloat(i), y: 0, width: step * 0.76, height: height),
                      i == values.count - 1 ? ink : dim)
            }
        }
        switch preview {
        case .trend(let values):
            bars(values, peak: values.compactMap { $0 }.filter(\.isFinite).max() ?? 0)
        case .cycles(let values):
            bars(values, peak: 100)
        case .tools(let values):
            let shares = values.filter { $0 > 0 }
            var segments = Array(shares.prefix(3))
            if shares.count > 3 { segments.append(shares.dropFirst(3).reduce(0, +)) }
            let total = segments.reduce(0, +)
            guard total.isFinite, total > 0 else { return }
            let space = bounds.width - CGFloat(segments.count - 1)
            var x: CGFloat = 0
            for (index, value) in segments.enumerated() {
                let width = space * CGFloat(value / total)
                paint(NSRect(x: x, y: bounds.midY - 2.5, width: width, height: 5),
                      ink.withAlphaComponent(1 - CGFloat(index) * (contrast ? 0.18 : 0.25)))
                x += width + 1
            }
        case .cache(let ratio):
            let count = max(1, Int(bounds.width / 2.5))
            let step = bounds.width / CGFloat(count)
            for i in 0..<count {
                let tick = NSRect(x: CGFloat(i) * step, y: bounds.midY - 3.5, width: step * 0.58, height: 7)
                paint(tick, dim)
                let fraction = max(0, min(1, ratio * Double(count) - Double(i)))
                paint(NSRect(x: tick.minX, y: tick.minY, width: tick.width * CGFloat(fraction), height: tick.height), ink)
            }
        }
    }
}
