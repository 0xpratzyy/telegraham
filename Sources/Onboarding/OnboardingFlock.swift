//
//  OnboardingFlock.swift
//  Pidgy
//
//  The film's opening beat: a flock sweeps in and settles into the
//  wordmark, the type inks in under it, and Pidgy lands on the stem of the
//  dotless i — the bird is the dot. The wordmark is set from Fraunces'
//  own outlines so the tittle point is exact.
//

import AppKit
import CoreText
import SwiftUI

// MARK: - Wordmark geometry

@MainActor
enum Wordmark {
    struct Geometry {
        let path: Path
        let bounds: CGRect
        /// Where Pidgy's feet go: just above the stem of the "ı".
        let tittle: CGPoint
        /// Points on the letterforms for the flock to settle on.
        let targets: [CGPoint]
    }

    static let text = "Pıdgy"
    private static var cache: [String: Geometry] = [:]

    static func size(for stage: CGSize) -> CGFloat { min(132, stage.width * 0.12) }

    static func geometry(size: CGFloat, centerX: CGFloat, baseline: CGFloat) -> Geometry {
        let key = "\(size)-\(centerX)-\(baseline)"
        if let cached = cache[key] { return cached }
        let font = VoiceType.nsFont(size, weight: 500)
        let attributed = NSAttributedString(string: text, attributes: [.font: font, .kern: -0.025 * size])
        let line = CTLineCreateWithAttributedString(attributed)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let originX = centerX - width / 2

        var path = Path()
        var tittle = CGPoint(x: centerX, y: baseline - size * 0.62)
        let runs = (CTLineGetGlyphRuns(line) as? [CTRun]) ?? []
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            let range = CFRange(location: 0, length: count)
            CTRunGetGlyphs(run, range, &glyphs)
            CTRunGetPositions(run, range, &positions)
            CTRunGetStringIndices(run, range, &indices)
            // Fraunces covers every letter (the dotless i included), so the
            // run's font is the one we asked for.
            let runFont = font as CTFont
            for i in 0..<count {
                guard let outline = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) else { continue }
                let placed = Path(outline).applying(
                    CGAffineTransform(translationX: originX + positions[i].x, y: baseline).scaledBy(x: 1, y: -1)
                )
                path.addPath(placed)
                if indices[i] == 1 {
                    let stem = placed.boundingRect
                    tittle = CGPoint(x: stem.midX, y: stem.minY - 6)
                }
            }
        }
        let bounds = path.boundingRect
        let geometry = Geometry(path: path, bounds: bounds, tittle: tittle, targets: sample(path, in: bounds))
        cache[key] = geometry
        return geometry
    }

    /// An even spread of points inside the letters.
    private static func sample(_ path: Path, in bounds: CGRect) -> [CGPoint] {
        var inside: [CGPoint] = []
        let step = max(3, bounds.height / 40)
        var y = bounds.minY + step / 2
        while y < bounds.maxY {
            var x = bounds.minX + step / 2
            while x < bounds.maxX {
                let point = CGPoint(x: x, y: y)
                if path.contains(point) { inside.append(point) }
                x += step
            }
            y += step
        }
        guard !inside.isEmpty else { return [] }
        let count = min(56, inside.count)
        return (0..<count).map { inside[$0 * inside.count / count] }
    }
}

// MARK: - Wordmark view

/// The flock, the wordmark and the tagline. Only the flock needs a clock,
/// and only while it's in the air.
struct OnboardingWordmarkView: View {
    @ObservedObject var film: FilmState
    let layout: OnboardingLayout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let tagline = "One calm queue for everything that needs you."

    var body: some View {
        let geometry = Wordmark.geometry(size: Wordmark.size(for: layout.size), centerX: layout.center.x,
                                         baseline: layout.wordmarkBaseline)
        ZStack(alignment: .topLeading) {
            // A soft scrim so the wordmark and tagline read over foliage.
            RadialGradient(colors: [Color(hex: 0x0E1409).opacity(0.62), .clear],
                           center: UnitPoint(x: 0.5, y: layout.taglineCenterY / max(1, layout.size.height) - 0.03),
                           startRadius: 0, endRadius: layout.size.width * 0.3)
                .frame(width: layout.size.width, height: layout.size.height)
                .opacity(film.wordmarkShown && !film.wordmarkGone ? 1 : 0)
            if let start = film.flockStart {
                FlockCanvas(start: start, targets: geometry.targets, layout: layout)
            }
            geometry.path
                .fill(Color.white)
                .opacity(film.wordmarkShown && !film.wordmarkGone ? 1 : 0)
                .blur(radius: film.wordmarkGone ? 8 : (film.wordmarkShown ? 0 : 10))
                .scaleEffect(film.wordmarkGone ? 0.985 : (film.wordmarkShown ? 1 : 1.02),
                             anchor: UnitPoint(x: 0.5, y: geometry.bounds.midY / max(1, layout.size.height)))
            Text(Self.tagline)
                .font(VoiceType.font(24, weight: 500))
                .foregroundStyle(GlassPalette.cream.opacity(0.92))
                .shadow(color: .black.opacity(0.45), radius: 6, y: 1)
                .fixedSize()
                .opacity(film.taglineShown && !film.wordmarkGone ? 1 : 0)
                .offset(y: film.taglineShown ? 0 : 6)
                .blur(radius: film.wordmarkGone ? 8 : 0)
                .position(x: layout.center.x, y: layout.taglineCenterY)
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pidgy. \(Self.tagline)")
    }
}

/// Birds sweep in from the left and settle onto the letters, then fade as
/// the type inks in.
private struct FlockCanvas: View {
    let start: Date
    let targets: [CGPoint]
    let layout: OnboardingLayout
    @State private var done = false

    static let duration = 2.2

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: done)) { context in
            let t = context.date.timeIntervalSince(start)
            Canvas { ctx, size in
                for (index, target) in targets.enumerated() {
                    let delay = Double(index % 8) * 0.045
                    let progress = smooth(t, delay, 0.95 + delay)
                    let from = CGPoint(x: -40 - CGFloat(index % 6) * 28,
                                       y: size.height * 0.28 + CGFloat(index % 9) * 14)
                    let x = from.x + (target.x - from.x) * progress
                    let y = from.y + (target.y - from.y) * progress - sin(progress * .pi) * 40
                    let fade = smooth(t, delay, delay + 0.25) * (1 - smooth(t, 1.05, 1.6))
                    guard fade > 0, x > -20 else { continue }
                    var bird = ctx
                    bird.translateBy(x: x, y: y)
                    let scale = 0.38 + 0.08 * Double(index % 3)
                    bird.scaleBy(x: scale, y: scale)
                    bird.rotate(by: .degrees(-8 * (1 - progress)))
                    bird.fill(FlockBird.path(wing: sin(t * 9 + Double(index)) * (1 - progress * 0.6)),
                              with: .color(Color.white.opacity(0.92 * fade)))
                }
            }
            .onChange(of: t > Self.duration) { _, finished in if finished { done = true } }
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .allowsHitTesting(false)
    }

    private func smooth(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let p = min(1, max(0, (t - a) / (b - a)))
        return p * p * (3 - 2 * p)
    }
}

private enum FlockBird {
    /// A small side-on bird, ~25 pt wide at scale 1.
    static func path(wing: Double) -> Path {
        let tip = -10 - wing * 2
        var p = Path()
        p.move(to: CGPoint(x: 10, y: -1))
        p.addLine(to: CGPoint(x: 14, y: 1))
        p.addLine(to: CGPoint(x: 10, y: 2))
        p.addQuadCurve(to: CGPoint(x: 2, y: 6), control: CGPoint(x: 8, y: 7))
        p.addLine(to: CGPoint(x: -11, y: 7))
        p.addLine(to: CGPoint(x: -6, y: 3))
        p.addQuadCurve(to: CGPoint(x: -11, y: tip), control: CGPoint(x: -6, y: -2))
        p.addQuadCurve(to: CGPoint(x: 1, y: -3), control: CGPoint(x: -3, y: tip + 1))
        p.addLine(to: CGPoint(x: 5, y: tip - 2))
        p.addQuadCurve(to: CGPoint(x: 7, y: -3), control: CGPoint(x: 8, y: tip + 3))
        p.addQuadCurve(to: CGPoint(x: 10, y: -1), control: CGPoint(x: 10, y: -5))
        p.closeSubpath()
        return p
    }
}
