//
//  OnboardingNight.swift
//  Pidgy
//
//  The stage onboarding plays on (the photo and glass look lives in
//  OnboardingGlass.swift): Pidgy speaks from one frosted glass window whose
//  bottom edge carries a faint light. The light listens while you type,
//  breathes while Pidgy thinks, sweeps under each line as it's spoken and
//  flares when something works.
//
//  Everything here is drawn from a handful of animatable numbers, so a
//  SwiftUI animation drives it — no per-frame timeline.
//

import AppKit
import SwiftUI

// MARK: - Palette

/// Onboarding's accent set: the iridescence of a pigeon's neck at dusk.
/// Teal for "go", violet for "chosen", peach for warmth.
enum OnboardingBrand {
    static let teal = Color(hex: 0x3DBFA6)
    static let green = Color(hex: 0x4EBE7A)
    static let violet = Color(hex: 0x8B7CF6)
    static let periwinkle = Color(hex: 0x7BA3F0)
    static let peach = Color(hex: 0xF2B98A)
    static let pale = Color(hex: 0xEEF2FF)
    static let indigo = Color(hex: 0x4F7FDC)
    static let coral = Color(hex: 0xFF8A80)
}

/// The night's surfaces. Tiles are flat fills a step lighter than the
/// night, drawn as one material; the default action is the one light
/// surface on screen.
enum NightPalette {
    static let tile = Color(red: 31 / 255, green: 35 / 255, blue: 49 / 255)
    /// A chosen or primary dark tile.
    static let tileRaised = Color(red: 40 / 255, green: 45 / 255, blue: 62 / 255)
    static let paper = Color(red: 233 / 255, green: 236 / 255, blue: 244 / 255)
    static let qrPaper = Color(red: 232 / 255, green: 236 / 255, blue: 245 / 255)
    static let ink = Color(hex: 0x0D1017)
    static let inkSoft = Color(hex: 0x14161D)
    static let panel = Color(hex: 0x04050A)
    static let night = Color(hex: 0x0D0E12)
    /// The darker base under a keycap.
    static let skirt = Color(hex: 0x0E1016)
    static let success = Color(hex: 0xA8EBC2)
    static let connected = Color(hex: 0x7EDCA2)
    static let error = Color(hex: 0xFFB4AE)
    /// Tiles share one group opacity so overlapping shapes read as one.
    static let tileOpacity = 0.93
}

// MARK: - Voice type

/// Fraunces (SOFT 100) at the instance onboarding speaks in. Large sizes
/// use the 144 optical size; small ones their own. Light-on-dark reads
/// bold, so the film's lines stay lighter than the setup headline.
@MainActor
enum VoiceType {
    static func nsFont(_ size: CGFloat, weight: CGFloat = 440) -> NSFont {
        GlassType.headline(size, weight: weight)
    }

    static func font(_ size: CGFloat, weight: CGFloat = 440) -> Font {
        Font(nsFont(size, weight: weight) as CTFont)
    }

    static func width(_ text: String, size: CGFloat, weight: CGFloat = 440) -> CGFloat {
        NSAttributedString(string: text, attributes: [.font: nsFont(size, weight: weight), .kern: tracking(size)])
            .size().width
    }

    /// Display sizes are set tight (-0.025em); text sizes barely.
    static func tracking(_ size: CGFloat) -> CGFloat { (size >= 56 ? -0.015 : -0.005) * size }
}

// MARK: - Light

/// The lit window along the panel's bottom edge. Positions are stage
/// points; `intensity` 1 is rest, below it breathes, above it flares.
///
/// Where the light is and how bright it is run on separate tracks, so a
/// sweep under a new line never cuts a flare short (and vice versa).
@MainActor
final class VoiceLight: ObservableObject {
    @Published var x: CGFloat = 0
    @Published var halfWidth: CGFloat = 260
    @Published var intensity: CGFloat = 1
    /// Leans toward teal on success, coral on an error.
    @Published var teal: CGFloat = 0
    @Published var coral: CGFloat = 0

    /// Where the light rests (the panel's centre).
    var restX: CGFloat = 0
    private var moveTask: Task<Void, Never>?
    private var glowTask: Task<Void, Never>?
    private var listenTimeout: Task<Void, Never>?
    private(set) var isThinking = false

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func animate(_ animation: Animation?, _ change: () -> Void) {
        withAnimation(reduceMotion ? nil : animation, change)
    }

    private func move(_ steps: @escaping @MainActor (VoiceLight) async throws -> Void) {
        moveTask?.cancel()
        moveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await steps(self)
        }
    }

    private func glow(_ steps: @escaping @MainActor (VoiceLight) async throws -> Void) {
        glowTask?.cancel()
        glowTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await steps(self)
        }
    }

    private func pause(_ seconds: Double) async throws {
        try await Task.sleep(for: .milliseconds(Int(max(0, seconds) * 1000)))
    }

    private func home() {
        animate(.spring(response: 0.8, dampingFraction: 0.95)) {
            x = restX
            halfWidth = 260
        }
    }

    /// Back to the centre, full width, steady.
    func rest() {
        moveTask?.cancel()
        glowTask?.cancel()
        listenTimeout?.cancel()
        isThinking = false
        animate(.spring(response: 0.8, dampingFraction: 0.95)) {
            x = restX
            halfWidth = 260
            intensity = 1
            teal = 0
            coral = 0
        }
    }

    /// Jump to rest without animating (a new stage).
    func place(at center: CGFloat) {
        cancel()
        isThinking = false
        restX = center
        x = center
        halfWidth = 260
        intensity = 1
        teal = 0
        coral = 0
    }

    /// Narrow and follow the caret while someone types.
    func listen(at caretX: CGFloat) {
        guard !isThinking else { return }
        moveTask?.cancel()
        animate(.spring(response: 0.35, dampingFraction: 0.9)) {
            x = caretX
            halfWidth = 150
        }
        listenTimeout?.cancel()
        listenTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            guard let self, !self.isThinking else { return }
            self.home()
        }
    }

    /// Sweep under a line as it's spoken, then settle.
    func speak(from start: CGFloat, to end: CGFloat, duration: Double, delay: Double = 0) {
        guard !isThinking else { return }
        listenTimeout?.cancel()
        move { light in
            if delay > 0 { try await light.pause(delay) }
            light.animate(.easeInOut(duration: 0.22)) {
                light.x = start
                light.halfWidth = 180
            }
            try await light.pause(0.22)
            light.animate(.timingCurve(0, 0, 0.58, 1, duration: duration)) { light.x = end }
            try await light.pause(duration + 0.02)
            light.home()
        }
    }

    /// A quick pulse, then a slow breath until the answer lands.
    func think() {
        guard !isThinking else { return }
        isThinking = true
        listenTimeout?.cancel()
        moveTask?.cancel()
        animate(.easeInOut(duration: 0.35)) {
            x = restX
            halfWidth = 200
        }
        glow { light in
            light.animate(.easeOut(duration: 0.1)) { light.intensity = 1.3 }
            try await light.pause(0.1)
            light.animate(.easeInOut(duration: 0.22)) { light.intensity = 0.55 }
            try await light.pause(0.22)
            // Finite breaths (not repeatForever, which would keep running
            // underneath whatever animates the intensity next).
            var inhale = true
            while true {
                light.animate(.easeInOut(duration: 0.8)) { light.intensity = inhale ? 0.9 : 0.55 }
                inhale.toggle()
                try await light.pause(0.8)
            }
        }
    }

    /// The answer landed: a short flare.
    func land() {
        isThinking = false
        glow { light in
            light.animate(.easeOut(duration: 0.08)) { light.intensity = 1.35 }
            try await light.pause(0.25)
            light.animate(.easeInOut(duration: 0.3)) { light.intensity = 1 }
        }
        home()
    }

    /// Something connected: pulse, lean teal toward it, come home.
    func succeed(toward target: CGFloat? = nil) {
        isThinking = false
        listenTimeout?.cancel()
        glow { light in
            light.animate(.easeOut(duration: 0.12)) {
                light.intensity = 1.6
                light.teal = 0.85
                light.coral = 0
            }
            try await light.pause(0.12)
            light.animate(.easeInOut(duration: 0.38)) { light.intensity = 1 }
            try await light.pause(0.5)
            light.animate(.easeInOut(duration: 0.3)) { light.teal = 0 }
        }
        move { light in
            light.animate(.easeInOut(duration: 0.3)) {
                light.x = target ?? light.restX
                light.halfWidth = 200
            }
            try await light.pause(0.62)
            light.home()
        }
    }

    /// Something didn't work: a brief warm lean.
    func fail() {
        isThinking = false
        glow { light in
            light.animate(.easeOut(duration: 0.12)) {
                light.coral = 0.8
                light.teal = 0
                light.intensity = 1.15
            }
            try await light.pause(0.7)
            light.animate(.easeInOut(duration: 0.4)) {
                light.coral = 0
                light.intensity = 1
            }
        }
        home()
    }

    /// "You're all set": the window widens and flares once.
    func celebrate() {
        isThinking = false
        moveTask?.cancel()
        animate(.easeOut(duration: 0.25)) {
            x = restX
            halfWidth = 400
        }
        glow { light in
            light.animate(.easeOut(duration: 0.25)) { light.intensity = 1.5 }
            try await light.pause(0.25)
            light.animate(.easeInOut(duration: 0.4)) { light.intensity = 1 }
        }
    }

    // MARK: Finale

    /// Slide toward a point and narrow — the light gathers under the bird.
    func gather(at target: CGFloat) {
        cancel()
        animate(.timingCurve(0.4, 0, 0.3, 1, duration: 0.9)) { x = target }
        animate(.timingCurve(0.4, 0, 0.3, 1, duration: 0.6)) { halfWidth = 160 }
    }

    func narrow(to width: CGFloat, duration: Double) {
        animate(.timingCurve(0.3, 0, 0.7, 1, duration: duration)) { halfWidth = width }
    }

    func flare(_ level: CGFloat, duration: Double) {
        glowTask?.cancel()
        animate(.easeInOut(duration: duration)) { intensity = level }
    }

    func cancel() {
        moveTask?.cancel()
        glowTask?.cancel()
        listenTimeout?.cancel()
    }
}

// MARK: - Panel geometry

/// The voice panel. Its bottom edge is pinned; it grows up from the light
/// and collapses back onto it.
@MainActor
final class VoicePanel: ObservableObject {
    @Published var minX: CGFloat = 0
    @Published var maxX: CGFloat = 0
    /// Height above the light edge; 0.6 is just the line.
    @Published var height: CGFloat = 0.6
    @Published var bottom: CGFloat = 0
    @Published var opacity: Double = 0

    var frame: CGRect { CGRect(x: minX, y: bottom - height, width: maxX - minX, height: height) }
}

struct VoicePanelView: View {
    @ObservedObject var panel: VoicePanel
    @ObservedObject var light: VoiceLight
    /// The stage's size, so the glass can frost the right part of the photo.
    let stage: CGSize

    var body: some View {
        ZStack {
            VoicePanelCanvas(values: PanelValues(
                minX: panel.minX, maxX: panel.maxX, height: panel.height, bottom: panel.bottom,
                lightX: light.x, halfWidth: light.halfWidth, intensity: light.intensity,
                teal: light.teal, coral: light.coral
            ), stage: stage)
            .opacity(panel.opacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            WindowDots(panel: panel)
        }
    }
}

/// The nine numbers the panel is drawn from, interpolated as one vector.
struct PanelValues: VectorArithmetic {
    var minX: CGFloat = 0, maxX: CGFloat = 0, height: CGFloat = 0, bottom: CGFloat = 0
    var lightX: CGFloat = 0, halfWidth: CGFloat = 0, intensity: CGFloat = 0
    var teal: CGFloat = 0, coral: CGFloat = 0

    private var all: [CGFloat] { [minX, maxX, height, bottom, lightX, halfWidth, intensity, teal, coral] }
    private init(_ v: [CGFloat]) {
        (minX, maxX, height, bottom, lightX, halfWidth, intensity, teal, coral) = (v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8])
    }
    init(minX: CGFloat, maxX: CGFloat, height: CGFloat, bottom: CGFloat, lightX: CGFloat,
         halfWidth: CGFloat, intensity: CGFloat, teal: CGFloat, coral: CGFloat) {
        self.init([minX, maxX, height, bottom, lightX, halfWidth, intensity, teal, coral])
    }

    static var zero: PanelValues { PanelValues(Array(repeating: 0, count: 9)) }
    static func + (a: PanelValues, b: PanelValues) -> PanelValues { PanelValues(zip(a.all, b.all).map(+)) }
    static func - (a: PanelValues, b: PanelValues) -> PanelValues { PanelValues(zip(a.all, b.all).map(-)) }
    mutating func scale(by rhs: Double) { self = PanelValues(all.map { $0 * CGFloat(rhs) }) }
    var magnitudeSquared: Double { all.reduce(0) { $0 + Double($1 * $1) } }
}

/// Glass and light in one Canvas. Only redraws while one of its numbers
/// is animating.
struct VoicePanelCanvas: View, Animatable {
    var values: PanelValues
    var stage: CGSize = .zero
    var animatableData: PanelValues {
        get { values }
        set { values = newValue }
    }

    private static let rise: CGFloat = 60
    private static let hues: [(CGFloat, Color.Resolved)] = {
        let resolve = { (hex: UInt32) -> Color.Resolved in
            Color.Resolved(
                red: Float((hex >> 16) & 0xFF) / 255, green: Float((hex >> 8) & 0xFF) / 255,
                blue: Float(hex & 0xFF) / 255, opacity: 1
            )
        }
        return [(0, resolve(0x3DBFA6)), (0.30, resolve(0x3DBFA6)), (0.43, resolve(0x7BA3F0)), (0.50, resolve(0xEEF2FF)),
                (0.58, resolve(0x8B7CF6)), (0.76, resolve(0xF2B98A)), (1, resolve(0xF2B98A))]
    }()

    var body: some View {
        let v = values
        let width = max(0, v.maxX - v.minX)
        // The canvas covers the glass plus the light's bloom on every side.
        let left = min(v.minX, v.lightX - v.halfWidth * 0.72) - 70
        let right = max(v.maxX, v.lightX + v.halfWidth * 0.72) + 70
        let top = v.bottom - max(v.height, 0.6) - 60
        let bottom = v.bottom + 90
        let rect = CGRect(x: left, y: top, width: max(1, right - left), height: max(1, bottom - top))
        Canvas { ctx, _ in
            guard width > 0.5 else { return }
            ctx.translateBy(x: -rect.minX, y: -rect.minY)
            draw(&ctx, values: v)
        }
        .frame(width: rect.width, height: rect.height)
        .position(x: rect.midX, y: rect.midY)
    }

    private func draw(_ ctx: inout GraphicsContext, values v: PanelValues) {
        let height = max(0.6, v.height)
        let panel = CGRect(x: v.minX, y: v.bottom - height, width: v.maxX - v.minX, height: height)
        let radius = min(26, height / 2)
        let shape = Path(roundedRect: panel, cornerRadius: radius, style: .continuous)
        let hw = max(1, v.halfWidth)
        let lit = min(1, max(0, v.intensity))
        let flare = min(1, max(0, (v.intensity - 1) / 0.8))

        // Frosted glass: shadow, the blurred photo, tint, a bright top edge.
        // (While it is only the film's line of light there is no glass.)
        if height > 6 {
            ctx.drawLayer { layer in
                layer.addFilter(.shadow(color: .black.opacity(0.4), radius: 34, x: 0, y: 20))
                layer.fill(shape, with: .color(.black))
            }
            var glass = ctx
            glass.clip(to: shape)
            if let image = BackdropPhoto.blurred, stage.width > 0 {
                glass.draw(glass.resolve(Image(nsImage: image)), in: BackdropPhoto.fillRect(for: image.size, in: stage))
            }
            glass.fill(Path(panel), with: .color(GlassPalette.tint.opacity(GlassPalette.tintOpacity)))
            glass.fill(Path(panel), with: .linearGradient(
                Gradient(colors: [.white.opacity(0.07), .white.opacity(0)]),
                startPoint: CGPoint(x: 0, y: panel.minY), endPoint: CGPoint(x: 0, y: panel.maxY)))
            ctx.stroke(
                Path(roundedRect: panel.insetBy(dx: 0.5, dy: 0.5), cornerRadius: max(0, radius - 0.5), style: .continuous),
                with: .linearGradient(
                    Gradient(stops: [.init(color: .white.opacity(0.38), location: 0), .init(color: .white.opacity(0.13), location: 0.25),
                                     .init(color: .white.opacity(0.07), location: 1)]),
                    startPoint: CGPoint(x: 0, y: panel.minY), endPoint: CGPoint(x: 0, y: panel.maxY)),
                lineWidth: 1)
        }

        // The light is a faint glow on glass; the film's line is full strength.
        var light = ctx
        light.opacity = Double(lit) * (height > 6 ? 0.5 : 1)

        // The field rising from the edge, inside the glass.
        let field = CGRect(x: panel.minX, y: panel.maxY - Self.rise, width: panel.width, height: Self.rise + 2)
        var inside = light
        inside.clip(to: shape)
        inside.drawLayer { layer in
            layer.fill(Path(field), with: iridescent(v, hw, over: panel))
            if v.teal > 0.01 {
                var lean = layer
                lean.opacity = Double(v.teal)
                lean.fill(Path(field), with: tinted(OnboardingBrand.teal, v, hw, over: panel))
            }
            if v.coral > 0.01 {
                var lean = layer
                lean.opacity = Double(v.coral)
                lean.fill(Path(field), with: tinted(OnboardingBrand.coral, v, hw, over: panel))
            }
            layer.blendMode = .destinationIn
            layer.fill(Path(field), with: .linearGradient(
                Gradient(stops: [
                    .init(color: .white.opacity(0.9), location: 0),
                    .init(color: .white.opacity(0.42), location: 0.22),
                    .init(color: .white.opacity(0.1), location: 0.6),
                    .init(color: .white.opacity(0), location: 1)
                ]),
                startPoint: CGPoint(x: 0, y: panel.maxY), endPoint: CGPoint(x: 0, y: panel.maxY - Self.rise)
            ))
        }
        // White core where the light sits.
        glow(&inside, x: v.lightX, y: panel.maxY, rx: 0.62 * hw, ry: 20,
             stops: [(.white.opacity(0.55), 0), (.white.opacity(0.16), 0.5), (.white.opacity(0), 1)])

        // Bloom spilling under the edge.
        glow(&light, x: v.lightX, y: panel.maxY + 1, rx: 0.66 * hw, ry: 7,
             stops: [(OnboardingBrand.periwinkle.opacity(0.22), 0), (OnboardingBrand.periwinkle.opacity(0), 1)])

        // The rim catches the light near the bottom and fades up the sides.
        light.drawLayer { layer in
            layer.stroke(shape, with: iridescent(v, hw, over: panel), lineWidth: 2)
            layer.blendMode = .destinationIn
            layer.fill(Path(panel.insetBy(dx: -4, dy: -4)), with: .linearGradient(
                Gradient(colors: [.white.opacity(0), .white]),
                startPoint: CGPoint(x: 0, y: panel.maxY - 88), endPoint: CGPoint(x: 0, y: panel.maxY)
            ))
        }

        // The bright line itself.
        line(&light, x: v.lightX, y: panel.maxY - 0.8, half: 0.5 * hw, width: 1.6, peak: 0.95)

        guard flare > 0.01 else { return }
        var bright = ctx
        bright.opacity = Double(flare)
        var brightInside = bright
        brightInside.clip(to: shape)
        glow(&brightInside, x: v.lightX, y: panel.maxY, rx: 0.5 * hw, ry: 26,
             stops: [(.white.opacity(0.55), 0), (.white.opacity(0.16), 0.5), (.white.opacity(0), 1)])
        glow(&bright, x: v.lightX, y: panel.maxY + 1, rx: 0.7 * hw, ry: 9,
             stops: [(OnboardingBrand.periwinkle.opacity(0.22), 0), (OnboardingBrand.periwinkle.opacity(0), 1)])
        line(&bright, x: v.lightX, y: panel.maxY - 0.8, half: 0.42 * hw, width: 2, peak: 0.95)
    }

    // MARK: Paint

    /// Teal → periwinkle → pale → violet → peach, brightest at the light.
    private func iridescent(_ v: PanelValues, _ hw: CGFloat, over panel: CGRect) -> GraphicsContext.Shading {
        shading(over: panel, lightX: v.lightX) { offset in (hue(offset, hw), alpha(offset, hw)) }
    }

    private func tinted(_ color: Color, _ v: PanelValues, _ hw: CGFloat, over panel: CGRect) -> GraphicsContext.Shading {
        let resolved = color.resolve(in: EnvironmentValues())
        return shading(over: panel, lightX: v.lightX) { offset in (resolved, alpha(offset, hw)) }
    }

    private func shading(over panel: CGRect, lightX: CGFloat,
                         _ sample: (CGFloat) -> (Color.Resolved, CGFloat)) -> GraphicsContext.Shading {
        let count = 56
        let stops: [Gradient.Stop] = (0...count).map { i in
            let u = CGFloat(i) / CGFloat(count)
            var (color, a) = sample(panel.minX + u * panel.width - lightX)
            color.opacity = Float(a)
            return Gradient.Stop(color: Color(color), location: u)
        }
        return .linearGradient(Gradient(stops: stops),
                               startPoint: CGPoint(x: panel.minX, y: 0), endPoint: CGPoint(x: panel.maxX, y: 0))
    }

    private func hue(_ offset: CGFloat, _ hw: CGFloat) -> Color.Resolved {
        let span = 1.3 * hw
        let u = min(1, max(0, (offset + span) / (2 * span)))
        let hues = Self.hues
        for (a, b) in zip(hues, hues.dropFirst()) where u >= a.0 && u <= b.0 {
            let f = Float(b.0 == a.0 ? 0 : (u - a.0) / (b.0 - a.0))
            return Color.Resolved(
                red: a.1.red + (b.1.red - a.1.red) * f,
                green: a.1.green + (b.1.green - a.1.green) * f,
                blue: a.1.blue + (b.1.blue - a.1.blue) * f,
                opacity: 1
            )
        }
        return hues[hues.count - 1].1
    }

    /// A faint floor everywhere, a plateau at the light, a long falloff.
    private func alpha(_ offset: CGFloat, _ hw: CGFloat) -> CGFloat {
        let d = abs(offset) / (1.25 * hw)
        let profile: CGFloat
        if d < 0.45 { profile = 1 - 0.3 * (d / 0.45) } else if d < 1 { profile = 0.7 * (1 - (d - 0.45) / 0.55) } else { profile = 0 }
        return 0.14 + 0.86 * profile
    }

    private func glow(_ ctx: inout GraphicsContext, x: CGFloat, y: CGFloat, rx: CGFloat, ry: CGFloat,
                      stops: [(Color, CGFloat)]) {
        guard rx > 0.5, ry > 0.1 else { return }
        var e = ctx
        e.translateBy(x: x, y: y)
        e.scaleBy(x: 1, y: ry / rx)
        e.fill(
            Path(ellipseIn: CGRect(x: -rx, y: -rx, width: 2 * rx, height: 2 * rx)),
            with: .radialGradient(Gradient(stops: stops.map { .init(color: $0.0, location: $0.1) }),
                                  center: .zero, startRadius: 0, endRadius: rx)
        )
    }

    private func line(_ ctx: inout GraphicsContext, x: CGFloat, y: CGFloat, half: CGFloat, width: CGFloat, peak: Double) {
        var p = Path()
        p.move(to: CGPoint(x: x - half, y: y))
        p.addLine(to: CGPoint(x: x + half, y: y))
        ctx.stroke(p, with: .linearGradient(
            Gradient(colors: [.white.opacity(0), .white.opacity(peak), .white.opacity(0)]),
            startPoint: CGPoint(x: x - half, y: y), endPoint: CGPoint(x: x + half, y: y)
        ), lineWidth: width)
    }
}

// MARK: - Voice words

/// One spoken block: words arrive one by one (rise, focus, fade), the
/// sub-line follows as a single run. Replace it by giving it a new `id`.
struct VoiceWords: View {
    struct Line: Equatable {
        var text: String
        var size: CGFloat = 36
        var opacity: Double = 0.96
        var weight: CGFloat = 600
    }

    let lines: [Line]
    var alignment: HorizontalAlignment = .center
    var sub: String?
    var subColor: Color = GlassPalette.cream.opacity(0.64)
    /// The sub-line as small monospace caps (setup's caption).
    var subMono = false
    var lineGap: CGFloat = 6
    /// Seconds before the first word, so the previous block can leave.
    var delay: Double = 0.2

    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let stagger = 0.035
    static let wordDuration = 0.26

    /// How long until the last word (and the sub-line) has landed.
    static func duration(of lines: [Line], sub: Bool) -> Double {
        let words = lines.reduce(0) { $0 + $1.text.split(separator: " ").count }
        return Double(max(0, words - 1)) * stagger + (sub ? 0.36 : wordDuration)
    }

    private static func wordStarts(_ words: [[String]]) -> [Int] {
        var starts: [Int] = []
        var running = 0
        for line in words {
            starts.append(running)
            running += line.count
        }
        return starts
    }

    var body: some View {
        let words = lines.map { $0.text.split(separator: " ").map(String.init) }
        let starts = Self.wordStarts(words)
        let total = words.reduce(0) { $0 + $1.count }
        VStack(alignment: alignment, spacing: lineGap) {
            ForEach(Array(lines.enumerated()), id: \.offset) { li, line in
                HStack(spacing: 0) {
                    ForEach(Array(words[li].enumerated()), id: \.offset) { wi, word in
                        let index = starts[li] + wi
                        Text(wi == words[li].count - 1 ? word : word + " ")
                            .font(VoiceType.font(line.size, weight: line.weight))
                            .tracking(VoiceType.tracking(line.size))
                            .foregroundStyle(GlassPalette.cream.opacity(line.opacity))
                            .shadow(color: .black.opacity(line.size >= 56 ? 0.22 : 0), radius: 14, x: 0, y: 2)
                            .modifier(WordReveal(shown: shown || reduceMotion))
                            .animation(reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.2, 1, duration: Self.wordDuration)
                                .delay(delay + Double(index) * Self.stagger), value: shown)
                    }
                }
                .fixedSize()
            }
            if let sub {
                Text(subMono ? sub.uppercased() : sub)
                    .font(subMono ? GlassPalette.mono(12.5, weight: .regular) : GlassPalette.sans(16))
                    .tracking(subMono ? 1.5 : 0)
                    .lineSpacing(subMono ? 5 : 0)
                    .foregroundStyle(subColor)
                    .multilineTextAlignment(alignment == .leading ? .leading : .center)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(WordReveal(shown: shown || reduceMotion, blur: 4))
                    .animation(reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.24)
                        .delay(delay + Double(max(0, total - 1)) * Self.stagger + 0.12), value: shown)
                    .padding(.top, 4)
            }
        }
        .onAppear { shown = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([lines.map(\.text).joined(separator: " ")] + (sub.map { [$0] } ?? [])).joined(separator: ". "))
        .accessibilityAddTraits(.isHeader)
    }
}

private struct WordReveal: ViewModifier {
    let shown: Bool
    var blur: CGFloat = 6

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 5)
            .blur(radius: shown ? 0 : blur)
    }
}

private struct VoiceExit: ViewModifier {
    let gone: Bool

    func body(content: Content) -> some View {
        content
            .opacity(gone ? 0 : 1)
            .offset(y: gone ? -4 : 0)
            .blur(radius: gone ? 4 : 0)
    }
}

extension AnyTransition {
    /// A spoken block leaving: it lifts, softens and fades in 0.18 s.
    static func voiceExit(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .identity,
            removal: .modifier(active: VoiceExit(gone: true), identity: VoiceExit(gone: false))
                .animation(.timingCurve(0.4, 0, 1, 1, duration: 0.18))
        )
    }
}
