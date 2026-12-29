import AppKit

/// 月球是 5 小时读数的辅助表达。无有效数据时不画球体，避免把未知画成用尽。
/// 键盘、辅助功能和指针始终交给实际的额度行。
final class MoonPhaseView: NSView, PanelMotionParticipant {
    private let phase: PanelTween
    private let glint = PanelTween(1)
    private var fadingRatio: Double?
    var shownRatio: Double? { remainingRatio == nil ? nil : phase.value }

    func transition(from old: Double, change: UsagePanelModel.Quota.Change) {
        if change == .interpolate, let remainingRatio {
            phase.run(in: self, from: old, to: remainingRatio, duration: PanelMotion.move)
            illuminate()
        } else if change == .expired && remainingRatio == nil && !increasedContrast {
            fadingRatio = old
            glint.run(in: self, from: 0, to: 1, duration: PanelMotion.content)
        }
    }

    private var entering = false
    // 入场才从远处推进。悬停和手动更新只重新照亮月缘，不把已经停稳的星点拉回起点。
    func illuminate(opening: Bool = false) {
        guard remainingRatio != nil, !increasedContrast, !glint.active else { return }
        entering = opening
        glint.run(in: self, from: 0, to: 1, duration: PanelMotion.light, linear: true)
    }

    struct Lighting {
        let phase: Double
        let orbit: Double
        var goldAngle: Double { 4.155 - 0.76 * (1 - orbit) }
        var silverAngle: Double { 5.07 - 0.48 * (1 - orbit) }
        var glow: Double { sin(.pi * max(0, min(1, (phase - 0.13) / 0.87))) }
        var rim: Double { sin(.pi * min(1, phase / 0.78)) }
    }

    var lighting: Lighting {
        let t = glint.active && remainingRatio != nil ? glint.value : 1
        let travel = min(1, t / 0.9)
        return Lighting(phase: t, orbit: entering ? travel * travel * (3 - 2 * travel) : 1)
    }

    func finishMotion() {
        phase.finish()
        glint.finish()
        fadingRatio = nil
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { finishMotion() }
    }

    private let remainingRatio: Double?
    var increasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
        didSet { if oldValue != increasedContrast { needsDisplay = true } }
    }

    init(remainingRatio: Double?) {
        self.remainingRatio = remainingRatio.flatMap { (0...1).contains($0) ? $0 : nil }
        phase = PanelTween(self.remainingRatio ?? 0)
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, !bounds.isEmpty else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: bounds)
        // 以月心为原点，向左给读数留白，向下给主刻度留出空间。
        ctx.translateBy(x: bounds.width * 0.53, y: bounds.height - 56)
        let scale = min(bounds.width / 170, bounds.height / 130, 1)
        ctx.scaleBy(x: scale, y: scale)
        let ratio = shownRatio ?? (glint.active ? fadingRatio : nil)
        let light = lighting
        if !increasedContrast { Self.drawSky(ctx, ratio: shownRatio, light: light) }
        guard let ratio, let image = Self.moon(for: ratio) else { return }
        if remainingRatio == nil { ctx.setAlpha(1 - glint.value) }
        ctx.rotate(by: -16 * .pi / 180)
        let disc = CGRect(x: -49, y: -49, width: 98, height: 98)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: disc)
        // 掠光沿真实受光侧的外缘向上走，内侧光带沿明暗分界亮起。月球半径和明暗分界保持原值。
        if !increasedContrast, ratio > 0, light.rim > 0.001 {
            ctx.saveGState()
            let angle = -1.26 + 2.52 * min(1, light.phase / 0.78)
            let limit = acos(1 - 2 * ratio)
            let arc = min(0.54, limit * 0.45)
            for (radius, width, alpha, span) in [(49.7, 2.6, 0.32, arc * 1.5), (49.3, 1.1, 0.96, arc)] {
                ctx.setLineCap(.round)
                ctx.setStrokeColor(Self.silver(light.rim * alpha))
                ctx.setLineWidth(width)
                ctx.setShadow(offset: .zero, blur: 5, color: Self.silver(light.rim))
                ctx.addArc(center: .zero, radius: radius, startAngle: angle - span, endAngle: angle + span, clockwise: false)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }
        // 月面光照与高光使用同一正交投影。明暗交界从右缘经直径移向左缘。
        if !increasedContrast, ratio > 0, ratio < 1 {
            ctx.saveGState()
            ctx.addEllipse(in: disc)
            ctx.clip()
            let edge = 1 - 2 * ratio
            for step in 0...64 {
                let a = Double(step) * .pi / 64
                let point = CGPoint(x: 49 * edge * sin(a), y: 49 * cos(a))
                if step == 0 { ctx.move(to: point) } else { ctx.addLine(to: point) }
            }
            ctx.setLineWidth(0.65)
            ctx.setStrokeColor(Self.silver(0.22 + 0.48 * light.glow))
            ctx.setShadow(offset: CGSize(width: 1, height: 0), blur: 4, color: Self.silver(0.65))
            ctx.strokePath()
            ctx.restoreGState()
        }
        if increasedContrast {
            ctx.setStrokeColor(Self.silver(0.8))
            ctx.setLineWidth(1)
            ctx.strokeEllipse(in: disc)
        }
    }

    private static func silver(_ alpha: CGFloat) -> CGColor {
        CGColor(red: 0.77, green: 0.88, blue: 1, alpha: alpha)
    }

    private static func drawSky(_ ctx: CGContext, ratio: Double?, light: Lighting) {
        let pulse = (ratio ?? 0) > 0 ? light.glow : 0
        let drift = 1 - light.orbit
        // 顶端不越过固定页眉，左下的金色伴星与匀速标记呼应。
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        // 月晕与轨道共用边缘渐隐，避免在固定页眉下方裁出一条亮边。
        if let ratio, let glow = CGGradient(colorsSpace: nil,
            colors: [silver(0.05 + ratio * 0.20 + pulse * 0.30), silver(0.04 + ratio * 0.045), silver(0)] as CFArray,
            locations: [0, 0.38, 1]) {
            // 月下反光随亮面面积变化，最亮处跟随朝右受光的月牙。
            ctx.saveGState()
            ctx.translateBy(x: (1 - ratio) * 20, y: -55)
            ctx.scaleBy(x: 1, y: 0.10)
            ctx.setAlpha(0.22 + ratio * 0.65 + pulse * 0.30)
            if let pool = CGGradient(colorsSpace: nil, colors: [silver(0.94), silver(0.37), silver(0)] as CFArray,
                                     locations: [0, 0.28, 1]) {
                ctx.drawRadialGradient(pool, startCenter: .zero, startRadius: 0,
                                       endCenter: .zero, endRadius: 56, options: [])
            }
            ctx.restoreGState()
            let center = CGPoint(x: 5 * drift, y: -3 * drift)
            ctx.drawRadialGradient(glow, startCenter: center, startRadius: 48,
                                   endCenter: center, endRadius: 75 + pulse * 9, options: [.drawsBeforeStartLocation])
        }
        ctx.saveGState()
        ctx.rotate(by: 31 * .pi / 180)
        for (rx, ry, opacity) in [(101.0, 47.0, 0.26), (119.0, 57.0, 0.18)] {
            ctx.setStrokeColor(silver(opacity))
            ctx.setLineWidth(0.7)
            ctx.strokeEllipse(in: CGRect(x: -rx, y: -ry, width: 2 * rx, height: 2 * ry))
        }
        // 两颗伴星沿原有椭圆单向推进，到站前缩短尾迹，末段只余月晕消散。
        ctx.saveGState()
        let angle = light.goldAngle
        let point = CGPoint(x: 101 * cos(angle), y: 47 * sin(angle))
        let tail = sin(.pi * light.orbit)
        if tail > 0.001, ratio != nil {
            for i in 1...12 {
                let a = angle - Double(i) * 0.025 * tail
                let alpha = pulse * (1 - CGFloat(i) / 13)
                ctx.setFillColor(MoonPalette.gold.withAlphaComponent(alpha).cgColor)
                ctx.fillEllipse(in: CGRect(x: 101 * cos(a) - 1, y: 47 * sin(a) - 1, width: 2, height: 2))
            }
            ctx.setShadow(offset: .zero, blur: 7, color: MoonPalette.gold.cgColor)
        }
        ctx.translateBy(x: point.x, y: point.y)
        ctx.setFillColor(MoonPalette.gold.cgColor)
        ctx.fillEllipse(in: CGRect(x: -2.2, y: -2.2, width: 4.4, height: 4.4))
        ctx.setStrokeColor(MoonPalette.gold.withAlphaComponent(0.46 + 0.45 * pulse).cgColor)
        ctx.strokeEllipse(in: CGRect(x: -4.7, y: -4.7, width: 9.4, height: 9.4))
        ctx.restoreGState()
        ctx.setFillColor(silver(0.94))
        ctx.fillEllipse(in: CGRect(x: 86, y: 22, width: 3, height: 3))
        let silverPoint = CGPoint(x: 119 * cos(light.silverAngle), y: 57 * sin(light.silverAngle))
        ctx.fillEllipse(in: CGRect(x: silverPoint.x - 1.2, y: silverPoint.y - 1.2, width: 2.4, height: 2.4))
        // 上半弧的短刻线。
        ctx.setStrokeColor(silver(0.52))
        ctx.setLineWidth(1.2)
        ctx.setLineDash(phase: 0, lengths: [0.8, 5.2])
        ctx.move(to: CGPoint(x: -108, y: 32))
        ctx.addCurve(to: CGPoint(x: 47, y: 58), control1: CGPoint(x: -78, y: 63),
                     control2: CGPoint(x: -14, y: 68))
        ctx.strokePath()
        ctx.restoreGState()
        ctx.setFillColor(silver(0.8))
        let stars: [(CGFloat, CGFloat, CGFloat)] = [
            (-63, -11, 0.8), (-69, 22, 0.7), (-85, -27, 0.7), (69, 32, 0.87),
            (74, 2, 0.58), (44, 52, 0.72), (53, 18, 1.1), (40, -41, 0.9),
            (54, -48, 0.62), (-82, 42, 0.55), (-31, -63, 0.75), (64, -37, 0.85)
        ]
        for (x, y, r) in stars {
            let shift = (r > 0.8 ? 5.5 : 2.0) * drift
            ctx.fillEllipse(in: CGRect(x: x - r - shift, y: y - r + shift * 0.5, width: 2 * r, height: 2 * r))
        }
        ctx.saveGState()
        ctx.translateBy(x: -9 * drift, y: 4 * drift)
        for (x, y, size) in [(-57.0, 46.0, 4.5), (61.0, -21.0, 3.0)] {
            for i in 0..<8 {
                let a = CGFloat(i) * .pi / 4
                let r = i.isMultiple(of: 2) ? size : size * 0.29
                let p = CGPoint(x: x + cos(a) * r, y: y + sin(a) * r)
                if i == 0 { ctx.move(to: p) } else { ctx.addLine(to: p) }
            }
            ctx.fillPath()
        }
        ctx.restoreGState()
        // 轨迹靠近页眉和主标尺时渐隐；只遮罩轨道，不改变月面与背景。
        if let mask = CGGradient(colorsSpace: nil, colors: [silver(0), silver(1), silver(1), silver(0)] as CFArray,
                                 locations: [0, 0.09, 0.84, 1]) {
            ctx.setBlendMode(.destinationIn)
            ctx.drawLinearGradient(mask, start: CGPoint(x: 0, y: -71), end: CGPoint(x: 0, y: 56),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            // 窄面板显示 100% 或 <20% 时，左侧弧线不能穿过数字。
            if let leftEdge = CGGradient(colorsSpace: nil, colors: [silver(0), silver(1)] as CFArray,
                                         locations: [0, 1]) {
                ctx.drawLinearGradient(leftEdge, start: CGPoint(x: -83, y: 0), end: CGPoint(x: -59, y: 0),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
        }
        ctx.endTransparencyLayer()
    }

    // 固定月面只生成一次。每次换额度只重算光照，仅保留最近一张位图。
    private static let resolution = 256
    private static let terrain = lunarSurface()
    private static var cached: (ratio: Double, image: CGImage)?

    private static func moon(for ratio: Double) -> CGImage? {
        if let cached, cached.ratio == ratio { return cached.image }
        let side = resolution
        // 正交投影下亮面面积占比为 (1 + cos θ) / 2；朝右受光，沿球面弯曲。
        let front = Float(2 * ratio - 1)
        let right = sqrt(max(0, 1 - front * front))
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for (index, spot) in terrain.enumerated() where spot.alpha > 0 {
            let light = pow(max(0, spot.x * right + spot.z * front), 0.31) * spot.shade
            let base = spot.rock * 19
            let i = index * 4
            pixels[i] = UInt8(min(255, 25 + base + spot.rim * 132 + light * 242) * spot.alpha)
            pixels[i + 1] = UInt8(min(255, 38 + base + spot.rim * 148 + light * 237) * spot.alpha)
            pixels[i + 2] = UInt8(min(255, 62 + spot.rock * 25 + spot.rim * 173 + light * 217) * spot.alpha)
            pixels[i + 3] = UInt8(255 * spot.alpha)
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        cached = (ratio, image)
        return image
    }

    private struct Spot {
        var x: Float = 0, z: Float = 0, rock: Float = 0, shade: Float = 0, rim: Float = 0, alpha: Float = 0
    }

    private static func lunarSurface() -> [Spot] {
        // 确定性的多尺度噪声，避免刷新或切换账号后月海与陨石坑跳动。
        var seed: UInt32 = 263
        func random() -> Double {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Double(seed) / 4_294_967_296
        }
        let lut = (0..<65_536).map { _ in random() }
        func noise(_ x: Double, _ y: Double) -> Double {
            let i = Int(x), j = Int(y)
            let u = x - Double(i), v = y - Double(j)
            let fx = u * u * (3 - 2 * u), fy = v * v * (3 - 2 * v)
            let k = i + j * 256
            let top = lut[k & 65535] * (1 - fx) + lut[(k + 1) & 65535] * fx
            let bottom = lut[(k + 256) & 65535] * (1 - fx) + lut[(k + 257) & 65535] * fx
            return top * (1 - fy) + bottom * fy
        }
        let side = resolution, radius = Double(side) / 2
        var pits = [Double](repeating: 0, count: side * side)
        func crater(_ x: Double, _ y: Double, _ r: Double, _ depth: Double) {
            for j in max(0, Int(y - 1.4 * r))..<min(side, Int(y + 1.4 * r) + 1) {
                for i in max(0, Int(x - 1.4 * r))..<min(side, Int(x + 1.4 * r) + 1) {
                    let dx = (Double(i) - x) / r, dy = (Double(j) - y) / r
                    let d = sqrt(dx * dx + dy * dy)
                    let edge = max(0, 1 - 3.3 * abs(d - 0.95)) * (0.54 + 0.47 * dx)
                    pits[j * side + i] += depth * (d < 0.84 ? -0.25 - dx * 0.62 : edge)
                }
            }
        }
        let size = Double(side)
        for _ in 0..<670 {
            crater(random() * size, random() * size, 0.5 + pow(random(), 7) * 6.5, 0.05 + random() * 0.22)
        }
        for (x, y, r) in [(0.75, 0.32, 0.065), (0.52, 0.81, 0.047), (0.37, 0.37, 0.088),
                          (0.62, 0.26, 0.054), (0.85, 0.49, 0.044)] {
            crater(x * size, y * size, r * size, 0.16)
        }
        var result = [Spot](repeating: Spot(), count: side * side)
        for i in result.indices {
            let u = (Double(i % side) + 0.5) / radius - 1
            let v = (Double(i / side) + 0.5) / radius - 1
            let height = 1 - u * u - v * v
            guard height > 0 else { continue }
            let z = sqrt(height)
            let x = 20 + u * (1.5 - 0.5 * z), y = 19 + v * (1.5 - 0.5 * z)
            let low = noise(4*x, 4*y) * 0.37 + noise(10*x, 10*y) * 0.26
            let high = noise(22*x, 22*y) * 0.18 + noise(53*x, 53*y) * 0.12 + noise(99*x, 99*y) * 0.07
            let rock = max(0, low + high + pits[i] + (random() - 0.5) * 0.11)
            let seas = min(1, max(0, (0.425 - low - high) * 6))
            let shade = (0.95 + 0.53 * (rock - 0.5) - 0.25 * seas) * (0.97 - 0.13 * v)
            result[i] = Spot(x: Float(u), z: Float(z), rock: Float(rock), shade: Float(shade),
                             rim: Float(pow(1 - z, 3) * 0.28), alpha: Float(min(1, height * radius)))
        }
        return result
    }
}
