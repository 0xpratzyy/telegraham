//
//  OnboardingHero.swift
//  Pidgy
//
//  Setup's controls are five flat tiles that are never replaced, only
//  rearranged: the film's launcher pill becomes "Let's set up Pidgy", then
//  the invite field and its return bead, four source droplets, a QR tile
//  the others melt into, two AI choices, three keycaps that melt back into
//  the launcher, one login card and finally "Open Pidgy". A tile that isn't
//  needed shrinks into a neighbour; one that's needed again buds out of it.
//
//  This file is the pure geometry: given the step and a few facts about
//  the model, where each tile sits and what it shows. Views read it; tests
//  check it fits every screen.
//

import CoreGraphics
import Foundation

/// The facts the geometry depends on, lifted out of the model so layout
/// stays a pure function.
struct HeroInputs: Equatable {
    typealias Source = OnboardingConversationModel.SourceKind
    typealias SourceState = OnboardingConversationModel.SourceState
    typealias Detail = OnboardingConversationModel.SourceDetail

    var step: OnboardingStep
    var detail: Detail?
    var signedIn = false
    var accountLabel: String?
    var sources: [Source] = Source.allCases
    var sourceStates: [Source: SourceState] = [:]
    /// Index into `sources`; `sources.count` means the Continue tile.
    var highlighted = 0
    var aiConfigured = false
    /// Claude Code / Codex as found on this Mac; drives the AI step's tiles.
    var engines: [LocalAgentKind: EngineTile] = [:]
    /// "Claude Code · Max" for the confirmed engine.
    var engineLabel: String?
    /// The film just handed over: the hero still has the launcher's shape.
    var fromFilm = false
    /// ⌘⇧T was pressed: the keycaps melt into the launcher.
    var shortcutPressed = false
    var canSubmit = false
    /// "Open Pidgy" was pressed: everything folds into the light.
    var finishing = false

    var connectedCount: Int { sourceStates.values.filter(\.isConnected).count }
}

struct HeroCell: Identifiable, Equatable {
    enum Kind: Equatable {
        /// The film's launcher pill: search glyph, placeholder, ⌘⇧T.
        case launcher
        case action(title: String, symbol: String?, returnKey: Bool)
        case field(placeholder: String, secure: Bool, monospaced: Bool)
        /// The field's return button.
        case bead
        case source(HeroInputs.Source)
        case qr(HeroInputs.Detail)
        case keycap(String, caption: String?)
        case login
        /// Merged into a neighbour: draws nothing.
        case none
    }

    enum Fill: Equatable { case tile, raised, paper, qr }

    /// Drawn as a plain "G" letterform rather than an SF Symbol.
    static let letterG = "text:G"

    var id: String
    var frame: CGRect
    var kind: Kind
    var radius: CGFloat
    var fill: Fill = .tile
    /// Shrunk to a point inside a neighbour, invisible.
    var collapsed = false

    /// The default action: the one light surface on screen.
    var isProminent: Bool { fill == .paper && !collapsed }
}

struct HeroScene: Equatable {
    var cells: [HeroCell]
    /// The lowest drawn point, labels under droplets included.
    var contentBottom: CGFloat
    /// Centre line for the quiet links under the controls.
    var linkY: CGFloat

    func cell(_ id: String) -> HeroCell? { cells.first { $0.id == id } }
}

enum HeroLayout {
    /// Stable identities: the same five tiles rearranged on every step.
    static let ids = ["hero", "c1", "c2", "c3", "c4", "c5", "c6"]
    static let dropletSide: CGFloat = 76
    static let dropletPitch: CGFloat = 116
    /// Name + status under a droplet.
    static let dropletLabels: CGFloat = 50

    static func sourceID(_ kind: HeroInputs.Source) -> String {
        switch kind {
        case .telegram: return "hero"
        case .slack: return "c2"
        case .gmail: return "c3"
        case .whatsapp: return "c1"
        case .x: return "c5"
        case .agents: return "c6"
        }
    }

    static func scene(_ input: HeroInputs, layout: OnboardingLayout) -> HeroScene {
        let cx = layout.center.x
        let top = layout.controlsTop(splash: input.step == .welcome || input.step == .done)
        let column = layout.innerWidth
        var cells: [String: HeroCell] = [:]
        var bottom = top + 48
        var linkY = top + 92

        func put(_ id: String, _ frame: CGRect, _ kind: HeroCell.Kind, radius: CGFloat, fill: HeroCell.Fill = .tile) {
            cells[id] = HeroCell(id: id, frame: frame, kind: kind, radius: radius, fill: fill)
        }
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
        func cta(_ id: String, _ title: String, width: CGFloat? = nil, y: CGFloat? = nil, symbol: String? = nil) {
            // Hugs its label: 26 in, the text, 16, the 32 pt badge, 8 out.
            let width = width ?? max(150, CGFloat(title.count) * 8.4 + 82)
            put(id, rect(cx - width / 2, y ?? top, width, 48), .action(title: title, symbol: symbol, returnKey: true),
                radius: 24, fill: .paper)
        }
        func choice(_ id: String, _ title: String, symbol: String?, left: Bool, fill: HeroCell.Fill, width: CGFloat = 280) {
            put(id, rect(left ? cx - width - 8 : cx + 8, top, width, 60), .action(title: title, symbol: symbol, returnKey: false),
                radius: 18, fill: fill)
        }
        func field(_ placeholder: String, secure: Bool = false, monospaced: Bool = true) {
            let fieldWidth = min(420, column - 68)
            let left = cx - (fieldWidth + 68) / 2
            put("hero", rect(left, top, fieldWidth, 56), .field(placeholder: placeholder, secure: secure, monospaced: monospaced), radius: 28)
            put("c1", rect(left + fieldWidth + 12, top, 56, 56), .bead, radius: 28, fill: input.canSubmit ? .paper : .tile)
        }

        switch input.step {
        case .welcome:
            if input.fromFilm {
                put("hero", rect(layout.innerX, layout.pillTop, column, layout.pillHeight), .launcher, radius: 30)
            } else {
                cta("hero", "Let’s set up Pidgy")
            }

        case .signIn:
            if input.signedIn {
                cta("hero", "Continue as \(input.accountLabel ?? "me")", width: min(360, column - 40))
            } else {
                choice("hero", "Continue with Google", symbol: HeroCell.letterG, left: true, fill: .paper)
                choice("c1", "Continue with Apple", symbol: "apple.logo", left: false, fill: .tile)
            }
            linkY = top + 96

        case .invite:
            field("PIDGY-XXXXXX")
            linkY = top + 92
        case .telegramPhone:
            field("+1 555 123 4567")
        case .telegramCode:
            field("12345")
        case .telegramPassword:
            field("Two-step password", secure: true, monospaced: false)

        case .sources:
            let count = input.sources.count
            let pitch = min(dropletPitch, (column - 8) / CGFloat(max(1, count)))
            let side = min(dropletSide, pitch - 24)
            let first = cx - pitch * CGFloat(count - 1) / 2
            for (i, kind) in input.sources.enumerated() {
                let mid = first + pitch * CGFloat(i)
                put(sourceID(kind), rect(mid - side / 2, top, side, side), .source(kind), radius: side / 2,
                    fill: i == input.highlighted ? .raised : .tile)
            }
            bottom = top + side + dropletLabels
            if let detail = input.detail {
                // One droplet becomes the code; the rest melt into it.
                let owner = sourceID(detail == .whatsAppQR ? .whatsapp : .telegram)
                let side = layout.qrSide
                let tile = rect(cx - side / 2, top, side, side)
                for id in ids where id != owner {
                    cells[id] = HeroCell(id: id, frame: rect(tile.midX - 11, tile.midY - 11, 22, 22), kind: .none,
                                         radius: 11, fill: .tile, collapsed: true)
                }
                put(owner, tile, .qr(detail), radius: 20, fill: .qr)
                bottom = tile.maxY
                linkY = tile.maxY + 32
            } else if input.connectedCount > 0 {
                let y = top + side + dropletLabels + (layout.isCompact ? 14 : 20)
                put("c4", rect(cx - 90, y, 180, 48), .action(title: "Continue", symbol: nil, returnKey: true),
                    radius: 24, fill: .paper)
                bottom = y + 48
                linkY = y + 48 + 26
            } else {
                linkY = top + side + dropletLabels + 34
            }

        case .intelligence:
            if let current = input.engines.first(where: { $0.value == .inUse })?.key {
                // Already answered: one quiet confirmation, then Continue.
                let id = current == .claudeCode ? "hero" : "c1"
                put(id, rect(cx - 150, top, 300, 60), .action(title: input.engineLabel ?? current.displayName, symbol: "checkmark.circle.fill", returnKey: false),
                    radius: 18, fill: .raised)
                cta("c4", "Continue", width: 180, y: top + 60 + 24)
                bottom = top + 60 + 24 + 48
                linkY = bottom + 30
            } else {
                for (index, kind) in LocalAgentKind.allCases.enumerated() {
                    let tile = input.engines[kind] ?? .checking
                    choice(index == 0 ? "hero" : "c1", tile.title(for: kind), symbol: tile.symbol,
                           left: index == 0, fill: tile == .ready ? .raised : .tile)
                }
                bottom = top + 60
                linkY = top + 96
            }

        case .shortcut:
            if input.shortcutPressed {
                put("hero", rect(layout.innerX, top, column, 60), .launcher, radius: 30)
                bottom = top + 60
            } else {
                let key: CGFloat = 112
                for (i, (id, label, caption)) in [("hero", "⌘", "command"), ("c2", "⇧", "shift"), ("c1", "T", nil)].enumerated() {
                    let mid = cx + CGFloat(i - 1) * 136
                    put(id, rect(mid - key / 2, top, key, key), .keycap(label, caption: caption), radius: 26)
                }
                bottom = top + key + 6
            }
            linkY = top + 164

        case .launchAtLogin:
            put("hero", rect(cx - 240, top, 480, 64), .login, radius: 22)
            bottom = top + 64
            linkY = top + 104

        case .done:
            cta("hero", "Open Pidgy")
            if input.finishing {
                // The button folds into the light under the panel.
                cells["hero"]?.frame = rect(cx - 30, top + 14, 60, 24)
                cells["hero"]?.radius = 12
                cells["hero"]?.collapsed = true
            }
        }

        // Anything left over waits, collapsed, inside the main tile — so it
        // buds from there when a later step needs it.
        let anchor = cells["hero"].map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
            ?? cells.values.first.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
            ?? CGPoint(x: cx, y: top + 26)
        for id in ids where cells[id] == nil {
            cells[id] = HeroCell(id: id, frame: rect(anchor.x - 11, anchor.y - 11, 22, 22), kind: .none,
                                 radius: 11, fill: .tile, collapsed: true)
        }
        return HeroScene(cells: ids.compactMap { cells[$0] }, contentBottom: bottom, linkY: linkY)
    }
}

/// One engine tile on the AI step.
enum EngineTile: Equatable {
    case checking, missing, signedOut, ready, inUse

    init(status: LocalAgentStatus?, inUse: Bool) {
        guard let status else { self = .checking; return }
        if inUse && status.isReady { self = .inUse }
        else if status.isReady { self = .ready }
        else if status.isInstalled { self = .signedOut }
        else { self = .missing }
    }

    func title(for kind: LocalAgentKind) -> String {
        switch self {
        case .checking: return "Looking for \(kind.displayName)…"
        case .missing: return "Get \(kind.displayName)"
        case .signedOut: return "Sign in to \(kind.displayName)"
        case .ready: return "Use \(kind.displayName)"
        case .inUse: return "\(kind.displayName) connected"
        }
    }

    var symbol: String? {
        switch self {
        case .checking: return nil
        case .missing: return "arrow.down.circle"
        case .signedOut: return "terminal"
        case .ready: return "sparkles"
        case .inUse: return "checkmark.circle.fill"
        }
    }
}
