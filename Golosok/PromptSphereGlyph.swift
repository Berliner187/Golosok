import SwiftUI

/// Изолированный Canvas для диктовки с ИИ и перехода в жидкую каплю.
struct PromptSphereGlyph: View {
    let level: Double
    let processingStart: TimeInterval?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    private struct Particle {
        let x: Double
        let y: Double
        let z: Double
        let angle: Double
    }
    private static let particles: [Particle] = (0..<2600).map { index in
        let y = 1 - 2 * Double(index) / 2600
        let a = Double(index) * 2.399963229728653
        let r = sqrt(max(0, 1 - y * y))
        return Particle(x: r * cos(a), y: y, z: r * sin(a), angle: a)
    }

    private static func smooth(_ x: Double) -> Double {
        let v = min(max(x, 0), 1)
        return v * v * (3 - 2 * v)
    }

    /// Отклик затухающей пружины с нулевой начальной скоростью.
    static func springProgress(_ elapsed: Double) -> Double {
        let t = max(0, elapsed)
        return 1 - exp(-8 * t) * (cos(19 * t) + 8.0 / 19 * sin(19 * t))
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
            Canvas { context, size in
                let now = timeline.date.timeIntervalSinceReferenceDate
                let elapsed = processingStart.map { max(0, now - $0) } ?? 0
                let isProcessing = processingStart != nil
                let t = reduceMotion ? 0 : now
                let merge = isProcessing ? (reduceMotion ? 1 : Self.smooth(elapsed / 0.3)) : 0
                let spring = isProcessing ? (reduceMotion ? 1 : Self.springProgress(elapsed)) : 0
                // Сначала ровный круг, затем вращающиеся волны по одной поверхности.
                let activity = isProcessing && !reduceMotion ? Self.smooth((elapsed - 0.3) / 0.28) : 0
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) * 0.32 * (1 + 0.15 * spring)
                let ink: Color = scheme == .dark ? .white : .black
                let phase = reduceMotion ? 0 : elapsed * 3.5
                let impact = reduceMotion ? 0 : 0.065 * exp(-7 * elapsed) * sin(19 * elapsed) * merge

                func point(_ angle: Double) -> CGPoint {
                    let broad = 0.046 * sin(3 * angle - phase)
                    let slow = 0.021 * sin(2 * angle + phase * 0.72)
                    let fine = 0.01 * sin(5 * angle - phase * 1.18)
                    let r = radius * (1 + activity * (broad + slow + fine))
                    return CGPoint(x: center.x + cos(angle) * r * (1 + impact),
                                   y: center.y + sin(angle) * r * (1 - impact))
                }

                if merge > 0.001 {
                    var outline = Path()
                    for step in 0...144 {
                        let p = point(Double(step) / 144 * 2 * .pi)
                        if step == 0 { outline.move(to: p) } else { outline.addLine(to: p) }
                    }
                    outline.closeSubpath()
                    var glass = context
                    glass.opacity = merge
                    glass.fill(outline, with: .radialGradient(
                        Gradient(stops: [
                            .init(color: ink.opacity(reduceTransparency ? 0.2 : 0.17), location: 0),
                            .init(color: ink.opacity(0.035), location: 0.5),
                            .init(color: ink.opacity(0.015), location: 0.82),
                            .init(color: ink.opacity(0.14), location: 1)
                        ]), center: CGPoint(x: center.x - radius * 0.25, y: center.y - radius * 0.3),
                        startRadius: 0, endRadius: radius * 1.4))
                    if !reduceTransparency {
                        glass.drawLayer { glow in
                            glow.addFilter(.blur(radius: 1.2))
                            glow.stroke(outline, with: .color(ink.opacity(0.12)), lineWidth: 1.4)
                        }
                    }
                    glass.stroke(outline, with: .color(ink.opacity(reduceTransparency ? 0.7 : 0.27)), lineWidth: 0.7)
                    let lightAngle = -2.2 + activity * phase * 0.65
                    for step in 0..<144 {
                        let a = Double(step) / 144 * 2 * .pi
                        let bright = pow(max(0, cos(a - lightAngle)), 10)
                        let reflected = pow(max(0, cos(a - lightAngle - .pi)), 18) * 0.42
                        var edge = Path()
                        edge.move(to: point(a))
                        edge.addLine(to: point(a + 2 * .pi / 144))
                        glass.stroke(edge, with: .color(ink.opacity(min(1, 0.15 + bright * 0.8 + reflected))),
                                     style: StrokeStyle(lineWidth: 0.9, lineCap: .round))
                    }
                    if !reduceTransparency {
                        var sheen = glass
                        sheen.clip(to: outline)
                        sheen.addFilter(.blur(radius: 1.5))
                        let reflection = CGRect(x: center.x - radius * 0.55, y: center.y - radius * 0.75,
                                                width: radius * 0.56, height: radius * 0.15)
                        sheen.fill(Path(ellipseIn: reflection), with: .color(ink.opacity(0.28)))
                    }
                }

                let particleOpacity = 1 - Self.smooth((merge - 0.15) / 0.85)
                if particleOpacity > 0.001 {
                    let rotation = t * 0.38
                    let cosR = cos(rotation), sinR = sin(rotation)
                    let voice = reduceMotion ? 0 : min(max(level, 0), 1)
                    for p in Self.particles {
                        let wave = (1 - merge) * (0.04 + voice * 0.07) * sin(p.angle * 3 + p.y * 8 - t * 1.8) * sin(p.y * 7 + t * 0.9)
                        let x = p.x * cosR + p.z * sinR
                        let z = -p.x * sinR + p.z * cosR
                        let y = p.y * cos(0.3) - z * sin(0.3)
                        let depth = (p.y * sin(0.3) + z * cos(0.3) + 1) / 2
                        let rim = pow(max(0, 1 - abs(depth * 2 - 1)), 2)
                        let d = 0.28 + depth * 0.3
                        let rect = CGRect(x: center.x + x * radius * (1 + wave) - d / 2,
                                          y: center.y + y * radius * (1 + wave) - d / 2, width: d, height: d)
                        context.fill(Path(ellipseIn: rect), with: .color(ink.opacity((0.12 + depth * 0.3 + rim * 0.47) * particleOpacity)))
                    }
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
