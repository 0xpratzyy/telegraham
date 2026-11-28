//
//  OnboardingFilmView.swift
//  Pidgy
//
//  The night stage and its short film. The desktop dims to night, a flock
//  writes the wordmark and Pidgy lands on it; a line of light draws under
//  the tagline, rises and grows into the voice panel, and the launcher
//  unfolds beneath. Then three real questions — what needs a reply, what
//  did I promise, catch me up — each typed, thought about, answered.
//
//  The film is plain state changed on a cue sheet (the window controller's
//  `playFilm`), so SwiftUI animates it; nothing redraws on a timeline.
//

import AppKit
import SwiftUI

// MARK: - Layout

/// Screen geometry every scene hangs off.
struct OnboardingLayout {
    let size: CGSize
    /// Where the bird flies at the end (the menu bar item), in stage
    /// coordinates. Defaults to the top-right.
    var menuBarPoint: CGPoint

    init(size: CGSize, menuBarPoint: CGPoint? = nil) {
        self.size = size
        self.menuBarPoint = menuBarPoint ?? CGPoint(x: size.width - 262, y: 12)
    }

    var center: CGPoint { CGPoint(x: size.width / 2, y: size.height / 2) }

    /// One column for the panel, the launcher and the answers.
    var columnWidth: CGFloat { max(320, min(720, size.width - 96)) }
    var columnX: CGFloat { (size.width - columnWidth) / 2 }
    var columnMaxX: CGFloat { columnX + columnWidth }

    /// Short screens tighten the vertical rhythm a little.
    var isCompact: Bool { size.height < 760 }

    // The voice panel; its bottom edge carries the light.
    var panelHeight: CGFloat { isCompact ? 140 : 156 }
    var panelTop: CGFloat { min(240, max(112, size.height * 0.18)).rounded() }
    var panelBottom: CGFloat { panelTop + panelHeight }
    /// Pidgy sits on the panel's top edge, toward the right.
    var perch: CGPoint { CGPoint(x: columnMaxX - 84, y: panelTop) }

    // Film
    var pillTop: CGFloat { panelBottom + 28 }
    var pillHeight: CGFloat { 60 }
    var cardsTop: CGFloat { pillTop + pillHeight + 20 }
    var cardHeight: CGFloat { 76 }
    var cardGap: CGFloat { 10 }
    var wordmarkBaseline: CGFloat { (size.height * 0.452).rounded() }
    var taglineCenterY: CGFloat { (size.height * 0.512).rounded() }
    var hairlineY: CGFloat { (size.height * 0.548).rounded() }

    // Setup
    /// Controls sit 40 pt under the light, outside its bloom.
    var controlsTop: CGFloat { panelBottom + (isCompact ? 30 : 40) }
    var qrSide: CGFloat { min(200, max(160, size.height * 0.22)).rounded() }
}

// MARK: - Stage state

@MainActor
final class OnboardingStage: ObservableObject {
    enum Phase { case film, setup }
    @Published var phase: Phase = .film
    /// The desktop's darkness, 0…1.
    @Published var night: Double = 0
    /// The corner controls.
    @Published var chrome: Double = 0
    /// The film ended with the launcher on screen: setup starts from it.
    var handoff = false

    let panel = VoicePanel()
    let light = VoiceLight()
    let film = FilmState()
    let pill = FilmPill()
}

@MainActor
final class FilmState: ObservableObject {
    struct Voice: Equatable {
        let id: Int
        let lines: [VoiceWords.Line]
    }

    enum Cards: Equatable { case replies, promises, digest }

    @Published var flockStart: Date?
    @Published var wordmarkShown = false
    @Published var wordmarkGone = false
    @Published var taglineShown = false
    @Published var pillShown = false
    @Published var voice: Voice?
    @Published var cards: Cards?
    @Published var cardsRevealed = 0
}

/// The launcher's typing, kept apart so each keystroke redraws only the pill.
@MainActor
final class FilmPill: ObservableObject {
    @Published var typed = ""
    @Published var caret = true
    @Published var answered = false
    @Published var pressed = false
}

// MARK: - Script

/// What the film asks and what Pidgy answers.
enum FilmScript {
    struct Vignette {
        let query: String
        let answer: [String]
        let cards: FilmState.Cards
    }

    static let intro = "Ask me anything about your chats."
    static let vignettes: [Vignette] = [
        Vignette(query: "what needs a reply today?",
                 answer: ["Three people are waiting on you.", "Akhil’s invoice has waited longest."], cards: .replies),
        Vignette(query: "what did I promise this week?",
                 answer: ["You made three promises.", "One’s done. Two are due this week."], cards: .promises),
        Vignette(query: "catch me up on #design",
                 answer: ["Design moved fast this week.", "46 messages, three things to know."], cards: .digest)
    ]
    static let typingRate: Double = 26
}

// MARK: - Film view

struct OnboardingFilmView: View {
    @ObservedObject var film: FilmState
    let pill: FilmPill
    let layout: OnboardingLayout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topLeading) {
            OnboardingWordmarkView(film: film, layout: layout)
            if film.pillShown {
                FilmPillView(pill: pill)
                    .frame(width: layout.columnWidth, height: layout.pillHeight)
                    .background(NightPalette.tile.opacity(NightPalette.tileOpacity),
                                in: RoundedRectangle(cornerRadius: 30, style: .continuous))
                    .position(x: layout.center.x, y: layout.pillTop + layout.pillHeight / 2)
                    .transition(.unfold(reduceMotion: reduceMotion))
            }
            if let voice = film.voice {
                VoiceWords(lines: voice.lines, alignment: .leading, delay: 0)
                    .frame(width: layout.columnWidth - 72, alignment: .leading)
                    .id(voice.id)
                    .transition(.voiceExit(reduceMotion: reduceMotion))
                    .position(x: layout.center.x, y: layout.panelTop + (voice.lines.count > 1 ? 74 : 62))
            }
            if let cards = film.cards {
                FilmCardsView(cards: cards, revealed: film.cardsRevealed, layout: layout)
                    .id(cards)
                    .transition(.asymmetric(insertion: .identity, removal: .exitDown(reduceMotion: reduceMotion)))
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

private struct FilmPillView: View {
    @ObservedObject var pill: FilmPill

    var body: some View {
        LauncherPillContent(typed: pill.typed, caret: pill.caret, answered: pill.answered)
            .scaleEffect(pill.pressed ? 0.985 : 1)
    }
}

/// The answers under the launcher: three cards unfolding 0.16 s apart.
private struct FilmCardsView: View {
    let cards: FilmState.Cards
    let revealed: Int
    let layout: OnboardingLayout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch cards {
            case .replies:
                ForEach(0..<3, id: \.self) { i in
                    if i < revealed { row(i) { ReplyRow(index: i) }.transition(.unfold(reduceMotion: reduceMotion)) }
                }
            case .promises:
                ForEach(0..<3, id: \.self) { i in
                    if i < revealed { row(i) { PromiseRow(index: i) }.transition(.unfold(reduceMotion: reduceMotion)) }
                }
            case .digest:
                if revealed > 0 {
                    DigestCard(revealed: revealed)
                        .frame(width: layout.columnWidth, height: 168)
                        .background(NightPalette.tile.opacity(NightPalette.tileOpacity),
                                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .position(x: layout.center.x, y: layout.cardsTop + 84)
                        .transition(.unfold(reduceMotion: reduceMotion))
                }
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
    }

    private func row<Content: View>(_ i: Int, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 36)
            .frame(width: layout.columnWidth, height: layout.cardHeight)
            .background(NightPalette.tile.opacity(NightPalette.tileOpacity),
                        in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .position(x: layout.center.x,
                      y: layout.cardsTop + CGFloat(i) * (layout.cardHeight + layout.cardGap) + layout.cardHeight / 2)
    }
}

private struct ReplyRow: View {
    let index: Int

    private static let rows: [(String, String, String, String, Color, Bool, OnboardingConversationModel.SourceKind)] = [
        ("Akhil Sharma", "did you get a chance to look at the invoice?", "Telegram · 2h", "AS", OnboardingBrand.indigo, false, .telegram),
        ("Priya · #design", "can you send the deck before Thursday’s review?", "Slack · 5h", "P", OnboardingBrand.violet, false, .slack),
        ("Mom", "flight timing confirm karna, 6 baje ki hai na?", "WhatsApp · 1d", "M", OnboardingBrand.peach, true, .whatsapp)
    ]

    var body: some View {
        let row = Self.rows[index]
        HStack(spacing: 16) {
            ZStack {
                Circle().fill(row.4)
                Text(row.3)
                    .font(.custom("Inter", size: 13).weight(.semibold))
                    .foregroundStyle(row.5 ? NightPalette.ink : .white)
            }
            .frame(width: 36, height: 36)
            .overlay(alignment: .bottomTrailing) { SourceBadge(kind: row.6).offset(x: 6, y: 6) }
            VStack(alignment: .leading, spacing: 4) {
                Text(row.0)
                    .font(.custom("Inter", size: 16).weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.95))
                Text(row.1)
                    .font(.custom("Inter", size: 14))
                    .foregroundStyle(Color.white.opacity(0.66))
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            Text(row.2)
                .font(.custom("Inter", size: 12.5).weight(.medium))
                .foregroundStyle(Color.white.opacity(0.5))
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 19)
        }
    }
}

private struct PromiseRow: View {
    let index: Int

    private static let rows: [(String, String, String, Bool)] = [
        ("Reply to the landlord about the lease", "Done · you replied Mon 6:10 pm", "Gmail · Mon", true),
        ("Send Priya the deck by Thursday", "“Sure, I’ll send it before the review” — you, Mon", "Slack · due Thu", false),
        ("Book the Delhi flights", "“Haan, I’ll book them by Friday” — you, Sun", "WhatsApp · Fri", false)
    ]

    var body: some View {
        let row = Self.rows[index]
        HStack(spacing: 16) {
            ZStack {
                if row.3 {
                    Circle().fill(OnboardingBrand.green)
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                } else {
                    Circle().strokeBorder(Color.white.opacity(0.45), lineWidth: 1.6)
                }
            }
            .frame(width: 24, height: 24)
            .padding(.horizontal, 6)
            VStack(alignment: .leading, spacing: 4) {
                Text(row.0)
                    .font(.custom("Inter", size: 16).weight(.semibold))
                    .strikethrough(row.3, color: Color.white.opacity(0.4))
                    .foregroundStyle(Color.white.opacity(row.3 ? 0.55 : 0.95))
                Text(row.1)
                    .font(.custom("Inter", size: 14))
                    .foregroundStyle(row.3 ? OnboardingBrand.green.opacity(0.9) : Color.white.opacity(0.62))
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            Text(row.2)
                .font(.custom("Inter", size: 12.5).weight(.medium))
                .foregroundStyle(Color.white.opacity(0.5))
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 19)
        }
    }
}

private struct DigestCard: View {
    let revealed: Int

    private static let points = [
        "Review moved to Thursday 4 pm; Priya wants the deck Wednesday night.",
        "New palette approved — Arjun is updating the icon set.",
        "Open question: dark mode in v1? The vote closes Friday."
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                SourceMark(kind: .slack, size: 16)
                Text("#design · since Monday")
                    .font(.custom("Inter", size: 12).weight(.semibold))
                    .tracking(0.6)
                    .textCase(.uppercase)
                    .foregroundStyle(Color.white.opacity(0.5))
            }
            ForEach(Array(Self.points.enumerated()), id: \.offset) { i, point in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle().fill(OnboardingBrand.periwinkle).frame(width: 5, height: 5).offset(y: -3)
                    Text(point)
                        .font(.custom("Inter", size: 14.5))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .opacity(i < revealed ? 1 : 0)
                .offset(x: i < revealed ? 0 : 16)
                .animation(.spring(response: 0.4, dampingFraction: 0.9), value: revealed)
            }
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// A source's real mark on a small disc, ringed in the card colour.
private struct SourceBadge: View {
    let kind: OnboardingConversationModel.SourceKind

    var body: some View {
        ZStack {
            Circle().fill(NightPalette.tile)
            switch kind {
            case .telegram, .whatsapp:
                SourceMark(kind: kind, size: 18)
            case .slack, .gmail:
                Circle().fill(Color.white).frame(width: 18, height: 18)
                SourceMark(kind: kind, size: 12)
            }
        }
        .frame(width: 23, height: 23)
    }
}

// MARK: - Root

/// The stage: the night over the desktop, the voice panel and its light,
/// the film or setup in front, and Pidgy above it all.
struct OnboardingRootView: View {
    @ObservedObject var stage: OnboardingStage
    let model: OnboardingConversationModel
    let pigeon: PigeonActor
    let layout: OnboardingLayout
    let onSkip: () -> Void
    /// Click on the night during setup — step out, keep progress.
    let onDismiss: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            NightBackdrop(size: layout.size)
                .opacity(stage.night)
                .contentShape(Rectangle())
                .onTapGesture {
                    if stage.phase == .film { onSkip() } else { onDismiss() }
                }

            VoicePanelView(panel: stage.panel, light: stage.light)

            switch stage.phase {
            case .film:
                OnboardingFilmView(film: stage.film, pill: stage.pill, layout: layout)
            case .setup:
                OnboardingCardView(model: model, layout: layout, light: stage.light, handoffFromFilm: stage.handoff)
            }

            PigeonSprite(pigeon: pigeon)

            StageCorner(stage: stage, onSkip: onSkip, onDismiss: onDismiss)
                .frame(width: layout.size.width, height: layout.size.height, alignment: .topTrailing)
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .environment(\.colorScheme, .dark)
    }
}

/// Skip intro / Finish later and the sound toggle, top right.
private struct StageCorner: View {
    @ObservedObject var stage: OnboardingStage
    @ObservedObject private var sound = OnboardingSound.shared
    let onSkip: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Button(action: stage.phase == .film ? onSkip : onDismiss) {
                Text(stage.phase == .film ? "Skip intro" : "Finish later")
                    .font(.custom("Inter", size: 12).weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .contentTransition(.opacity)
                    .frame(width: 106, height: 30)
                    .background(NightPalette.tile.opacity(0.92), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .help(stage.phase == .film ? "Skip to setup" : "Hide setup and keep your progress")
            .animation(.easeInOut(duration: 0.25), value: stage.phase)

            Button { sound.toggleMute() } label: {
                Image(systemName: sound.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.88))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 30, height: 30)
                    .background(NightPalette.tile.opacity(0.92), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .help(sound.isMuted ? "Turn sound on" : "Mute")
            .accessibilityLabel(sound.isMuted ? "Turn sound on" : "Mute sound")
        }
        .padding(.top, 40)
        .padding(.trailing, 48)
        .opacity(stage.chrome)
    }
}

// MARK: - Transitions

private struct Unfold: ViewModifier {
    let opacity: Double
    let offset: CGFloat
    let scale: CGFloat

    func body(content: Content) -> some View {
        content.scaleEffect(scale, anchor: .top).offset(y: offset).opacity(opacity)
    }
}

extension AnyTransition {
    /// Unfolds downward out of whatever is above it.
    static func unfold(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .modifier(active: Unfold(opacity: 0, offset: -12, scale: 0.97),
                                 identity: Unfold(opacity: 1, offset: 0, scale: 1))
                .animation(.spring(response: 0.35, dampingFraction: 0.85)),
            removal: .exitDown(reduceMotion: false)
        )
    }

    /// Leaves downward, quickly.
    static func exitDown(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .modifier(active: Unfold(opacity: 0, offset: 6, scale: 1), identity: Unfold(opacity: 1, offset: 0, scale: 1))
            .animation(.timingCurve(0.3, 0, 0.2, 1, duration: 0.18))
    }
}
