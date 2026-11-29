//
//  OnboardingGlass.swift
//  Pidgy
//
//  The look onboarding plays in: a full-bleed photograph with one frosted
//  glass window centred on it. The window (drawn by `VoicePanelCanvas`) is a
//  pre-blurred copy of the same photograph under an olive-black tint, so it
//  frosts identically on screen and in offscreen snapshots. This file holds
//  the photo, the palette, the tab strip and the small pieces of chrome
//  (meta row, dotted hairline, ornament rule) that sit on it.
//

import AppKit
import CoreImage
import SwiftUI

// MARK: - Palette

enum GlassPalette {
    /// Warm off-white for the headline and primary text.
    static let cream = Color(hex: 0xF4EEDC)
    /// Olive-black the glass is tinted with.
    static let tint = Color(hex: 0x28361E)
    static let tintOpacity = 0.66
    /// The one solid surface: the primary action.
    static let paper = Color(hex: 0xF6F2E8)
    static let paperInk = Color(hex: 0x1C2414)
    /// Glass tiles over the window.
    static let tile = Color.white.opacity(0.10)
    static let tileRaised = Color.white.opacity(0.16)
    static let tileStroke = Color.white.opacity(0.24)
    static let hairline = Color.white.opacity(0.2)
    /// Connected: status text, and the tile's edge.
    static let connected = Color(hex: 0xA6E3AD)
    static let connectedStroke = Color(red: 160 / 255, green: 226 / 255, blue: 168 / 255).opacity(0.95)

    /// Geist Mono, for the small uppercase meta row, tabs, captions, footer.
    @MainActor static func mono(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        GlassType.monoFont(size, weight: GlassType.axisWeight(weight))
    }

    /// Geist, for buttons, source names and sentence-case labels.
    @MainActor static func sans(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        GlassType.sansFont(size, weight: GlassType.axisWeight(weight))
    }
}

// MARK: - Type

/// The three bundled faces and their variation axes. Fraunces carries the
/// headline (SOFT 100, optical size 144), Geist the buttons and names, Geist
/// Mono the small caps.
@MainActor
enum GlassType {
    private static let weightAxis = NSNumber(value: 0x7767_6874)   // 'wght'
    private static let opticalAxis = NSNumber(value: 0x6F70_737A)  // 'opsz'
    private static let softAxis = NSNumber(value: 0x534F_4654)     // 'SOFT'
    private static var cache: [String: NSFont] = [:]

    static func axisWeight(_ weight: Font.Weight) -> CGFloat {
        switch weight {
        case .ultraLight: return 200
        case .thin: return 250
        case .light: return 300
        case .regular: return 400
        case .medium: return 500
        case .semibold: return 600
        case .bold: return 700
        case .heavy: return 800
        case .black: return 900
        default: return 400
        }
    }

    private static func instance(_ postScript: String, size: CGFloat, axes: [NSNumber: CGFloat], key: String) -> NSFont {
        if let font = cache[key] { return font }
        PidgyFontRegistrar.registerBundledFonts()
        guard let base = NSFont(name: postScript, size: size) else { return .systemFont(ofSize: size) }
        let font = NSFont(descriptor: base.fontDescriptor.addingAttributes([.variation: axes]), size: size) ?? base
        cache[key] = font
        return font
    }

    /// Fraunces at the headline's instance: soft, optical size capped at 144.
    static func headline(_ size: CGFloat, weight: CGFloat = 720) -> NSFont {
        let optical = min(144, max(9, size >= 56 ? 144 : size))
        return instance("Fraunces-Regular", size: size,
                        axes: [weightAxis: weight, opticalAxis: optical, softAxis: 100],
                        key: "f-\(size)-\(weight)")
    }

    static func sans(_ size: CGFloat, weight: CGFloat = 400) -> NSFont {
        instance("Geist-Regular", size: size, axes: [weightAxis: weight], key: "g-\(size)-\(weight)")
    }

    static func mono(_ size: CGFloat, weight: CGFloat = 500) -> NSFont {
        instance("GeistMono-Regular", size: size, axes: [weightAxis: weight], key: "m-\(size)-\(weight)")
    }

    static func headlineFont(_ size: CGFloat, weight: CGFloat = 720) -> Font { Font(headline(size, weight: weight) as CTFont) }
    static func sansFont(_ size: CGFloat, weight: CGFloat = 400) -> Font { Font(sans(size, weight: weight) as CTFont) }
    static func monoFont(_ size: CGFloat, weight: CGFloat = 500) -> Font { Font(mono(size, weight: weight) as CTFont) }
}

// MARK: - Photo

/// The bundled backdrop and its frosted twin.
@MainActor
enum BackdropPhoto {
    static let sharp: NSImage? = NSImage(named: "OnboardingBackdrop")

    /// A heavy blur of the photo, rendered once. Blurred at a low
    /// resolution (cheap, and the blur is the point), edges clamped so the
    /// borders don't fade.
    static let blurred: NSImage? = {
        guard let sharp, let cg = sharp.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let width: CGFloat = 720
        let scale = width / CGFloat(cg.width)
        let source = CIImage(cgImage: cg).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = source.extent
        guard let blur = CIFilter(name: "CIGaussianBlur") else { return nil }
        blur.setValue(source.clampedToExtent(), forKey: kCIInputImageKey)
        blur.setValue(16, forKey: kCIInputRadiusKey)
        guard let output = blur.outputImage?.cropped(to: extent),
              let result = CIContext().createCGImage(output, from: extent) else { return nil }
        return NSImage(cgImage: result, size: sharp.size)
    }()

    /// Where an image of `imageSize` lands when aspect-filled into the stage.
    static func fillRect(for imageSize: CGSize, in stage: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return CGRect(origin: .zero, size: stage) }
        let scale = max(stage.width / imageSize.width, stage.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (stage.width - size.width) / 2, y: (stage.height - size.height) / 2,
                      width: size.width, height: size.height)
    }
}

/// The photograph, full screen, with a gentle vignette and a warm darkening
/// toward the edges so glass and cream type stay legible.
struct OnboardingPhotoBackdrop: View {
    let size: CGSize

    var body: some View {
        ZStack {
            Color(hex: 0x1B2213)
            if let photo = BackdropPhoto.sharp {
                let rect = BackdropPhoto.fillRect(for: photo.size, in: size)
                Image(nsImage: photo)
                    .resizable()
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
            Color(hex: 0x1A1208).opacity(0.16)
            RadialGradient(
                colors: [.clear, Color(hex: 0x120C04).opacity(0.5)],
                center: .center,
                startRadius: min(size.width, size.height) * 0.38,
                endRadius: max(size.width, size.height) * 0.72
            )
            LinearGradient(colors: [Color.black.opacity(0.22), .clear], startPoint: .top,
                           endPoint: UnitPoint(x: 0.5, y: 0.35))
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .accessibilityHidden(true)
    }
}

/// A piece of the window's material: the blurred photo aligned to the stage,
/// under the tint. Tabs use it so they match the body exactly.
struct GlassFill: View {
    let stage: CGSize
    let frame: CGRect
    var tint: Double = GlassPalette.tintOpacity

    var body: some View {
        Color.clear
            .frame(width: frame.width, height: frame.height)
            .overlay(alignment: .topLeading) {
                if let image = BackdropPhoto.blurred {
                    let rect = BackdropPhoto.fillRect(for: image.size, in: stage)
                    Image(nsImage: image)
                        .resizable()
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX - frame.minX, y: rect.minY - frame.minY)
                }
            }
            .overlay(GlassPalette.tint.opacity(tint))
            .overlay(LinearGradient(colors: [Color.white.opacity(0.07), .clear], startPoint: .top, endPoint: .bottom))
            .clipped()
    }
}

// MARK: - Window dots

/// macOS red / yellow / green, decorative, top-left of the window.
struct WindowDots: View {
    @ObservedObject var panel: VoicePanel

    private static let colors = [Color(hex: 0xFF5F57), Color(hex: 0xFEBC2E), Color(hex: 0x28C840)]

    var body: some View {
        let shown = min(1, max(0, (panel.height - 120) / 60))
        HStack(spacing: 8) {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .fill(Self.colors[i].opacity(0.92))
                    .frame(width: 11, height: 11)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5))
            }
        }
        .position(x: panel.minX + 22 + 17, y: panel.bottom - panel.height - 27)
        .opacity(shown * panel.opacity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Folder tabs

/// SOURCES / AI / SHORTCUT along the window's top edge. The active tab is
/// joined to the body; the others sit a little behind it, more see-through.
struct GlassTabs: View {
    let layout: OnboardingLayout
    let active: Int?

    private struct Tab { let title: String }
    private static let tabs = [Tab(title: "SOURCES"), Tab(title: "AI"), Tab(title: "SHORTCUT")]
    private static let tracking: CGFloat = 1.38

    private static func width(_ tab: Tab) -> CGFloat {
        40 + CGFloat(tab.title.count) * (6.9 + tracking) - tracking
    }

    var body: some View {
        let xs: [CGFloat] = {
            var x = layout.columnX + 104
            return Self.tabs.map { tab in
                defer { x += Self.width(tab) + 6 }
                return x
            }
        }()
        ZStack(alignment: .topLeading) {
            ForEach(Array(Self.tabs.enumerated()), id: \.offset) { i, tab in
                tabView(tab, x: xs[i], isActive: i == active)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func tabView(_ tab: Tab, x: CGFloat, isActive: Bool) -> some View {
        let height: CGFloat = isActive ? 44 : 38
        // The active tab runs 3 pt into the body to hide its top edge.
        let frame = CGRect(x: x, y: layout.panelTop - height + (isActive ? 3 : 0), width: Self.width(tab), height: height)
        let shape = UnevenRoundedRectangle(topLeadingRadius: 12, bottomLeadingRadius: 0, bottomTrailingRadius: 0,
                                           topTrailingRadius: 12, style: .continuous)
        return ZStack {
            GlassFill(stage: layout.size, frame: frame, tint: isActive ? GlassPalette.tintOpacity : 0.34)
                .clipShape(shape)
            shape.strokeBorder(
                LinearGradient(colors: [Color.white.opacity(isActive ? 0.28 : 0.16), Color.white.opacity(isActive ? 0.16 : 0.1), .clear],
                               startPoint: .top, endPoint: .bottom),
                lineWidth: 1)
            Text(tab.title)
                .font(GlassPalette.mono(11.5, weight: .regular))
                .tracking(Self.tracking)
                .foregroundStyle(GlassPalette.cream.opacity(isActive ? 1 : 0.62))
                .offset(y: isActive ? 1 : 0)
        }
        .frame(width: frame.width, height: frame.height)
        .position(x: frame.midX, y: frame.midY)
    }
}

// MARK: - Window chrome

/// Small monospace caps, left and right, above the headline: a dim label
/// over a bright value.
struct GlassMetaRow: View {
    let left: (String, String)
    let right: (String, String)
    let width: CGFloat

    var body: some View {
        HStack(alignment: .top) {
            column(left, alignment: .leading)
            Spacer(minLength: 16)
            column(right, alignment: .trailing)
        }
        .font(GlassPalette.mono(11.5, weight: .regular))
        .tracking(1.4)
        .lineLimit(1)
        .frame(width: width)
        .animation(.easeOut(duration: 0.2), value: left.0 + left.1 + right.0 + right.1)
        .accessibilityHidden(true)
    }

    private func column(_ pair: (String, String), alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(pair.0).foregroundStyle(GlassPalette.cream.opacity(0.78))
            Text(pair.1).foregroundStyle(GlassPalette.cream)
        }
        .contentTransition(.opacity)
    }
}

/// A dotted hairline.
struct DottedRule: View {
    let width: CGFloat

    var body: some View {
        Path { p in
            p.move(to: CGPoint(x: 0, y: 0.5))
            p.addLine(to: CGPoint(x: width, y: 0.5))
        }
        .stroke(GlassPalette.cream.opacity(0.35), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [0.1, 3.4]))
        .frame(width: width, height: 1)
        .accessibilityHidden(true)
    }
}

/// A thin rule with a small four-point star in the middle.
struct OrnamentRule: View {
    let width: CGFloat

    var body: some View {
        HStack(spacing: 16) {
            Rectangle().fill(GlassPalette.cream.opacity(0.4)).frame(height: 1)
            StarShape()
                .fill(GlassPalette.cream)
                .frame(width: 14, height: 14)
            Rectangle().fill(GlassPalette.cream.opacity(0.4)).frame(height: 1)
        }
        .frame(width: width)
        .accessibilityHidden(true)
    }
}

private struct StarShape: Shape {
    func path(in rect: CGRect) -> Path {
        // The prototype's 24-unit star: M12 1 l2.6 8.4 L23 12 l-8.4 2.6 L12 23 l-2.6-8.4 L1 12 l8.4-2.6 z
        let k = rect.width / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * k, y: rect.minY + y * k) }
        var path = Path()
        path.move(to: p(12, 1))
        for point in [p(14.6, 9.4), p(23, 12), p(14.6, 14.6), p(12, 23), p(9.4, 14.6), p(1, 12), p(9.4, 9.4)] {
            path.addLine(to: point)
        }
        path.closeSubpath()
        return path
    }
}

// MARK: - Tiles

extension View {
    /// A frosted glass tile over the window.
    func glassTile(cornerRadius: CGFloat, raised: Bool = false) -> some View {
        background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(raised ? GlassPalette.tileRaised : GlassPalette.tile)
        )
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(GlassPalette.tileStroke, lineWidth: 1)
        )
    }
}
