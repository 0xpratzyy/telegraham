import Foundation

/// Runs every Pidgy AI call through the user's own Claude Code or Codex CLI.
/// Text in, text out — the prompts already ask for JSON where a caller needs
/// it, and the existing tolerant parsers read the reply.
final class LocalAgentProvider: AIProvider, @unchecked Sendable {
    let agent: LocalAgentKind
    private let binary: URL
    private let fastModel: String?
    private let smartModel: String?
    private let gate: LocalAgentGate

    init(
        agent: LocalAgentKind,
        binary: URL,
        fastModel: String? = nil,
        smartModel: String? = nil,
        gate: LocalAgentGate = .shared
    ) {
        self.agent = agent
        self.binary = binary
        self.fastModel = fastModel
        self.smartModel = smartModel
        self.gate = gate
    }

    /// Display label for the model a request kind runs on.
    func modelLabel(for kind: AIRequestKind) -> String {
        model(for: kind) ?? "\(agent.displayName) default"
    }

    // MARK: - AIProvider

    func summarize(messages: [MessageSnippet], prompt: String) async throws -> String {
        let snippets = MessageSnippet.truncateToTokenBudget(messages)
        return try await answer(systemPrompt: prompt, userMessage: SummaryPrompt.userMessage(snippets: snippets), kind: .summary)
    }

    func answer(systemPrompt: String, userMessage: String) async throws -> String {
        try await answer(systemPrompt: systemPrompt, userMessage: userMessage, kind: .answerEngine)
    }

    func answer(systemPrompt: String, userMessage: String, kind: AIRequestKind) async throws -> String {
        let interactive = Self.isInteractive(kind)
        let model = model(for: kind)
        let startedAt = Date()
        do {
            let reply = try await gate.run(interactive: interactive) { [self] in
                switch agent {
                case .claudeCode:
                    return try await runClaude(system: systemPrompt, user: userMessage, model: model, kind: kind)
                case .codex:
                    return try await runCodex(system: systemPrompt, user: userMessage, model: model, kind: kind)
                }
            }
            try Task.checkCancellation()
            await AIUsageStore.shared.record(provider: agent.usageProvider, model: model ?? agent.displayName,
                                             requestKind: kind, usage: reply.usage)
            LocalAITraceRecorder.shared.record(
                provider: agent.rawValue, model: model ?? "default", runName: kind.rawValue,
                systemPrompt: systemPrompt, userMessage: userMessage,
                startedAt: startedAt, completedAt: Date(), response: reply.text, error: nil,
                inputTokens: reply.usage?.inputTokens, outputTokens: reply.usage?.outputTokens, costUSD: nil,
                chatId: nil
            )
            return reply.text
        } catch {
            if !(error is CancellationError) {
                PidgyTelemetry.captureAIFailure(provider: agent.rawValue, model: model ?? "default",
                                                runName: kind.rawValue, errorClass: Self.errorClass(error))
            }
            throw error
        }
    }

    func semanticSearch(query: String, messages: [MessageSnippet]) async throws -> [SemanticSearchResultDTO] {
        let snippets = MessageSnippet.truncateToTokenBudget(messages)
        let response = try await answer(
            systemPrompt: SemanticSearchPrompt.systemPrompt,
            userMessage: SemanticSearchPrompt.userMessage(query: query, snippets: snippets),
            kind: .semanticSearch
        )
        return try JSONExtractor.parseJSON(response)
    }

    func planQuery(query: String, activeFilter: QueryScope, deterministicSpec: QuerySpec) async throws -> QueryPlannerResultDTO {
        let response = try await answer(
            systemPrompt: QueryPlanningPrompt.systemPrompt,
            userMessage: QueryPlanningPrompt.userMessage(query: query, activeFilter: activeFilter, deterministicSpec: deterministicSpec),
            kind: .queryPlanning
        )
        return try JSONExtractor.parseJSON(response)
    }

    func extractPersonProfile(personName: String, messages: [MessageSnippet]) async throws -> String {
        guard !messages.isEmpty else { return "" }
        let response = try await answer(
            systemPrompt: PersonProfilePrompt.systemPrompt,
            userMessage: PersonProfilePrompt.userMessage(personName: personName, snippets: messages),
            kind: .personProfile
        )
        return response.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testConnection() async throws -> Bool {
        _ = try await answer(systemPrompt: "Reply with OK.", userMessage: "ping", kind: .answerEngine)
        return true
    }

    // MARK: - Routing

    static func isInteractive(_ kind: AIRequestKind) -> Bool {
        switch kind {
        case .answerEngine, .queryPlanning, .predictiveSearch, .semanticSearch, .followUpSuggestion:
            return true
        default:
            return false
        }
    }

    private func model(for kind: AIRequestKind) -> String? {
        switch kind {
        case .answerEngine, .summary, .followUpSuggestion:
            return smartModel
        default:
            return fastModel
        }
    }

    private static func errorClass(_ error: Error) -> String {
        switch error {
        case AIError.rateLimited: return "usage_limit"
        case is LocalAgentProcessError: return "timeout"
        case AIError.httpError(let code, _): return "exit_\(code)"
        default: return "agent"
        }
    }

    struct Reply: Sendable {
        let text: String
        let usage: AIProviderUsage?
    }

    // MARK: - Claude Code

    private func runClaude(system: String, user: String, model: String?, kind: AIRequestKind) async throws -> Reply {
        var arguments = [
            "-p",
            "--output-format", "json",
            "--tools", "",
            "--disable-slash-commands",
            "--no-session-persistence",
            "--strict-mcp-config",
            "--setting-sources", "",
            "--settings", #"{"disableAllHooks":true}"#,
            "--system-prompt", system,
        ]
        if let model { arguments += ["--model", model] }
        let result = try await LocalAgentProcess.run(
            executable: binary,
            arguments: arguments,
            stdin: Data(user.utf8),
            environment: LocalAgentLocator.environment(for: binary),
            workingDirectory: LocalAgentLocator.workingDirectory,
            timeout: Self.isInteractive(kind) ? 120 : 240
        )
        return try Self.parseClaude(result)
    }

    static func parseClaude(_ result: LocalAgentProcessResult) throws -> Reply {
        let stderr = String(decoding: result.stderr, as: UTF8.self)
        guard let json = (try? JSONSerialization.jsonObject(with: result.stdout)) as? [String: Any] else {
            let message = stderr.isEmpty ? String(decoding: result.stdout, as: UTF8.self) : stderr
            if Self.looksLikeUsageLimit(message) { throw AIError.rateLimited(retryAfter: Self.resetInterval(in: message)) }
            throw AIError.httpError(Int(result.status), Self.trimmed(message))
        }
        let text = json["result"] as? String ?? ""
        if json["is_error"] as? Bool == true {
            let status = json["api_error_status"] as? Int
            if status == 429 || Self.looksLikeUsageLimit(text) {
                throw AIError.rateLimited(retryAfter: Self.resetInterval(in: text))
            }
            throw AIError.httpError(status ?? Int(result.status), Self.trimmed(text.isEmpty ? stderr : text))
        }
        var usage: AIProviderUsage?
        if let raw = json["usage"] as? [String: Any] {
            let cacheRead = Self.int(raw["cache_read_input_tokens"])
            let input = Self.int(raw["input_tokens"]) + cacheRead + Self.int(raw["cache_creation_input_tokens"])
            let output = Self.int(raw["output_tokens"])
            if input > 0 || output > 0 {
                usage = AIProviderUsage(inputTokens: input, outputTokens: output, cachedInputTokens: cacheRead)
            }
        }
        return Reply(text: text, usage: usage)
    }

    // MARK: - Codex

    private func runCodex(system: String, user: String, model: String?, kind: AIRequestKind) async throws -> Reply {
        let outFile = LocalAgentLocator.workingDirectory
            .appendingPathComponent("codex-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: outFile) }
        let effort = Self.isInteractive(kind) || kind == .summary ? "medium" : "low"
        var arguments = [
            "exec",
            "--ephemeral",
            "--skip-git-repo-check",
            "--ignore-user-config",
            "--ignore-rules",
            "-s", "read-only",
            "--color", "never",
            "--json",
            "-c", "model_reasoning_effort=\"\(effort)\"",
            "-o", outFile.path,
        ]
        if let model { arguments += ["-m", model] }
        arguments.append("-")
        let prompt = """
        <instructions>
        \(system)
        </instructions>

        Do not run commands or use tools. Answer directly from the text below.

        \(user)
        """
        let result = try await LocalAgentProcess.run(
            executable: binary,
            arguments: arguments,
            stdin: Data(prompt.utf8),
            environment: LocalAgentLocator.environment(for: binary),
            workingDirectory: LocalAgentLocator.workingDirectory,
            timeout: Self.isInteractive(kind) ? 150 : 300
        )
        let lastMessage = (try? String(contentsOf: outFile, encoding: .utf8)) ?? ""
        return try Self.parseCodex(result, lastMessage: lastMessage)
    }

    static func parseCodex(_ result: LocalAgentProcessResult, lastMessage: String) throws -> Reply {
        var usage: AIProviderUsage?
        var failure: String?
        var agentText: String?
        for line in String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard let event = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            switch type {
            case "turn.completed":
                if let raw = event["usage"] as? [String: Any] {
                    let input = int(raw["input_tokens"])
                    let output = int(raw["output_tokens"]) + int(raw["reasoning_output_tokens"])
                    usage = AIProviderUsage(inputTokens: input, outputTokens: output,
                                            cachedInputTokens: int(raw["cached_input_tokens"]))
                }
            case "turn.failed":
                failure = ((event["error"] as? [String: Any])?["message"] as? String) ?? failure ?? "Codex failed."
            case "error":
                failure = (event["message"] as? String) ?? failure
            case "item.completed":
                if let item = event["item"] as? [String: Any], item["type"] as? String == "agent_message",
                   let text = item["text"] as? String {
                    agentText = text
                }
            default:
                continue
            }
        }
        let text = lastMessage.isEmpty ? (agentText ?? "") : lastMessage
        if let failure, text.isEmpty {
            if looksLikeUsageLimit(failure) { throw AIError.rateLimited(retryAfter: resetInterval(in: failure)) }
            throw AIError.httpError(Int(result.status), trimmed(failure))
        }
        guard result.status == 0 || !text.isEmpty else {
            let stderr = String(decoding: result.stderr, as: UTF8.self)
            if looksLikeUsageLimit(stderr) { throw AIError.rateLimited(retryAfter: resetInterval(in: stderr)) }
            throw AIError.httpError(Int(result.status), trimmed(stderr))
        }
        return Reply(text: text, usage: usage)
    }

    // MARK: - Helpers

    /// Classifies the CLI's own error text (not model output).
    static func looksLikeUsageLimit(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("usage limit") || lower.contains("rate limit") || lower.contains("rate_limit")
            || lower.contains("limit reached") || lower.contains("hit your limit") || lower.contains("429")
    }

    /// Claude has reported resets as "…limit reached|<unix epoch>".
    static func resetInterval(in message: String) -> TimeInterval? {
        guard let last = message.split(separator: "|").last,
              let epoch = TimeInterval(last.trimmingCharacters(in: .whitespacesAndNewlines)),
              epoch > 1_000_000_000 else { return nil }
        let interval = epoch - Date().timeIntervalSince1970
        return interval > 0 ? interval : nil
    }

    private static func trimmed(_ message: String) -> String {
        String(message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
    }

    private static func int(_ raw: Any?) -> Int {
        switch raw {
        case let value as Int: return value
        case let value as NSNumber: return value.intValue
        case let value as String: return Int(value) ?? 0
        default: return 0
        }
    }
}
