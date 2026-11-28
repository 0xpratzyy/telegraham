import Foundation

/// The two coding agents Pidgy can read local session history from.
enum AgentSessionKind: String, CaseIterable, Sendable {
    case claudeCode
    case codex

    var source: MessageSourceKind {
        switch self {
        case .claudeCode: return .claudeCode
        case .codex: return .codex
        }
    }

    init?(source: MessageSourceKind) {
        switch source {
        case .claudeCode: self = .claudeCode
        case .codex: self = .codex
        default: return nil
        }
    }

    /// Sender name shown on the agent's replies.
    var agentName: String {
        switch self {
        case .claudeCode: return "Claude"
        case .codex: return "Codex"
        }
    }

    /// Local sessions have no login; one synthetic account per agent.
    static let accountExternalID = "this-mac"

    var accountID: String {
        CanonicalID.account(source: source, externalID: Self.accountExternalID)
    }

    /// The shell command that resumes a session.
    func resumeCommand(sessionID: String) -> String {
        switch self {
        case .claudeCode: return "claude --resume \(sessionID)"
        case .codex: return "codex resume \(sessionID)"
        }
    }
}

/// One kept turn-edge of a session: a human ask, or the agent's final reply
/// of a turn. Tool calls, tool results and thinking never reach this type.
struct ParsedAgentMessage: Equatable, Sendable {
    let id: String
    let isFromUser: Bool
    let text: String
    let date: Date
}

struct ParsedAgentSession: Equatable, Sendable {
    let agent: AgentSessionKind
    let sessionID: String
    let cwd: String?
    let gitBranch: String?
    /// Best title the agent/app gave the thread (nil -> derive from first ask).
    let title: String?
    let isArchived: Bool
    let createdAt: Date?
    let lastActivity: Date?
    let messages: [ParsedAgentMessage]

    var projectName: String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }

    var firstAsk: String? { messages.first(where: \.isFromUser)?.text }

    /// "<title> · <project>" so two sessions with similar asks stay distinguishable.
    var displayTitle: String {
        let base: String
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            base = AgentText.truncate(title, limit: 80)
        } else if let firstAsk {
            base = AgentText.truncate(firstAsk, limit: 80)
        } else {
            base = "\(agent.source.displayName) session"
        }
        guard let projectName else { return base }
        return "\(base) · \(projectName)"
    }
}

/// Metadata from the Claude desktop app's session JSON (optional).
struct ClaudeDesktopSessionMeta: Equatable, Sendable {
    let cliSessionID: String
    let title: String?
    let cwd: String?
    let isArchived: Bool
    let lastActivityAt: Date?
    let isScheduled: Bool
}

enum AgentText {
    static func truncate(_ value: String, limit: Int) -> String {
        let collapsed = value
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()

    static func date(from value: Any?) -> Date? {
        if let string = value as? String {
            return isoFractional.date(from: string) ?? isoPlain.date(from: string)
        }
        if let number = value as? Double {
            // Epoch milliseconds in the desktop app's metadata.
            return Date(timeIntervalSince1970: number > 1e11 ? number / 1000 : number)
        }
        return nil
    }
}

/// Groups kept messages into turns: a human ask plus the LAST agent text
/// before the next human ask. Everything an agent says mid-turn is progress
/// narration; only the final text of a turn is what it actually reported.
struct AgentTurnBuilder {
    private struct Turn {
        var user: ParsedAgentMessage
        var reply: ParsedAgentMessage?
    }
    private var turns: [Turn] = []

    var isEmpty: Bool { turns.isEmpty }

    mutating func addUser(id: String?, text: String, date: Date) {
        let stable = id?.isEmpty == false ? id! : "turn-\(turns.count)"
        turns.append(Turn(user: ParsedAgentMessage(id: stable, isFromUser: true, text: text, date: date), reply: nil))
    }

    mutating func addAgentText(text: String, date: Date) {
        guard !turns.isEmpty else { return }
        // The reply id is keyed on the turn, not the record, so a reply that
        // gets superseded within the turn keeps one stable message identity.
        let turnID = turns[turns.count - 1].user.id
        turns[turns.count - 1].reply = ParsedAgentMessage(
            id: "reply:\(turnID)", isFromUser: false, text: text, date: date
        )
    }

    /// `includeTrailingReply: false` drops the last turn's reply, used while a
    /// file is still being written and that text may not be final.
    func messages(includeTrailingReply: Bool = true) -> [ParsedAgentMessage] {
        var out: [ParsedAgentMessage] = []
        for (index, turn) in turns.enumerated() {
            out.append(turn.user)
            if let reply = turn.reply, includeTrailingReply || index < turns.count - 1 {
                out.append(reply)
            }
        }
        return out
    }
}
