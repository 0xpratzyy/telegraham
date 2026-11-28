import Foundation

/// Splits JSONL bytes into decoded top-level objects, skipping blank or
/// malformed lines. The on-disk formats are undocumented and change between
/// releases, so every field read below is optional.
enum AgentJSONL {
    static func records(from data: Data) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for slice in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(slice)),
                  let dict = object as? [String: Any] else { continue }
            out.append(dict)
        }
        return out
    }
}

/// Removes the harness-injected wrappers that show up in "user" text but were
/// never typed by the human.
enum AgentHumanText {
    /// A turn that starts with one of these is CLI/harness chatter.
    private static let noisePrefixes = [
        "<command-name>", "<command-message>", "<command-args>",
        "<local-command-stdout>", "<local-command-stderr>", "<local-command-caveat>",
        "<system-reminder>", "[Request interrupted", "Caveat: The messages below were generated",
        "<bash-input>", "<bash-stdout>", "<bash-stderr>", "<task-notification>"
    ]
    /// Codex injects these as `user` messages before the real ask.
    private static let codexInjectedPrefixes = [
        "<environment_context>", "<user_instructions>", "# AGENTS.md", "<INSTRUCTIONS>",
        "<permissions", "<collaboration_mode>", "<turn_aborted>", "<skill>"
    ]

    static func claudeHuman(_ raw: String) -> String? {
        let text = stripReminderBlocks(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if noisePrefixes.contains(where: { text.hasPrefix($0) }) { return nil }
        return text
    }

    static func codexHuman(_ raw: String) -> String? {
        let text = stripReminderBlocks(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if codexInjectedPrefixes.contains(where: { text.hasPrefix($0) }) { return nil }
        return text
    }

    static func agentText(_ raw: String) -> String? {
        let text = stripReminderBlocks(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Drops inline `<system-reminder>…</system-reminder>` blocks that ride
    /// along with otherwise genuine text.
    private static func stripReminderBlocks(_ value: String) -> String {
        guard value.contains("<system-reminder>") else { return value }
        var result = value
        while let open = result.range(of: "<system-reminder>"),
              let close = result.range(of: "</system-reminder>", range: open.upperBound..<result.endIndex) {
            result.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return result
    }
}

enum ClaudeCodeTranscriptParser {
    /// Entry points that are Pidgy's own AI calls or programmatic print-mode runs.
    static let excludedEntrypoints: Set<String> = ["pidgy", "sdk-cli"]

    /// Returns nil for excluded (Pidgy/SDK), scheduled, or empty sessions.
    static func parse(
        data: Data,
        fallbackSessionID: String,
        desktop: ClaudeDesktopSessionMeta? = nil,
        includeTrailingReply: Bool = true
    ) -> ParsedAgentSession? {
        if desktop?.isScheduled == true { return nil }

        var builder = AgentTurnBuilder()
        var sessionID = fallbackSessionID
        var cwd: String?
        var branch: String?
        var customTitle: String?
        var aiTitle: String?
        var first: Date?
        var last: Date?

        for record in AgentJSONL.records(from: data) {
            if let entry = record["entrypoint"] as? String, excludedEntrypoints.contains(entry) {
                return nil
            }
            let type = record["type"] as? String
            if let id = record["sessionId"] as? String, !id.isEmpty { sessionID = id }
            if type == "custom-title", let t = record["customTitle"] as? String { customTitle = t }
            if type == "ai-title", let t = record["aiTitle"] as? String { aiTitle = t }
            guard type == "user" || type == "assistant" else { continue }
            if record["isSidechain"] as? Bool == true { continue }
            if record["isMeta"] as? Bool == true { continue }
            if record["isCompactSummary"] as? Bool == true { continue }
            if cwd == nil, let c = record["cwd"] as? String, !c.isEmpty { cwd = c }
            if branch == nil, let b = record["gitBranch"] as? String, !b.isEmpty { branch = b }
            let date = AgentText.date(from: record["timestamp"]) ?? last ?? Date(timeIntervalSince1970: 0)
            guard let message = record["message"] as? [String: Any] else { continue }

            if type == "user" {
                // A "user" record that carries only tool_result blocks is the
                // tool loop talking, not the human.
                guard let text = userText(from: message["content"]),
                      let human = AgentHumanText.claudeHuman(text) else { continue }
                builder.addUser(id: record["uuid"] as? String, text: human, date: date)
            } else {
                guard let text = assistantText(from: message["content"]),
                      let reply = AgentHumanText.agentText(text) else { continue }
                builder.addAgentText(text: reply, date: date)
            }
            if first == nil { first = date }
            last = date
        }

        let messages = builder.messages(includeTrailingReply: includeTrailingReply)
        guard !messages.isEmpty else { return nil }
        let title = [customTitle, desktop?.title, aiTitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return ParsedAgentSession(
            agent: .claudeCode,
            sessionID: sessionID,
            cwd: cwd ?? desktop?.cwd,
            gitBranch: branch,
            title: title,
            isArchived: desktop?.isArchived ?? false,
            createdAt: first,
            lastActivity: messages.map(\.date).max() ?? last,
            messages: messages
        )
    }

    /// nil when the content has no human-visible text (tool_result only).
    private static func userText(from content: Any?) -> String? {
        if let string = content as? String { return string }
        guard let blocks = content as? [[String: Any]] else { return nil }
        let texts = blocks.compactMap { block -> String? in
            guard block["type"] as? String == "text" else { return nil }
            return block["text"] as? String
        }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    private static func assistantText(from content: Any?) -> String? {
        if let string = content as? String { return string }
        guard let blocks = content as? [[String: Any]] else { return nil }
        let texts = blocks.compactMap { block -> String? in
            guard block["type"] as? String == "text" else { return nil }
            return block["text"] as? String
        }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    static func parseDesktopMeta(_ data: Data) -> ClaudeDesktopSessionMeta? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cli = object["cliSessionId"] as? String, !cli.isEmpty else { return nil }
        let scheduled: Bool
        if let id = object["scheduledTaskId"] as? String { scheduled = !id.isEmpty } else { scheduled = false }
        return ClaudeDesktopSessionMeta(
            cliSessionID: cli,
            title: object["title"] as? String,
            cwd: object["cwd"] as? String,
            isArchived: object["isArchived"] as? Bool ?? false,
            lastActivityAt: AgentText.date(from: object["lastActivityAt"]),
            isScheduled: scheduled
        )
    }
}

enum CodexRolloutParser {
    /// Pidgy's own calls and scripted `codex exec` runs made by other apps —
    /// only sessions a person actually worked in become tasks.
    static let excludedOriginators: Set<String> = ["pidgy", "codex_exec"]

    /// Returns nil for Pidgy-originated, scripted, or empty sessions.
    static func parse(
        data: Data,
        fallbackSessionID: String,
        threadName: String? = nil,
        includeTrailingReply: Bool = true
    ) -> ParsedAgentSession? {
        var builder = AgentTurnBuilder()
        var sessionID = fallbackSessionID
        var cwd: String?
        var branch: String?
        var created: Date?
        var last: Date?

        for record in AgentJSONL.records(from: data) {
            let type = record["type"] as? String
            let payload = record["payload"] as? [String: Any] ?? [:]
            let date = AgentText.date(from: record["timestamp"]) ?? last ?? Date(timeIntervalSince1970: 0)

            if type == "session_meta" {
                if let originator = (payload["originator"] as? String)?.lowercased(),
                   excludedOriginators.contains(originator) { return nil }
                if let id = payload["id"] as? String, !id.isEmpty { sessionID = id }
                if let c = payload["cwd"] as? String, !c.isEmpty { cwd = c }
                if let git = payload["git"] as? [String: Any], let b = git["branch"] as? String { branch = b }
                created = AgentText.date(from: payload["timestamp"]) ?? date
                continue
            }
            guard type == "response_item",
                  payload["type"] as? String == "message",
                  let role = payload["role"] as? String,
                  let blocks = payload["content"] as? [[String: Any]] else { continue }
            let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if role == "user" {
                guard let human = AgentHumanText.codexHuman(text) else { continue }
                builder.addUser(id: nil, text: human, date: date)
            } else if role == "assistant" {
                guard let reply = AgentHumanText.agentText(text) else { continue }
                builder.addAgentText(text: reply, date: date)
            } else {
                continue
            }
            last = date
        }

        let messages = builder.messages(includeTrailingReply: includeTrailingReply)
        guard !messages.isEmpty else { return nil }
        return ParsedAgentSession(
            agent: .codex,
            sessionID: sessionID,
            cwd: cwd,
            gitBranch: branch,
            title: threadName,
            isArchived: false,
            createdAt: created,
            lastActivity: messages.map(\.date).max() ?? last,
            messages: messages
        )
    }

    /// `session_index.jsonl` lines: `{id, thread_name, updated_at}`.
    static func parseThreadIndex(_ data: Data) -> [String: String] {
        var out: [String: String] = [:]
        for record in AgentJSONL.records(from: data) {
            if let id = record["id"] as? String, let name = record["thread_name"] as? String, !name.isEmpty {
                out[id] = name
            }
        }
        return out
    }
}
