//
//  OnboardingSky.swift
//  Pidgy
//
//  Life behind the glass: six pigeon silhouettes drift across the sky band
//  above the garden, and a burst of cream ones launches from the window on
//  each good moment. One Canvas under one TimelineView, which only ticks
//  while the stage is visible and Reduce Motion is off.
//

import SwiftUI

// MARK: - Silhouette

/// The prototype's pigeon, drawn in a 60 × 40 box: body and two wings that
/// flap by squashing about the shoulder.
enum PigeonSilhouette {
    static let box = CGSize(width: 60, height: 40)

    private static let backWing: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 29, y: 21))
        p.addCurve(to: CGPoint(x: 46, y: 2), control1: CGPoint(x: 26, y: 10), control2: CGPoint(x: 34, y: 3))
        p.addCurve(to: CGPoint(x: 32, y: 22), control1: CGPoint(x: 41, y: 9), control2: CGPoint(x: 36, y: 15))
        p.closeSubpath()
        return p
    }()

    private static let body: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 18, y: 22))
        p.addCurve(to: CGPoint(x: 41, y: 18), control1: CGPoint(x: 22, y: 16), control2: CGPoint(x: 34, y: 15))
        p.addCurve(to: CGPoint(x: 50, y: 18), control1: CGPoint(x: 44, y: 16), control2: CGPoint(x: 48, y: 16))
        p.addLine(to: CGPoint(x: 55, y: 19))
        p.addLine(to: CGPoint(x: 50, y: 21))
        p.addCurve(to: CGPoint(x: 36, y: 26), control1: CGPoint(x: 47, y: 24), control2: CGPoint(x: 42, y: 26))
        p.addCurve(to: CGPoint(x: 18, y: 22), control1: CGPoint(x: 30, y: 27), control2: CGPoint(x: 24, y: 27))
        p.closeSubpath()
        // The tail.
        p.move(to: CGPoint(x: 18, y: 22))
        p.addLine(to: CGPoint(x: 9, y: 20))
        p.addLine(to: CGPoint(x: 11, y: 24))
        p.closeSubpath()
        return p
    }()

    private static let frontWing: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 30, y: 21))
        p.addCurve(to: CGPoint(x: 1, y: 7), control1: CGPoint(x: 22, y: 9), control2: CGPoint(x: 12, y: 5))
        p.addCurve(to: CGPoint(x: 30, y: 24), control1: CGPoint(x: 9, y: 13), control2: CGPoint(x: 19, y: 18))
        p.closeSubpath()
        return p
    }()

    /// Wing squash for a time: 1 at rest, about -0.55 at the downstroke,
    /// over a 0.42 s cycle.
    static func flap(at time: Double, delay: Double = 0) -> CGFloat {
        let phase = (time - delay) / 0.42
        return 1 - 1.55 * CGFloat(0.5 - 0.5 * cos(2 * .pi * phase))
    }

    /// Draw one bird with its top-left at `origin`, `width` wide, facing
    /// right (or left when `mirrored`).
    static func draw(_ ctx: GraphicsContext, origin: CGPoint, width: CGFloat, mirrored: Bool,
                     color: Color, opacity: Double, flap time: Double?) {
        var c = ctx
        c.opacity = opacity
        let k = width / box.width
        c.translateBy(x: origin.x + (mirrored ? width : 0), y: origin.y)
        c.scaleBy(x: mirrored ? -k : k, y: k)

        func wing(_ path: Path, delay: Double, extra: Double) {
            var w = c
            w.opacity = extra
            if let time {
                w.translateBy(x: 30, y: 21)
                w.scaleBy(x: 1, y: flap(at: time, delay: delay))
                w.translateBy(x: -30, y: -21)
            }
            w.fill(path, with: .color(color))
        }
        wing(backWing, delay: 0.05, extra: 0.75)
        c.fill(body, with: .color(color))
        wing(frontWing, delay: 0, extra: 1)
    }
}

// MARK: - Ambient flock

struct OnboardingSky: View {
    let size: CGSize
    /// The stage is on screen: otherwise nothing ticks.
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Bird {
        let top: CGFloat, width: CGFloat, duration: Double, delay: Double, opacity: Double, leftToRight: Bool
    }

    private static let birds: [Bird] = [
        Bird(top: 70, width: 46, duration: 26, delay: -4, opacity: 0.85, leftToRight: true),
        Bird(top: 120, width: 30, duration: 34, delay: -15, opacity: 0.6, leftToRight: true),
        Bird(top: 44, width: 24, duration: 40, delay: -26, opacity: 0.5, leftToRight: false),
        Bird(top: 176, width: 36, duration: 30, delay: -9, opacity: 0.7, leftToRight: false),
        Bird(top: 96, width: 20, duration: 46, delay: -33, opacity: 0.45, leftToRight: true),
        Bird(top: 210, width: 28, duration: 38, delay: -20, opacity: 0.55, leftToRight: true)
    ]
    private static let ink = Color(hex: 0x2C3328)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !active || reduceMotion)) { context in
            // Still when Reduce Motion is on: the birds hang where the clock starts.
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            Canvas { gc, _ in
                let span = size.width + 360
                for bird in Self.birds {
                    let travelled = ((t + bird.delay) / bird.duration).truncatingRemainder(dividingBy: 1)
                    let fraction = travelled < 0 ? travelled + 1 : travelled
                    let x = bird.leftToRight ? -160 + span * fraction : size.width + 200 - span * fraction
                    let bob = -14 * (0.5 - 0.5 * cos(2 * .pi * (t + bird.delay) / 3.2))
                    PigeonSilhouette.draw(gc, origin: CGPoint(x: x, y: bird.top + bob), width: bird.width,
                                          mirrored: !bird.leftToRight, color: Self.ink, opacity: bird.opacity,
                                          flap: reduceMotion ? nil : t)
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Takeoff burst

/// ~6 cream pigeons launching from a point, outward and up, fading over
/// 2.6 s. Bump `token` to launch another flock.
struct FlockBurst: View {
    let token: Int
    let origin: () -> CGPoint
    let size: CGSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start: Date?
    @State private var from = CGPoint.zero

    private struct Launch { let dx: CGFloat, dy: CGFloat, delay: Double, width: CGFloat, flip: CGFloat }
    private static let launches = [
        Launch(dx: -260, dy: -320, delay: 0, width: 34, flip: 1), Launch(dx: -120, dy: -380, delay: 0.05, width: 28, flip: 1),
        Launch(dx: 40, dy: -360, delay: 0.1, width: 40, flip: -1), Launch(dx: 200, dy: -300, delay: 0.04, width: 30, flip: -1),
        Launch(dx: 320, dy: -240, delay: 0.12, width: 24, flip: -1), Launch(dx: -360, dy: -200, delay: 0.08, width: 26, flip: 1)
    ]
    private static let duration = 2.6
    private static let curve = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.3, y: 0.6),
                                                endControlPoint: UnitPoint(x: 0.4, y: 1))

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: start == nil)) { context in
            Canvas { gc, _ in
                guard let start else { return }
                let elapsed = context.date.timeIntervalSince(start)
                let scale = min(1.25, max(0.7, size.width / 1440))
                for launch in Self.launches {
                    let raw = (elapsed - launch.delay) / Self.duration
                    guard raw > 0, raw < 1 else { continue }
                    let p = CGFloat(Self.curve.value(at: raw))
                    let alpha = raw < 0.1 ? raw / 0.1 : 1 - (raw - 0.1) / 0.9
                    let width = launch.width * (0.6 + 0.5 * p)
                    let centre = CGPoint(x: from.x + launch.dx * scale * p, y: from.y + launch.dy * scale * p)
                    PigeonSilhouette.draw(gc, origin: CGPoint(x: centre.x - width / 2, y: centre.y - width * 0.33),
                                          width: width, mirrored: launch.flip < 0, color: Color(hex: 0xF4EEDC),
                                          opacity: Double(alpha), flap: elapsed)
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: token) { _, _ in
            guard !reduceMotion else { return }
            let now = Date()
            from = origin()
            start = now
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Self.duration + 0.4))
                if start == now { start = nil }
            }
        }
    }
}
