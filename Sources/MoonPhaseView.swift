import AppKit

/// 月球是 5 小时读数的辅助表达。无有效数据时不画球体，避免把未知画成用尽。
/// 没有定时器或动画，键盘、辅助功能和指针始终交给实际的额度行。
final class MoonPhaseView: NSView {
    private let remainingRatio: Double?
    var increasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
        didSet { if oldValue != increasedContrast { needsDisplay = true } }
    }

    init(remainingRatio: Double?) {
        self.remainingRatio = remainingRatio.flatMap { (0...1).contains($0) ? $0 : nil }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, !bounds.isEmpty else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: bounds.midX, y: bounds.midY)
        let scale = min(bounds.width / 156, bounds.height / 118, 1)
        ctx.scaleBy(x: scale, y: scale)
        if !increasedContrast { Self.drawSky(ctx) }
        guard let ratio = remainingRatio, let image = Self.moon(for: ratio) else { return }
        ctx.rotate(by: -17 * .pi / 180)
        let disc = CGRect(x: -45, y: -45, width: 90, height: 90)
        if !increasedContrast {
            ctx.setShadow(offset: .zero, blur: 22, color: Self.silver(0.25))
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: disc)
        if increasedContrast {
            ctx.setStrokeColor(Self.silver(0.8))
            ctx.setLineWidth(1)
            ctx.strokeEllipse(in: disc)
        }
    }

    private static func silver(_ alpha: CGFloat) -> CGColor {
        CGColor(red: 0.77, green: 0.88, blue: 1, alpha: alpha)
    }

    private static func drawSky(_ ctx: CGContext) {
        // 轨道向四周渐隐，与相邻的时间、刻度和页头留出间隙。
        for (rx, ry, opacity) in [(103.0, 49.0, 0.30), (128.0, 59.0, 0.16)] {
            let colors = [silver(opacity), silver(0)]
            guard let fade = CGGradient(colorsSpace: nil, colors: colors as CFArray,
                                        locations: [0.75, 1]) else { continue }
            ctx.saveGState()
            ctx.rotate(by: 33 * .pi / 180)
            ctx.addEllipse(in: CGRect(x: -rx, y: -ry, width: 2 * rx, height: 2 * ry))
            ctx.setLineWidth(0.65)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            ctx.rotate(by: -33 * .pi / 180)
            ctx.scaleBy(x: 78, y: 59)
            ctx.drawRadialGradient(fade, startCenter: .zero, startRadius: 0,
                                   endCenter: .zero, endRadius: 1, options: [.drawsBeforeStartLocation])
            ctx.restoreGState()
        }
        let stars = [(-72.0, 6.0, 0.65), (-47, 51, 0.55), (-43, -33, 0.75), (-14, -52, 0.55),
                     (62, -30, 1.0), (72, 5, 0.7), (53, 42, 0.75), (69, -48, 0.6), (49, -25, 1.5)]
        for (x, y, r) in stars {
            ctx.setFillColor(silver(min(1, r)))
            ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
        }
        ctx.saveGState()
        ctx.translateBy(x: -59, y: 28)
        ctx.setFillColor(silver(0.96))
        for i in 0..<8 {
            let a = CGFloat(i) * .pi / 4
            let r: CGFloat = i.isMultiple(of: 2) ? 4 : 1.25
            let p = CGPoint(x: cos(a) * r, y: sin(a) * r)
            if i == 0 { ctx.move(to: p) } else { ctx.addLine(to: p) }
        }
        ctx.fillPath()
        ctx.restoreGState()
    }

    // 固定月面只生成一次。每次换额度只重算光照，仅保留最近一张位图。
    private static let resolution = 224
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
            pixels[i] = UInt8(min(255, 19 + base + spot.rim * 132 + light * 228) * spot.alpha)
            pixels[i + 1] = UInt8(min(255, 35 + base + spot.rim * 148 + light * 221) * spot.alpha)
            pixels[i + 2] = UInt8(min(255, 65 + spot.rock * 25 + spot.rim * 173 + light * 196) * spot.alpha)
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
