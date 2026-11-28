import Foundation

/// Messaging and mailbox providers supported by Pidgy's unified inbox.
enum MessageSourceKind: String, Equatable, Sendable, Codable, CaseIterable, Identifiable {
    case telegram
    case gmail
    case slack
    case whatsapp
    case x
    /// Local coding-agent sessions read from disk (no account, no auth).
    case claudeCode = "claude_code"
    case codex

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .telegram: return "Telegram"
        case .gmail: return "Gmail"
        case .slack: return "Slack"
        case .whatsapp: return "WhatsApp"
        case .x: return "X"
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        }
    }

    var systemImage: String {
        switch self {
        case .telegram: return "paperplane.fill"
        case .gmail: return "envelope.fill"
        case .slack: return "number"
        case .whatsapp: return "bubble.left.and.bubble.right.fill"
        case .x: return "xmark"
        case .claudeCode: return "terminal.fill"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        }
    }
}
