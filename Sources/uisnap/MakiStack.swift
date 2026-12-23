import CoreGraphics

/// Three pieces of maki, one on another, with salmon inside.
struct MakiStack {
    let canvas: IconCanvas
    /// Fewer and thicker details, where thin ones would be a blur.
    let isSmall: Bool
    /// Rice and sesame outside and seaweed around the fish, as in an uramaki.
    let isInsideOut: Bool

    private static let center: CGFloat = 512, height: CGFloat = 152
    private var radiusX: CGFloat { isSmall ? 268 : 250 }
    private var radiusY: CGFloat { isSmall ? 100 : 94 }

    func draw() {
        // From the bottom to the top, so that each piece covers the one below.
        for level in 0..<3 {
            let top = 440 + CGFloat(level) * Self.height
            // The line that separates it from the piece below, of the colour that the outside does not have.
            let seam: CGFloat = level == 0 ? 0 : isSmall ? 34 : isInsideOut ? 18 : 20
            var random = Random(state: UInt64(isInsideOut ? 21 + level * 5 : 11 + level))
            if isInsideOut { drawRiceSide(top: top, seam: seam, &random) } else { drawSeaweedSide(top: top, seam: seam, &random) }
        }
        let top = 440 + 2 * Self.height
        var random = Random(state: 38)
        drawFace(top: top, &random)
        drawFish(top: top + (isSmall ? 12 : 16))
    }

    // MARK: Sides

    private func drawSeaweedSide(top: CGFloat, seam: CGFloat, _ random: inout Random) {
        canvas.fill(drum(top: top), 0x14241B, shadow: (14, 26, 0x1A0A06, 0.42))
        if seam > 0 { canvas.clip(to: drum(top: top - 20, height: Self.height - 20, size: 0.985)) { shade([(0, 0xFFFDF6), (0.6, 0xFFF0D6), (1, 0xD3BA98)]) } }
        canvas.clip(to: drum(top: top, height: Self.height - seam)) {
            shade([(0, 0x22392D), (0.16, 0x44634F), (0.34, 0x2B4738), (0.7, 0x14251C), (1, 0x0A1510)])
            guard !isSmall else { return }
            for _ in 0..<46 {
                let across = random.next() * 2 - 1, length = 18 + random.next() * 46
                let start = CGPoint(x: Self.center + across * radiusX, y: top - Self.height * random.next() - radiusY * (1 - across * across).squareRoot())
                let fiber = CGMutablePath()
                fiber.move(to: start)
                fiber.addLine(to: CGPoint(x: start.x + length, y: start.y - across * length * 0.12))
                canvas.stroke(fiber, random.next() > 0.5 ? 0x7FA08A : 0x04100A, alpha: 0.16, width: 3)
            }
        }
    }

    private func drawRiceSide(top: CGFloat, seam: CGFloat, _ random: inout Random) {
        canvas.fill(drum(top: top), 0x1B2F24, shadow: (14, 26, 0x07041C, 0.5))
        let height = Self.height - seam
        canvas.clip(to: drum(top: top, height: height)) {
            shade([(0, 0xF1E3CD), (0.2, 0xFFFDF7), (0.5, 0xFFF6E8), (0.8, 0xE6D0B4), (1, 0xB99F87)])
            // Around the piece and down its side. What is near the edge is seen from the side, so it is narrower.
            func place(_ random: inout Random) -> (point: CGPoint, width: CGFloat) {
                let angle = (random.next() - 0.5) * .pi * 0.97, depth = random.next()
                return (CGPoint(x: Self.center + sin(angle) * radiusX, y: top - cos(angle) * radiusY - 8 - depth * (height - 16)), max(0.3, cos(angle)))
            }
            if !isSmall { for _ in 0..<120 { let (point, width) = place(&random); drawGrain(at: point, squash: CGSize(width: width, height: 1), &random) } }
            var seeds: [CGPoint] = []
            for _ in 0..<2000 where seeds.count < (isSmall ? 5 : 11) {
                let (point, width) = place(&random)
                guard width > 0.42, seeds.allSatisfy({ hypot($0.x - point.x, $0.y - point.y) > (isSmall ? 90 : 78) }) else { continue }
                drawSeed(at: point, width: width, isDark: seeds.count % 3 != 0, &random)
                seeds.append(point)
            }
            // The side away from the light, over grains and seeds.
            canvas.gradient(in: band, [(0, 0x3A2A50), (0.18, 0x3A2A50), (0.55, 0x3A2A50), (1, 0x3A2A50)], horizontally: true, alphas: [0.10, 0, 0, 0.34])
        }
    }

    // MARK: Top

    private func drawFace(top: CGFloat, _ random: inout Random) {
        if !isInsideOut { canvas.clip(to: disc(top: top)) { shade([(0, 0x3A5747), (0.3, 0x5A7A66), (0.6, 0x36523F), (1, 0x1B2F24)]) } }
        let size: CGFloat = isInsideOut ? 1 : isSmall ? 0.87 : 0.905
        canvas.clip(to: disc(top: top, size: size)) {
            canvas.gradient(in: CGRect(x: 0, y: top - radiusY, width: 1, height: radiusY * 2), [(0, 0xFFF1DA), (0.45, 0xFFFBF2), (1, 0xFFFFFF)])
            guard !isSmall else { return }
            for _ in 0..<(isInsideOut ? 190 : 150) {
                let angle = random.next() * 2 * .pi, distance = 0.4 + 0.6 * random.next()
                drawGrain(at: CGPoint(x: Self.center + cos(angle) * radiusX * distance, y: top + sin(angle) * radiusY * distance), squash: CGSize(width: 1, height: 0.62), &random)
            }
        }
    }

    /// One cylinder of salmon that stands a little above the rice.
    private func drawFish(top: CGFloat) {
        let size: CGFloat = isSmall ? 0.54 : 0.5, rise: CGFloat = isSmall ? 14 : 18
        if isInsideOut {
            // The seaweed touches the salmon inside and the rice outside.
            let wrap: CGFloat = isSmall ? 0.68 : 0.585
            canvas.fill(drum(top: top, height: rise, size: wrap), 0x1B2F24, shadow: (6, 12, 0x3A2A1E, 0.4))
            canvas.clip(to: drum(top: top, height: rise, size: wrap)) { shade([(0, 0x3C5A49), (0.3, 0x2B4738), (1, 0x101E17)], size: wrap) }
            canvas.clip(to: disc(top: top, size: wrap)) { shade([(0, 0x35503F), (0.35, 0x4A6B57), (1, 0x1D3228)], size: wrap) }
        } else {
            canvas.fill(drum(top: top, height: rise, size: size), 0xD94F2B, shadow: (6, 12, 0x7A3A1E, 0.45))
            canvas.clip(to: drum(top: top, height: rise, size: size)) { shade([(0, 0xF07048), (0.3, 0xF58A63), (1, 0xC9441F)], size: size) }
        }
        canvas.clip(to: disc(top: top, size: size)) {
            canvas.gradient(in: CGRect(x: 0, y: top - radiusY * size, width: 1, height: radiusY * size * 2), [(0, 0xFF8258), (1, 0xFF9C74)])
            for line in isSmall ? [-1, 1] : Array(-3...3) {
                let x = Self.center + CGFloat(line) * radiusX * size * (isSmall ? 0.42 : 0.29)
                let fat = CGMutablePath()
                fat.move(to: CGPoint(x: x - 16, y: top - radiusY * size))
                fat.addQuadCurve(to: CGPoint(x: x - 16, y: top + radiusY * size), control: CGPoint(x: x + 34, y: top))
                canvas.stroke(fat, 0xFFDCC8, alpha: 0.95, width: isSmall ? 15 : 9)
            }
        }
    }

    // MARK: Pieces

    private func drawGrain(at point: CGPoint, squash: CGSize, _ random: inout Random) {
        let place = CGAffineTransform(translationX: point.x, y: point.y).scaledBy(x: squash.width, y: squash.height).rotated(by: random.next() * .pi)
        let grain = CGMutablePath()
        grain.addRoundedRect(in: CGRect(x: -15, y: -6.5, width: 30, height: 13), cornerWidth: 6.5, cornerHeight: 6.5, transform: place)
        canvas.fill(grain, random.next() > 0.4 ? 0xFFFFFF : 0xFFF4DF, alpha: 0.95)
        canvas.stroke(grain, 0xD6BA91, alpha: 0.43, width: 2)
    }

    private func drawSeed(at point: CGPoint, width: CGFloat, isDark: Bool, _ random: inout Random) {
        let size: CGFloat = isSmall ? 2.1 : 1.25
        let place = CGAffineTransform(translationX: point.x, y: point.y).scaledBy(x: width * size, y: size).rotated(by: random.next() * .pi)
        let seed = CGMutablePath()
        seed.move(to: CGPoint(x: -11, y: 0), transform: place)
        seed.addCurve(to: CGPoint(x: 10, y: 0), control1: CGPoint(x: -4, y: 9), control2: CGPoint(x: 9, y: 9), transform: place)
        seed.addCurve(to: CGPoint(x: -11, y: 0), control1: CGPoint(x: 9, y: -9), control2: CGPoint(x: -4, y: -9), transform: place)
        canvas.fill(seed, isDark ? 0x2B2330 : 0xE0A24A)
    }

    // MARK: Shapes

    private var band: CGRect { CGRect(x: Self.center - radiusX, y: 0, width: radiusX * 2, height: 1) }

    /// Light from the left.
    private func shade(_ stops: [(CGFloat, UInt32)], size: CGFloat = 1) { canvas.gradient(in: band.insetBy(dx: radiusX * (1 - size), dy: 0), stops, horizontally: true) }

    private func disc(top: CGFloat, size: CGFloat = 1) -> CGPath {
        CGPath(ellipseIn: CGRect(x: Self.center - radiusX * size, y: top - radiusY * size, width: radiusX * size * 2, height: radiusY * size * 2), transform: nil)
    }

    /// The side of a cylinder, without its top.
    private func drum(top: CGFloat, height: CGFloat = MakiStack.height, size: CGFloat = 1) -> CGPath {
        func ellipse(at y: CGFloat) -> CGAffineTransform { CGAffineTransform(a: radiusX * size, b: 0, c: 0, d: radiusY * size, tx: Self.center, ty: y) }
        let side = CGMutablePath()
        side.addArc(center: .zero, radius: 1, startAngle: .pi, endAngle: 2 * .pi, clockwise: false, transform: ellipse(at: top - height))
        side.addArc(center: .zero, radius: 1, startAngle: 0, endAngle: .pi, clockwise: true, transform: ellipse(at: top))
        side.closeSubpath()
        return side
    }

    /// The same numbers every time, so that the icon does not change between builds.
    private struct Random {
        var state: UInt64
        mutating func next() -> CGFloat {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return CGFloat((state >> 33) % 100_000) / 100_000
        }
    }
}
