import SwiftUI

// MARK: - Модель

/// Слово живой расшифровки. `id` — позиция в тексте: слово, которое из черновика стало
/// зафиксированным, сохраняет id и не анимируется заново — меняется только яркость.
struct LiveWord: Equatable {
    let id: Int
    var text: String
    var isFinal: Bool
    /// Время появления (секунды от reference date). Может быть в будущем: так слова пачки выходят по очереди.
    let appearAt: Double
    /// Время фиксации (секунды от reference date).
    var commitAt: Double
}

enum LiveStage: Equatable {
    case off          // живого текста нет
    case active       // идёт запись / расшифровка, слова приходят
    case collapsing   // итог получен: слова втягиваются в каплю
}

// MARK: - Вью

/// Одна строка «титров»: последнее слово всегда у правого края, предыдущие уходят влево и гаснут.
struct LiveTranscriptView: View {
    let words: [LiveWord]
    let revision: Int
    let collapseAt: Double?
    let ink: Color
    let calm: Bool

    @State private var driver = TickerDriver()

    /// Запас слева: при схлопывании слова летят к сфере, она левее текста.
    private static let extraLeft: CGFloat = 96

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { context, size in
                driver.draw(&context, size: size,
                            now: timeline.date.timeIntervalSinceReferenceDate,
                            words: words, revision: revision,
                            collapseAt: collapseAt, ink: ink, calm: calm)
            }
        }
        .frame(width: OverlayMetrics.liveTextWidth + Self.extraLeft, height: OverlayMetrics.liveTextHeight)
        // Видимая область — правые liveTextWidth; запас слева выходит за раскладку и не двигает соседей.
        .frame(width: OverlayMetrics.liveTextWidth, height: OverlayMetrics.liveTextHeight, alignment: .trailing)
    }
}

// MARK: - Драйвер

private final class TickerDriver {
    private static let gap: CGFloat = 4.5
    private static let font = Font.system(size: 15, weight: .medium, design: .rounded)

    private var widthCache: [String: CGFloat] = [:]
    /// prefix[i] — начало слова i на бесконечной ленте; prefix[n] — длина ленты вместе с пробелом после последнего.
    private var prefix: [CGFloat] = [0]
    private var builtRevision = -1
    /// Сколько слов уже «вышло» (appearAt <= now): остальные ждут своей очереди.
    private var visible = 0
    /// Смещение вправо, которое гасит скачок ленты при добавлении слова; затухает к нулю.
    private var slide: CGFloat = 0
    private var lastTape: CGFloat = 0
    private var lastNow = 0.0
    private var primed = false

    private func clamp01(_ x: Double) -> Double { min(max(x, 0), 1) }
    private func easeOut(_ x: Double) -> Double { 1 - pow(1 - x, 3) }
    private func easeInOutCubic(_ x: Double) -> Double {
        x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }
    private func smoothstep(_ x: Double) -> Double { x * x * (3 - 2 * x) }
    private func easeOutBack(_ x: Double) -> Double {
        let c1 = 1.25, c3 = c1 + 1
        return 1 + c3 * pow(x - 1, 3) + c1 * pow(x - 1, 2)
    }

    private func measure(_ text: String, in ctx: GraphicsContext) -> CGFloat {
        if let cached = widthCache[text] { return cached }
        let resolved = ctx.resolve(Text(text).font(Self.font))
        let width = ceil(resolved.measure(in: CGSize(width: 10_000, height: 100)).width)
        if widthCache.count > 800 { widthCache.removeAll() }
        widthCache[text] = width
        return width
    }

    func draw(_ ctx: inout GraphicsContext, size: CGSize, now: Double,
              words: [LiveWord], revision: Int, collapseAt: Double?, ink: Color, calm: Bool) {
        let textWidth = OverlayMetrics.liveTextWidth
        let lineHeight = OverlayMetrics.liveTextHeight
        let left = size.width - textWidth            // начало видимой области в координатах холста
        let midY = lineHeight / 2

        // Раскладка пересобирается при любом изменении слов (ширины берутся из кэша — это дёшево).
        if revision != builtRevision {
            builtRevision = revision
            visible = 0
            prefix = [0]
        }
        while visible < words.count && words[visible].appearAt <= now { visible += 1 }
        while prefix.count - 1 < visible {
            let i = prefix.count - 1
            prefix.append(prefix[i] + measure(words[i].text, in: ctx) + Self.gap)
        }
        if prefix.count - 1 > visible { prefix.removeLast(prefix.count - 1 - visible) }

        // Лента выросла (или перестроилась) — слова не должны прыгать, а плавно доезжать.
        let tape = prefix[visible]
        let dt = min(max(now - lastNow, 0), 0.1)
        lastNow = now
        if !primed { lastTape = tape; primed = true }
        if calm {
            slide = 0
        } else {
            slide += tape - lastTape
            slide = min(max(slide, -textWidth), textWidth)
            slide *= CGFloat(exp(-7.0 * dt))
        }
        lastTape = tape
        guard visible > 0 else { return }

        let sink = CGPoint(x: left + OverlayMetrics.liveSinkX, y: midY + OverlayMetrics.liveSinkDY)

        for i in stride(from: visible - 1, through: 0, by: -1) {
            let w = prefix[i + 1] - prefix[i] - Self.gap
            // Правый край последнего слова — ровно по правому краю области.
            let x = left + (textWidth + Self.gap) - (tape - prefix[i]) + slide
            if x + w < 0 { break }                    // дальше только то, что давно ушло влево

            let word = words[i]
            let centerX = x + w / 2

            // Появление.
            let u = clamp01((now - word.appearAt) / 0.5)
            var alpha = easeOut(clamp01(u / 0.6))
            let blur: CGFloat = calm ? 0 : CGFloat((1 - easeOut(u)) * 6)
            let lift: CGFloat = calm ? 0 : CGFloat((1 - easeOutBack(u)) * 6)
            var scale: CGFloat = calm ? 1 : CGFloat(0.9 + 0.1 * easeOutBack(u))

            // Черновик приглушён, при фиксации «затвердевает».
            let solid = word.isFinal ? easeOut(clamp01((now - word.commitAt) / 0.4)) : 0
            alpha *= 0.55 + 0.45 * solid

            // Затухание у левого края области.
            let edge = clamp01(Double((centerX - left + 6) / 64))
            var fade = CGFloat(edge * edge * (3 - 2 * edge))

            // Схлопывание: лента втягивается в каплю по порядку — левые слова первыми, с равным
            // интервалом. Слова остаются чёткими (без блюра) и гаснут только у самой капли.
            var shiftX: CGFloat = 0
            var shiftY: CGFloat = 0
            if let started = collapseAt {
                let order = clamp01(Double((centerX - left) / textWidth))   // 0 — слева, 1 — справа
                let p = clamp01((now - started - order * 0.30) / 0.38)
                if p > 0 {
                    fade += (1 - fade) * CGFloat(min(p * 4, 1))   // левый край не гасит слова на пути к капле
                    let fadeOut = smoothstep(clamp01((p - 0.55) / 0.40))
                    if calm {
                        alpha *= 1 - clamp01(p)
                    } else {
                        let k = CGFloat(easeInOutCubic(p))
                        shiftX = (sink.x - centerX) * k
                        shiftY = (sink.y - midY) * k
                        scale *= 1 - 0.45 * k
                        alpha *= 1 - fadeOut
                    }
                }
            }
            alpha *= Double(fade)
            if alpha < 0.01 { continue }

            var c = ctx
            c.opacity = alpha
            if blur > 0.4 { c.addFilter(.blur(radius: blur)) }
            c.translateBy(x: centerX + shiftX, y: midY + lift + shiftY)
            c.scaleBy(x: scale, y: scale)
            let resolved = c.resolve(Text(word.text).font(Self.font).foregroundStyle(ink))
            c.draw(resolved, at: .zero, anchor: .center)
        }
    }
}
