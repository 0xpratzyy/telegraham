//
//  OnboardingAgentIcons.swift
//  Pidgy
//
//  The real Claude and ChatGPT app icons, read from the user's own
//  installed apps at runtime (never bundled). Setup shows them for the
//  "Agents" source and the AI engine; if neither app is installed the
//  caller falls back to its generic mark.
//

import AppKit
import SwiftUI

@MainActor
enum AgentAppIcons {
    private static var cache: [LocalAgentKind: NSImage?] = [:]

    private static func bundleName(_ kind: LocalAgentKind) -> String {
        kind == .claudeCode ? "Claude" : "ChatGPT"
    }

    static func icon(for kind: LocalAgentKind) -> NSImage? {
        if let cached = cache[kind] { return cached }
        let name = bundleName(kind)
        let candidates = ["/Applications/\(name).app",
                          NSHomeDirectory() + "/Applications/\(name).app"]
        let image = candidates.first { FileManager.default.fileExists(atPath: $0) }
            .map { NSWorkspace.shared.icon(forFile: $0) }
        cache[kind] = .some(image)
        return image
    }

    static var anyInstalled: Bool {
        LocalAgentKind.allCases.contains { icon(for: $0) != nil }
    }
}

/// Claude and ChatGPT overlapping, tilted a little either way. A missing
/// app simply isn't drawn. `size` is the tile mark's edge (the prototype's
/// 46 × 40 pair at 40).
struct AgentIconPair: View {
    let size: CGFloat

    var body: some View {
        let k = size / 40
        let claude = AgentAppIcons.icon(for: .claudeCode)
        let codex = AgentAppIcons.icon(for: .codex)
        ZStack {
            if let claude {
                Image(nsImage: claude).resizable().interpolation(.high)
                    .frame(width: 30 * k, height: 30 * k)
                    .rotationEffect(.degrees(-8))
                    .position(x: 15 * k + (codex == nil ? 8 * k : 0), y: 15 * k + (codex == nil ? 5 * k : 0))
            }
            if let codex {
                Image(nsImage: codex).resizable().interpolation(.high)
                    .frame(width: 30 * k, height: 30 * k)
                    .rotationEffect(.degrees(8))
                    .position(x: 31 * k - (claude == nil ? 8 * k : 0), y: 25 * k - (claude == nil ? 5 * k : 0))
            }
        }
        .frame(width: 46 * k, height: 40 * k)
    }
}
