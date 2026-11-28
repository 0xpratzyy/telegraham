//
//  OnboardingPigeonArt.swift
//  Pidgy
//
//  Pidgy, drawn solid for the night stage: a blue-grey pigeon with an
//  iridescent neck, peach beak and feet, one pair of dark wayfarers and a
//  thin light sticker outline so it holds on any dark surface.
//
//  The art lives in a 100×100 box facing left, feet on y = 97. Two poses
//  share the palette: perched (folded wing, feet down) and flying (body
//  pitched forward, wings open, tail fanned). Wings and head are animatable
//  so flapping and nodding interpolate smoothly.
//

import SwiftUI

// MARK: - Sprite

/// Draws the onboarding pigeon wherever its actor says it is. The actor's
/// point is the bird's feet.
struct PigeonSprite: View {
    @ObservedObject var pigeon: PigeonActor

    var body: some View {
        let size = pigeon.size
        ZStack(alignment: .topLeading) {
            // Contact shadow on whatever it's standing on.
            Ellipse()
                .fill(Color.black.opacity(0.35))
                .frame(width: 18, height: 4)
                .scaleEffect(max(0, 1 - abs(pigeon.hopY) / 40))
                .opacity(pigeon.shadow)
                .offset(x: pigeon.x - 7, y: pigeon.y - 1.4)

            PidgyArt(
                flying: pigeon.flying,
                wing: pigeon.wing,
                foldedWing: pigeon.foldedWing,
                headTurn: pigeon.headRot,
                headDip: pigeon.headDipY,
                feet: pigeon.showFeet
            )
            .frame(width: size, height: size)
            .scaleEffect(x: pigeon.facing, y: pigeon.crouch, anchor: UnitPoint(x: 0.5, y: 0.97))
            .rotationEffect(.degrees(pigeon.tilt), anchor: UnitPoint(x: 0.5, y: 0.97))
            .offset(y: pigeon.bob + pigeon.hopY + pigeon.lift)
            .offset(x: pigeon.x - size / 2)
            .offset(y: pigeon.y - size * 0.97)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .opacity(pigeon.opacity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Art

struct PidgyArt: View, Animatable {
    var flying: Bool
    /// Open-wing angle in degrees (flying): -15 up … 55 down.
    var wing: CGFloat
    /// Folded-wing lift in degrees (perched): 0 rest, -30 raised for a hop.
    var foldedWing: CGFloat
    var headTurn: CGFloat
    var headDip: CGFloat
    var feet: Bool

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(AnimatablePair(wing, foldedWing), AnimatablePair(headTurn, headDip)) }
        set {
            wing = newValue.first.first
            foldedWing = newValue.first.second
            headTurn = newValue.second.first
            headDip = newValue.second.second
        }
    }

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height) / 100
            ctx.scaleBy(x: s, y: s)
            let outline = 3.2 / s
            if flying {
                Art.drawFlying(&ctx, wing: wing, headTurn: headTurn, headDip: headDip, outline: outline)
            } else {
                Art.drawPerched(&ctx, foldedWing: foldedWing, headTurn: headTurn, headDip: headDip,
                                feet: feet, outline: outline)
            }
        }
    }
}

// MARK: - Drawing

private enum Art {
    static let body = Color(hex: 0x6F7CA6)
    static let head = Color(hex: 0x7F8CB6)
    static let wing = Color(hex: 0x5A6690)
    static let bar = Color(hex: 0x232839)
    static let tail = Color(hex: 0x5A6690)
    static let tailBand = Color(hex: 0x2B3150)
    static let line = Color(hex: 0xF4F6FB)
    static let farWing = Color(hex: 0x4A557D)
    static let peach = Color(hex: 0xF2B98A)

    // Perched
    static let bodyPath = ArtPath.parse("M22 46C16 56 17 72 28 82C37 90 52 92 64 88C74 85 81 79 85 72L88 67C82 56 70 46 56 42C46 39 30 39 22 46Z")
    static let tailPath = ArtPath.parse("M80 64L97.5 71C100 72.5 100.5 77.5 97.5 79.5L81 82Z")
    static let wingPath = ArtPath.parse("M42 56C54 50 72 54 86 68C78 78 64 82 52 78C43 74 39 64 42 56Z")
    static let wingBars = ArtPath.parse("M57.5 66.5C63.5 66.5 69.5 69.5 74.5 73.5M61.5 59.5C67.5 60.5 73.5 63.5 78.5 67.5")
    static let feetPath = ArtPath.parse("M46 88L45.2 95.2M41.4 97.2L45.2 95.2L49 97.2M45.2 95.2V97.8M58 88L58.8 95.2M55 97.2L58.8 95.2L62.6 97.2M58.8 95.2V97.8")
    static let bellyShade = ArtPath.parse("M24 74C34 88 52 92 66 87")
    static let bib = ArtPath.parse("M14.5 43.5C18.5 40.5 27 40.2 34.5 43.2C41 46 45.8 50 44.8 53.8C42.4 59.8 34 64.8 22.4 66.2C18.4 62.6 16.4 56.6 15.8 51.4Z")
    static let bibSheen = ArtPath.parse("M20.5 46.2C26.5 51.8 37.5 53 46.5 49")
    static let headCircle = Path(ellipseIn: CGRect(x: 16, y: 10, width: 40, height: 40))

    // Head details (perched coordinates; the flying head is the same art, moved)
    static let beak = ArtPath.parse("M17.6 31.2L8.4 36.6C8 36.9 8.2 37.5 8.7 37.6L18.6 39.4Z")
    static let nearLens = ArtPath.parse("M24.4 21H38.2Q41.9 21 41.4 24.7L40.5 30Q39.9 33.6 36.3 33.6H27.3Q23.8 33.6 23.1 30.1L21.9 24.7Q21.2 21 24.4 21Z")
    static let farLens = ArtPath.parse("M17.2 22.4H14.9Q12.1 22.4 12.3 25.2L12.7 28.7Q13 31.3 15.4 31.3H17.2Z")
    static let bridge = ArtPath.parse("M16.6 23.3H22.6V26.1H16.6Z")
    static let streak = ArtPath.parse("M25.9 32.6 30.9 21.6H33.1L28.1 32.6Z")
    static let warm = ArtPath.parse("M25 31.2H39.6L39.3 32.6Q38.8 33.6 36.3 33.6H27.3Q25.4 33.6 25 31.2Z")
    static let crown = ArtPath.parse("M30.5 12.8C35.5 11.3 41.2 12.2 45.2 15.4")

    // Flying
    static let flyBody = ArtPath.parse("M19 54C18 44 29 38.5 43 39.5C58 40.5 72 47 84 55.5L87.5 58C79 64.5 65 69.5 49 70C33 70.5 20 65 19 54Z")
    static let flyTail = ArtPath.parse("M84 54L104 49.8C106.6 49.3 107.8 52.6 105.6 54.1L86 61ZM85 57.5L106 60.6C108.6 61 108.8 64.5 106.2 65L85.4 63.5ZM84 61L102.4 70.6C104.7 71.8 103.6 75.1 101 74.6L82.6 66Z")
    static let openWing = ArtPath.parse("M45 55C50 40 62 26 84 15C86.5 14 88 15.5 86.5 17.5L84 21 88.5 20.5C90 20.5 90.5 22 89.5 23L85 27.5 88 28C89.5 28.3 89.6 30 88.4 30.6C80 36 70 46 56 58Z")
    static let openWingBars = ArtPath.parse("M58 44C64 40 70 37 76 35M62 49C67 46 72 44 78 43")
    static let flyShade = ArtPath.parse("M24 62C34 70 50 72 66 67")
    static let flyBib = ArtPath.parse("M13.5 50.5C17.5 47.5 25 47 31.5 49.5C37 51.8 40.5 55 39.6 58.2C37.4 63 30.4 66.4 21.4 67.2C17.6 64.4 15 59.8 14.2 56Z")
    static let flyHeadCircle = Path(ellipseIn: CGRect(x: 11, y: 24, width: 34, height: 34))
    /// The perched head art, scaled about its centre onto the flight neck.
    static let flyHeadTransform = CGAffineTransform(translationX: 28, y: 41).scaledBy(x: 0.85, y: 0.85).translatedBy(x: -36, y: -30)

    static let neckHues = Gradient(stops: [
        .init(color: OnboardingBrand.teal, location: 0), .init(color: OnboardingBrand.green, location: 0.38),
        .init(color: OnboardingBrand.violet, location: 0.78), .init(color: OnboardingBrand.periwinkle, location: 1)
    ])
    static let lensShade = Gradient(stops: [
        .init(color: Color(hex: 0x3B4672), location: 0), .init(color: Color(hex: 0x131829), location: 0.5),
        .init(color: Color(hex: 0x05060A), location: 1)
    ])
    static let warmShade = Gradient(stops: [
        .init(color: peach.opacity(0), location: 0), .init(color: peach.opacity(0.26), location: 0.7),
        .init(color: peach.opacity(0.06), location: 1)
    ])

    // MARK: Perched

    static func drawPerched(_ ctx: inout GraphicsContext, foldedWing: CGFloat, headTurn: CGFloat, headDip: CGFloat,
                            feet: Bool, outline: CGFloat) {
        let headTransform = rotation(headTurn, about: CGPoint(x: 40, y: 46)).translatedBy(x: 0, y: headDip)

        if feet {
            ctx.stroke(feetPath, with: .color(peach), style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
        }

        // Sticker outline under every fill.
        let rim = StrokeStyle(lineWidth: outline, lineJoin: .round)
        for path in [tailPath, bodyPath] {
            ctx.fill(path, with: .color(line))
            ctx.stroke(path, with: .color(line), style: rim)
        }
        for path in [headCircle, beak, farLens, bridge] {
            let moved = path.applying(headTransform)
            ctx.fill(moved, with: .color(line))
            ctx.stroke(moved, with: .color(line), style: rim)
        }

        ctx.fill(tailPath, with: .color(tail))
        var band = ctx
        band.clip(to: Path(CGRect(x: 91, y: 60, width: 14, height: 32)))
        band.fill(tailPath, with: .color(tailBand))

        ctx.fill(bodyPath, with: .color(body))

        var silhouette = Path()
        silhouette.addPath(bodyPath)
        silhouette.addPath(headCircle)
        var shaded = ctx
        shaded.clip(to: silhouette)
        shaded.stroke(bellyShade, with: .color(.black.opacity(0.10)), style: StrokeStyle(lineWidth: 7, lineCap: .round))
        neck(&shaded, bib: bib, strip: CGRect(x: -40, y: 30, width: 140, height: 40),
             from: CGPoint(x: 17, y: 42), to: CGPoint(x: 37, y: 68))
        shaded.stroke(bibSheen, with: .color(.white.opacity(0.22)), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))

        var wingLayer = ctx
        wingLayer.concatenate(rotation(foldedWing, about: CGPoint(x: 46, y: 56)))
        wingLayer.fill(wingPath, with: .color(wing))
        wingLayer.stroke(wingBars, with: .color(bar), style: StrokeStyle(lineWidth: 3, lineCap: .round))

        var headLayer = ctx
        headLayer.concatenate(headTransform)
        drawHead(&headLayer)
    }

    // MARK: Flying

    static func drawFlying(_ ctx: inout GraphicsContext, wing angle: CGFloat, headTurn: CGFloat, headDip: CGFloat,
                           outline: CGFloat) {
        let headTransform = flyHeadTransform
            .concatenating(rotation(headTurn, about: CGPoint(x: 40, y: 46)))
            .translatedBy(x: 0, y: headDip)
        let rim = StrokeStyle(lineWidth: outline, lineJoin: .round)

        // Far wing, behind everything.
        var far = ctx
        far.concatenate(rotation(angle * 0.85 - 20, about: CGPoint(x: 52, y: 49)))
        far.translateBy(x: 5, y: -6)
        far.fill(openWing, with: .color(line))
        far.stroke(openWing, with: .color(line), style: rim)
        far.fill(openWing, with: .color(farWing))

        for path in [flyTail, flyBody] {
            ctx.fill(path, with: .color(line))
            ctx.stroke(path, with: .color(line), style: rim)
        }
        for path in [headCircle, beak, farLens, bridge] {
            let moved = path.applying(headTransform)
            ctx.fill(moved, with: .color(line))
            ctx.stroke(moved, with: .color(line), style: rim)
        }

        ctx.fill(flyTail, with: .color(tail))
        ctx.fill(flyBody, with: .color(body))

        var silhouette = Path()
        silhouette.addPath(flyBody)
        silhouette.addPath(flyHeadCircle)
        var shaded = ctx
        shaded.clip(to: silhouette)
        shaded.stroke(flyShade, with: .color(.black.opacity(0.10)), style: StrokeStyle(lineWidth: 6, lineCap: .round))
        neck(&shaded, bib: flyBib, strip: CGRect(x: -40, y: 34, width: 140, height: 44),
             from: CGPoint(x: 15, y: 48), to: CGPoint(x: 33, y: 69))

        var headLayer = ctx
        headLayer.concatenate(headTransform)
        drawHead(&headLayer)

        // Near wing, in front.
        var near = ctx
        near.concatenate(rotation(angle, about: CGPoint(x: 47, y: 49)))
        near.translateBy(x: 0, y: -6)
        near.stroke(openWing, with: .color(line), style: rim)
        near.fill(openWing, with: .color(wing))
        near.stroke(openWingBars, with: .color(bar), style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
    }

    // MARK: Shared

    /// Head disc, cheek, beak, crown light and the wayfarers.
    static func drawHead(_ ctx: inout GraphicsContext) {
        ctx.fill(headCircle, with: .color(head))
        ctx.fill(Path(ellipseIn: CGRect(x: 23.1, y: 36.8, width: 6.8, height: 4)), with: .color(peach.opacity(0.34)))
        ctx.fill(beak, with: .color(peach))
        ctx.fill(Path(ellipseIn: CGRect(x: 14.9, y: 31.5, width: 3, height: 2)), with: .color(Color(hex: 0xEEF1F8)))
        ctx.stroke(crown, with: .color(.white.opacity(0.36)), style: StrokeStyle(lineWidth: 2, lineCap: .round))

        ctx.fill(farLens, with: vertical(lensShade, in: farLens.boundingRect))
        ctx.fill(bridge, with: .color(Color(hex: 0x07080C)))
        ctx.fill(nearLens, with: vertical(lensShade, in: nearLens.boundingRect))
        let warmBox = warm.boundingRect
        ctx.fill(warm, with: .linearGradient(warmShade, startPoint: CGPoint(x: warmBox.minX, y: warmBox.midY),
                                             endPoint: CGPoint(x: warmBox.maxX, y: warmBox.midY)))
        var glint = ctx
        glint.clip(to: nearLens)
        glint.fill(streak, with: .color(.white.opacity(0.7)))
    }

    /// The iridescent bib: a teal → green → violet strip seen through a
    /// soft-edged crescent under the head.
    static func neck(_ ctx: inout GraphicsContext, bib: Path, strip: CGRect, from: CGPoint, to: CGPoint) {
        ctx.drawLayer { layer in
            layer.fill(Path(strip), with: .linearGradient(neckHues, startPoint: from, endPoint: to))
            layer.blendMode = .destinationIn
            layer.drawLayer { mask in
                mask.fill(bib, with: .color(.white))
                mask.stroke(bib, with: .color(.white.opacity(0.28)), style: StrokeStyle(lineWidth: 6, lineJoin: .round))
                mask.stroke(bib, with: .color(.white.opacity(0.42)), style: StrokeStyle(lineWidth: 3, lineJoin: .round))
            }
        }
    }

    static func vertical(_ gradient: Gradient, in box: CGRect) -> GraphicsContext.Shading {
        .linearGradient(gradient, startPoint: CGPoint(x: box.midX, y: box.minY), endPoint: CGPoint(x: box.midX, y: box.maxY))
    }

    static func rotation(_ degrees: CGFloat, about point: CGPoint) -> CGAffineTransform {
        CGAffineTransform(translationX: point.x, y: point.y)
            .rotated(by: degrees * .pi / 180)
            .translatedBy(x: -point.x, y: -point.y)
    }
}

// MARK: - Path data

/// Reads the absolute-command subset of SVG path data the art uses
/// (M L H V C Q Z, with implicit repeats).
enum ArtPath {
    static func parse(_ data: String) -> Path {
        var path = Path()
        var scanner = Scanner(data)
        var command: Character = "M"
        var current = CGPoint.zero
        var start = CGPoint.zero
        while let token = scanner.next() {
            switch token {
            case .command(let c):
                command = c
                if c == "Z" || c == "z" {
                    path.closeSubpath()
                    current = start
                }
                continue
            case .number(let first):
                scanner.pushBack(first)
            }
            switch command {
            case "M":
                guard let p = scanner.point() else { return path }
                path.move(to: p)
                current = p
                start = p
                command = "L"
            case "L":
                guard let p = scanner.point() else { return path }
                path.addLine(to: p)
                current = p
            case "H":
                guard let x = scanner.number() else { return path }
                current.x = x
                path.addLine(to: current)
            case "V":
                guard let y = scanner.number() else { return path }
                current.y = y
                path.addLine(to: current)
            case "C":
                guard let c1 = scanner.point(), let c2 = scanner.point(), let p = scanner.point() else { return path }
                path.addCurve(to: p, control1: c1, control2: c2)
                current = p
            case "Q":
                guard let c = scanner.point(), let p = scanner.point() else { return path }
                path.addQuadCurve(to: p, control: c)
                current = p
            default:
                _ = scanner.number()
            }
        }
        return path
    }

    private enum Token {
        case command(Character)
        case number(CGFloat)
    }

    private struct Scanner {
        private let chars: [Character]
        private var index = 0
        private var pending: CGFloat?

        init(_ text: String) { chars = Array(text) }

        mutating func pushBack(_ value: CGFloat) { pending = value }

        mutating func number() -> CGFloat? {
            if let pending {
                self.pending = nil
                return pending
            }
            guard case .number(let value)? = next() else { return nil }
            return value
        }

        mutating func point() -> CGPoint? {
            guard let x = number(), let y = number() else { return nil }
            return CGPoint(x: x, y: y)
        }

        mutating func next() -> Token? {
            if let pending {
                self.pending = nil
                return .number(pending)
            }
            while index < chars.count, chars[index] == " " || chars[index] == "," || chars[index] == "\n" {
                index += 1
            }
            guard index < chars.count else { return nil }
            let c = chars[index]
            if c.isLetter {
                index += 1
                return .command(c)
            }
            var text = ""
            var sawDot = false
            if c == "-" || c == "+" {
                text.append(c)
                index += 1
            }
            while index < chars.count {
                let d = chars[index]
                if d.isNumber {
                    text.append(d)
                } else if d == ".", !sawDot {
                    sawDot = true
                    text.append(d)
                } else {
                    break
                }
                index += 1
            }
            guard let value = Double(text) else {
                // Not a number we understand: skip the character.
                if text.isEmpty { index += 1 }
                return next()
            }
            return .number(CGFloat(value))
        }
    }
}
