import Foundation
import SwiftUI
import CryptoKit

/// Central AI service manager. Owns the current provider, manages configuration,
/// and exposes high-level AI operations that combine TelegramService data with AI.
///
/// The only engines are the user's own local coding agents (Claude Code or
/// Codex). Pidgy stores no AI credential: it runs the CLI the user already
/// signed in to, so every call rides their existing subscription.
@MainActor
final class AIService: ObservableObject {
    @Published var isConfigured = false
    @Published var providerType: AIProviderConfig.ProviderType = .none
    @Published private(set) var providerModel: String = ""
    /// What Pidgy found on this Mac for each agent. Refreshed on launch and
    /// whenever the AI engine card or onboarding asks.
    @Published private(set) var engineStatuses: [LocalAgentKind: LocalAgentStatus] = [:]
    @Published private(set) var isCheckingEngines = false
    private(set) var provider: AIProvider = NoAIProvider()
    let queryRouter: QueryRouter
    /// False for the test initializer: tests never spawn the real CLIs or
    /// write the engine choice into the shared defaults domain.
    private let probesEngines: Bool

    init() {
        self.queryRouter = QueryRouter(aiProvider: NoAIProvider())
        self.probesEngines = true
        LegacyAICredentialCleanup.runOnce()
        loadConfiguration()
    }

    init(
        testingProvider: AIProvider,
        providerType: AIProviderConfig.ProviderType = .claudeCode,
        providerModel: String = "test-model",
        isConfigured: Bool = true
    ) {
        self.queryRouter = QueryRouter(aiProvider: testingProvider)
        self.probesEngines = false
        self.provider = testingProvider
        self.providerType = providerType
        self.providerModel = providerModel
        self.isConfigured = isConfigured
    }

    // MARK: - Configuration

    var selectedAgent: LocalAgentKind? { providerType.agent }

    /// Switch the engine. `.none` turns AI off. Activation is synchronous
    /// when the CLI is in a well-known place; otherwise the login-shell lookup
    /// finishes it shortly after.
    func configure(type: AIProviderConfig.ProviderType, persist: Bool = true) {
        if persist {
            if let agent = type.agent {
                LocalAgentSettings.selectedEngine = agent
            } else {
                LocalAgentSettings.isDisabled = true
            }
        }
        guard let agent = type.agent else {
            clearConfigurationState()
            return
        }
        if let binary = LocalAgentLocator.locateQuickly(agent) {
            activate(agent, binary: binary)
        } else {
            clearConfigurationState()
            Task { [weak self] in
                guard let binary = await LocalAgentLocator.locate(agent) else { return }
                guard let self, LocalAgentSettings.selectedEngine == agent || !persist else { return }
                self.activate(agent, binary: binary)
            }
        }
    }

    /// Re-read models after the user edits them in Preferences.
    func reloadEngine() {
        guard let agent = selectedAgent else { return }
        configure(type: agent.providerType, persist: false)
    }

    private func activate(_ agent: LocalAgentKind, binary: URL) {
        let local = LocalAgentProvider(
            agent: agent,
            binary: binary,
            fastModel: LocalAgentSettings.fastModel(for: agent),
            smartModel: LocalAgentSettings.smartModel(for: agent)
        )
        provider = local
        queryRouter.updateProvider(local)
        providerType = agent.providerType
        providerModel = local.modelLabel(for: .answerEngine)
        isConfigured = true
    }

    /// Probe both CLIs (installed? signed in?). On first launch with no
    /// choice made, picks the first ready engine — Claude Code, then Codex.
    @discardableResult
    func refreshEngineStatus() async -> [LocalAgentKind: LocalAgentStatus] {
        guard probesEngines else { return engineStatuses }
        isCheckingEngines = true
        defer { isCheckingEngines = false }
        async let claude = LocalAgentStatusProbe.status(of: .claudeCode)
        async let codex = LocalAgentStatusProbe.status(of: .codex)
        let statuses = await [LocalAgentKind.claudeCode: claude, .codex: codex]
        engineStatuses = statuses
        if !isConfigured, LocalAgentSettings.selectedEngine == nil, !LocalAgentSettings.isDisabled,
           let ready = LocalAgentKind.allCases.first(where: { statuses[$0]?.isReady == true }) {
            configure(type: ready.providerType)
        } else if let agent = selectedAgent, !isConfigured, statuses[agent]?.isInstalled == true {
            configure(type: agent.providerType, persist: false)
        }
        return statuses
    }

    #if DEBUG
    /// Deterministic onboarding snapshots: pretend these engines were found.
    func previewEngines(_ statuses: [LocalAgentKind: LocalAgentStatus], selected: LocalAgentKind?) {
        engineStatuses = statuses
        if let selected {
            providerType = selected.providerType
            isConfigured = true
        }
    }
    #endif

    /// The engine paused itself because the subscription hit its usage
    /// limit; nil when running normally.
    func usageLimitPausedUntil() async -> Date? {
        guard let until = await LocalAgentGate.shared.pausedUntil, until > Date() else { return nil }
        return until
    }

    // MARK: - High-Level AI Operations

    /// Every AI entry point checks this once up front, so a missing engine
    /// fails fast with a clear error instead of a confusing provider one.
    func requireEngine() throws {
        guard isConfigured else { throw AIError.providerNotConfigured }
    }

    func semanticSearch(query: String, messages: [TGMessage]) async throws -> [SemanticSearchResult] {
        try requireEngine()
        let snippets = MessageSnippet.fromMessages(messages)
        guard !snippets.isEmpty else { return [] }
        let dtos = try await provider.semanticSearch(query: query, messages: snippets)
        return dtos.map {
            SemanticSearchResult(
                chatId: $0.chatId,
                chatTitle: $0.chatName,
                reason: $0.reason,
                relevance: $0.relevance == "high" ? .high : .medium,
                matchingMessages: $0.matchingMessages ?? []
            )
        }
    }

    /// Suggested-reply chips for the reply-queue detail pane.
    /// Returns up to 3 short reply options the user can copy or
    /// click-to-send. Uses the existing `summarize` provider entry
    /// point with a focused prompt rather than introducing a new
    /// AIProvider method — same call shape, just parsed differently.
    func suggestReplies(chatTitle: String, messages: [TGMessage], myUserId: Int64) async throws -> [String] {
        try requireEngine()
        let snippets = conversationSnippets(messages: messages, chatTitle: chatTitle, myUserId: myUserId)
        guard !snippets.isEmpty else { return [] }
        // Context layer: draft in the user's own voice when we have a profile.
        let voiceBlock = (await VoiceProfileService.shared.currentProfile())
            .map { "\n\nMatch THIS user's writing voice (style only — don't copy past content):\n\($0)" } ?? ""
        let prompt = """
        You are helping a user (marked [ME] in the transcript) draft \
        a reply to the latest message in this chat. Read the recent \
        conversation, then suggest exactly 3 short reply options the \
        user could send. Each option must be ONE LINE, at most 18 \
        words, plain text only (no markdown, no quotes, no numbering, \
        no leading dash). Output the 3 options separated by newlines, \
        nothing else.\(voiceBlock)
        """
        let response = try await provider.summarize(messages: snippets, prompt: prompt)
        let lines = response
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-*•\"' ")) }
            .filter { !$0.isEmpty }
        return Array(lines.prefix(3))
    }

    /// Passthrough for surfaces that build their own snippets (topic
    /// catch-up, deep-summary synthesis), so every provider call still goes
    /// through the engine check.
    func summarizeSnippets(_ snippets: [MessageSnippet], prompt: String) async throws -> String {
        try requireEngine()
        return try await provider.summarize(messages: snippets, prompt: prompt)
    }

    /// Catch-up summary for a quiet group — what the user missed in
    /// the last week or so. Used by the reply-queue detail pane's
    /// "Catch me up" action on QUIET items.
    func catchUpSummary(chatTitle: String, messages: [TGMessage], myUserId: Int64) async throws -> String {
        try requireEngine()
        let snippets = conversationSnippets(messages: messages, chatTitle: chatTitle, myUserId: myUserId)
        guard !snippets.isEmpty else { return "" }
        let prompt = """
        Summarize the recent activity in this group chat for a user \
        who has been quiet. Write 2-3 short sentences capturing the \
        main topics, any open questions, and whose turn it is to \
        respond. Plain text only. No bullet points.
        """
        return try await provider.summarize(messages: snippets, prompt: prompt)
    }

    /// A compact dashboard gist for a Gmail thread. The detail pane deliberately
    /// does not reproduce the message body: Gmail remains the source of truth for
    /// full content, while Pidgy explains only why the email matters.
    func emailSummary(
        subject: String,
        sender: String,
        messages: [TGMessage],
        myUserId: Int64
    ) async throws -> String {
        try requireEngine()
        let snippets = conversationSnippets(messages: messages, chatTitle: subject, myUserId: myUserId)
        guard !snippets.isEmpty else { return "" }
        let prompt = """
        Summarize this email thread from \(sender) in 2-3 short sentences, at most 75 words. \
        Explain the main point, why it matters, and exactly what response or action is needed. \
        Paraphrase instead of copying the email. Never include verification codes, URLs, \
        signatures, legal footers, tracking text, or quoted message history. Plain text only.
        """
        return try await provider.summarize(messages: snippets, prompt: prompt)
    }

    /// Context layer (#48): extract facts from a chat's NEW messages, folding in
    /// its current open loops so the model can also CLOSE the ones the new
    /// messages answered. Runs through the generic `summarize` escape hatch
    /// (instructions + open loops in the system prompt, transcript as the
    /// rendered messages) so no per-provider structured-output plumbing is
    /// needed. Returns drafts to upsert + fingerprints to invalidate.
    func extractFacts(
        chat: TGChat,
        newMessages: [TGMessage],
        contextMessages: [TGMessage] = [],
        openLoops: [Fact],
        myUserId: Int64,
        myUser: TGUser?
    ) async throws -> FactExtractionResult {
        try requireEngine()
        let snippets = conversationSnippets(messages: newMessages, chatTitle: chat.title, myUserId: myUserId)
        let contextSnippets = conversationSnippets(messages: contextMessages, chatTitle: chat.title, myUserId: myUserId)
        guard !snippets.isEmpty else {
            return FactExtractionResult(drafts: [], resolvedFingerprints: [])
        }
        // Message bodies are fenced in the transcript; the standing clause makes
        // fenced text data-not-instructions (extraction output steers loop
        // CLOSING, so this prompt gets the same injection posture as the rest).
        let systemPrompt = FactExtractionPrompt.systemPrompt + FactExtractionPrompt.contextBlock(
            myName: myUser?.firstName ?? "Me",
            myUsername: myUser?.username,
            chatTitle: chat.title,
            chatType: FactExtractionPrompt.chatTypeLabel(
                sourceKind: chat.source.kind,
                fallback: chat.chatType.displayName
            ),
            sourceKind: chat.source.kind,
            openLoops: openLoops
        ) + PromptSafety.untrustedContentClause
        // Numbered transcript so the model cites each loop's source by [N] (exact
        // provenance), via the answer() escape hatch instead of summarize's render.
        // Already-processed context rides along unnumbered so a tiny window
        // (one terse ping) isn't judged blind.
        let transcript = FactExtractionPrompt.numberedTranscript(snippets: snippets, context: contextSnippets)
        let requestKey = factExtractionRequestKey(
            systemPrompt: systemPrompt,
            transcript: transcript
        )
        let response: String
        if let cached = await DatabaseManager.shared.factExtractionCachedResponse(requestKey: requestKey) {
            response = cached
        } else {
            response = try await provider.answer(
                systemPrompt: systemPrompt,
                userMessage: transcript,
                kind: .factExtraction
            )
            // Save the successful provider reply BEFORE parsing. A malformed
            // reply or a later SQLite failure then retries locally instead of
            // issuing the identical paid request after a pass/app restart.
            await DatabaseManager.shared.saveFactExtractionResponse(
                response,
                requestKey: requestKey,
                chatId: chat.id
            )
        }
        // validFrom fallback for a snippet with no date — parse() prefers each
        // fact's CITED message date.
        let newest = newMessages.max(by: { $0.date < $1.date })
        var result = try FactExtractionParser.parse(
            response,
            chatId: chat.id,
            openLoops: openLoops,
            validFrom: newest?.date ?? Date(),
            messages: snippets
        )
        // Capture the chat title on each fact so projections don't depend on the
        // live chat list being fully loaded (which showed "Chat <id>").
        let chatTitle = chat.title
        result.drafts = result.drafts.map { var d = $0; d.sourceChatTitle = chatTitle; return d }
        if chat.source.kind == .gmail {
            // Model output is not sufficient authority to promote machine
            // mail into Pidgy. OTP/login/marketing facts are rejected before
            // they ever reach Reply Queue or Tasks.
            result.drafts = GmailEligibilityPolicy.eligibleDrafts(
                result.drafts,
                messages: newMessages,
                chat: chat
            )
            let existingSources = Set(result.drafts
                .filter { $0.predicate == .iOwe && $0.loopKind == .action }
                .map(\.sourceMessageId))
            let fallbacks = GmailActionFallback
                .drafts(messages: newMessages, chat: chat)
                .filter { !existingSources.contains($0.sourceMessageId) }
            result.drafts.append(contentsOf: GmailEligibilityPolicy.eligibleDrafts(
                fallbacks,
                messages: newMessages,
                chat: chat
            ))
            result.drafts = GmailTaskCanonicalization.coalesced(result.drafts)
        } else if chat.source.kind == .slack {
            result.drafts = SlackTriagePolicy.enhancedDrafts(
                result.drafts,
                messages: newMessages,
                chat: chat
            )
        }
        return result
    }

    private func factExtractionRequestKey(systemPrompt: String, transcript: String) -> String {
        let material = [
            "fact-extraction-response-v1",
            providerType.rawValue,
            providerModel,
            systemPrompt,
            transcript
        ].joined(separator: "\n\u{241E}\n")
        return SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// Entity memory (M1): fold a chat's NEW messages into its rolling summary.
    /// Old summary + new messages → updated summary; cost stays O(new
    /// messages) and the summary compounds instead of being recomputed.
    func foldChatSummary(
        chat: TGChat,
        oldSummary: String?,
        newMessages: [TGMessage],
        myUserId: Int64,
        myUser: TGUser?
    ) async throws -> String {
        try requireEngine()
        // Cap the fold input — a deep catch-up pass can consume hundreds of
        // messages; the newest ~60 carry the state, older ones were either in
        // the old summary's window or belong to history.
        let bounded = Array(newMessages.suffix(60))
        let snippets = conversationSnippets(messages: bounded, chatTitle: chat.title, myUserId: myUserId)
        guard !snippets.isEmpty else { return oldSummary ?? "" }
        let transcript = snippets
            .map { "\($0.senderFirstName): \(PromptSafety.fence($0.text))" }
            .joined(separator: "\n")
        let system = SummaryFoldPrompt.systemPrompt + PromptSafety.untrustedContentClause
        let folded = try await provider.answer(
            systemPrompt: system,
            userMessage: SummaryFoldPrompt.userMessage(
                chatTitle: chat.title,
                chatType: chat.chatType.displayName,
                myName: myUser?.firstName ?? "Me",
                oldSummary: oldSummary,
                transcript: transcript
            ),
            // .summary, NOT .factExtraction: the fold returns prose, and
            // .factExtraction membership in jsonOnlyKinds forced json_object
            // mode onto it — the model then emitted a JSON array of lines,
            // which was stored raw and rendered raw ("[ \"…\", \"…\" ]" in
            // the chat detail panel). The kind was only borrowed for its
            // model routing; metering as summary is also more honest. Note
            // this moves folds from the 3.1 extraction pin to the managed
            // default (3.5-flash-lite) — acceptable per the routing comment,
            // which already contemplates summaries on lite.
            kind: .summary
        )
        return Self.unwrapProse(folded)
    }

    /// Deterministic format normalization for prose endpoints. Even with
    /// json_object mode off, a model occasionally volunteers a JSON wrapper
    /// around prose — {"summary": "…"} and a bare array of lines have both
    /// shipped to screen verbatim. Unwrapping a wrapper is parsing, not a
    /// post-AI judgment: it never alters words, only sheds packaging.
    nonisolated static func unwrapProse(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
              let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else { return raw }
        if let array = parsed as? [String] {
            let joined = array.map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return joined.isEmpty ? raw : joined
        }
        if let object = parsed as? [String: Any] {
            // Single string value (any key: "summary", "profile", "text").
            let strings = object.values.compactMap { $0 as? String }
            if strings.count == 1, let only = strings.first,
               !only.trimmingCharacters(in: .whitespaces).isEmpty {
                return only.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return raw
    }

    /// Fact-grounded answer engine (#48 search). Retrieves the user's open-loop
    /// and durable facts, then asks the model the question over them — a sharp,
    /// cited answer in the question's own language. Validated offline at 98%
    /// good / 100% grounded across English/Hinglish/Hindi/Spanish.
    /// (Semantic message recall is a planned follow-up.)
    func answerQuestion(_ query: String, history: [(role: String, text: String)] = []) async throws -> String {
        try requireEngine()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let openLoops = await DatabaseManager.shared.loadOpenFacts(limit: 250)
        let durable = await DatabaseManager.shared.loadDurableFacts(limit: 50)

        // Relevance-first payload: sending the ENTIRE store every call was
        // ~10-12k input tokens (and again per follow-up). Deterministic token
        // match against the conversation ranks query-relevant items first,
        // then hard caps trim the tail. Recall stays safe: unmatched items
        // still ride along up to the cap, so "who owes me money" (no name
        // tokens) sees everything it did before.
        let convoText = ([trimmed] + history.suffix(4).map(\.text)).joined(separator: " ").lowercased()
        let tokens = Set(convoText.split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 3 }.map(String.init))

        // Rolling chat summaries give the "what's going on with X" narrative
        // context that atomic facts can't answer. Recency alone missed quiet
        // people — union the entity-title MATCHES with the recent set so
        // "whats up with vibhu" finds Vibhu's summary wherever it sits.
        let matchedSummaries = await DatabaseManager.shared.loadChatSummaries(matching: Array(tokens), limit: 6)
        let recentSummaries = await DatabaseManager.shared.loadRecentChatSummaries(limit: 20)
        var seenSummaryIds = Set<Int64>()
        let summaries = (matchedSummaries + recentSummaries).filter { seenSummaryIds.insert($0.id).inserted }
        func matches(_ hay: String...) -> Bool {
            guard !tokens.isEmpty else { return false }
            let joined = hay.joined(separator: " ").lowercased()
            return tokens.contains { joined.contains($0) }
        }
        func prioritized<T>(_ items: [T], cap: Int, isMatch: (T) -> Bool) -> [T] {
            let matched = items.filter(isMatch)
            let rest = items.filter { !isMatch($0) }
            return Array((matched + rest).prefix(cap))
        }
        let loops = prioritized(openLoops, cap: 100) { matches($0.subjectEntity, $0.sourceChatTitle) }
        let facts = prioritized(durable, cap: 30) { matches($0.subjectEntity, $0.sourceChatTitle) }
        let sums = prioritized(summaries, cap: 8) { matches($0.entityTitle) }

        return try await provider.answer(
            systemPrompt: AnswerPrompt.systemPrompt,
            userMessage: AnswerPrompt.userMessage(query: trimmed, openLoops: loops, durable: facts, summaries: sums, history: history),
            kind: .answerEngine
        )
    }

    /// One-time backfill (#48): classify existing open i_owe loops as a quick
    /// "reply" vs an "action" that takes work — the loop_kind that splits the
    /// Reply queue from Tasks. Returns id → kind for the ones it could classify.
    func classifyLoops(_ facts: [Fact]) async throws -> [Int64: LoopKind] {
        try requireEngine()
        guard !facts.isEmpty else { return [:] }
        let items = facts.map { LoopClassificationItem(id: $0.id, text: $0.action.isEmpty ? $0.objectText : $0.action) }
        return try await classifyLoopItems(items)
    }

    func classifyLoopItems(_ items: [LoopClassificationItem]) async throws -> [Int64: LoopKind] {
        try requireEngine()
        guard !items.isEmpty else { return [:] }
        return try await classifyLoopsWithTextProvider(items)
    }

    private func classifyLoopsWithTextProvider(
        _ items: [LoopClassificationItem]
    ) async throws -> [Int64: LoopKind] {
        let lines = items.map { "\($0.id): \($0.text)" }.joined(separator: "\n")
        let system = """
        You classify a user's open to-dos. For EACH item decide:
        - "reply" = the user can close it by just sending a message now (answer a question, confirm, share a quick detail).
        - "action" = it needs real work or time first (build/fix something, pay, prepare or send a deliverable, review, chase someone).
        Return EXACTLY one JSON object: {"items":[{"id":<number>,"kind":"reply"|"action"}, ...]}. Classify every id. Output ONLY the JSON.
        """
        let response = try await provider.answer(systemPrompt: system, userMessage: "ITEMS:\n\(lines)", kind: .loopClassification)
        // Unparseable must THROW, not return [:] — the backfill treats a thrown
        // error as "retry next pass"; a silent empty result would mark the
        // backfill done with 0/N classified and never retry that session.
        guard let dto: LoopKindClassificationDTO = try? JSONExtractor.parseJSON(response) else {
            throw FactExtractionError.unparseableResponse
        }
        var result: [Int64: LoopKind] = [:]
        for item in dto.items ?? [] where item.id != 0 {
            if let kind = LoopKind(rawValue: item.kind.lowercased()) { result[item.id] = kind }
        }
        return result
    }

    /// Extract a compiled-truth profile for a single person. Messages
    /// can span multiple chats — chat title is per-message rather than
    /// per-call. Caller is responsible for caching; this just runs the
    /// LLM round-trip.
    func extractPersonProfile(
        personName: String,
        messages: [TGMessage],
        myUserId: Int64,
        chatTitleResolver: (Int64) -> String
    ) async throws -> String {
        try requireEngine()
        let snippets: [MessageSnippet] = messages
            .sorted { $0.date > $1.date }
            .compactMap { msg in
                guard let text = msg.textContent, !text.isEmpty else { return nil }
                let isMe: Bool
                if msg.isOutgoing {
                    isMe = true
                } else if case .user(let uid) = msg.senderId, myUserId > 0 {
                    isMe = uid == myUserId
                } else {
                    isMe = false
                }
                let name = isMe ? "[ME]" : (msg.senderName?.split(separator: " ").first.map(String.init) ?? "Unknown")
                return MessageSnippet(
                    messageId: msg.id,
                    senderFirstName: name,
                    text: text,
                    relativeTimestamp: msg.relativeDate,
                    chatId: msg.chatId,
                    chatName: chatTitleResolver(msg.chatId)
                )
            }
        guard !snippets.isEmpty else { return "" }
        return try await provider.extractPersonProfile(
            personName: personName,
            messages: snippets
        )
    }

    /// Build the user's own voice profile from a sample of their outgoing
    /// messages. Reuses the generic `summarize` path with a style-only prompt;
    /// returns "" (or "Not enough messages yet.") when the sample is too thin.
    func extractVoiceProfile(outgoingMessages: [DatabaseManager.MessageRecord]) async throws -> String {
        try requireEngine()
        let snippets: [MessageSnippet] = outgoingMessages.compactMap { record in
            guard let text = record.textContent,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return MessageSnippet(
                messageId: record.id,
                senderFirstName: "[ME]",
                text: text,
                relativeTimestamp: "",
                chatId: record.chatId,
                chatName: ""
            )
        }
        guard snippets.count >= 15 else { return "" }
        return try await provider.summarize(messages: snippets, prompt: VoiceProfilePrompt.systemPrompt)
    }

    private func conversationSnippets(messages: [TGMessage], chatTitle: String, myUserId: Int64) -> [MessageSnippet] {
        messages
            .sorted { $0.date < $1.date }
            .compactMap { msg -> MessageSnippet? in
            guard let text = msg.textContent, !text.isEmpty else { return nil }
            let isMe: Bool
            if msg.isOutgoing {
                isMe = true
            } else if case .user(let uid) = msg.senderId, myUserId > 0 {
                isMe = uid == myUserId
            } else {
                isMe = false
            }
            let name = isMe ? "[ME]" : (msg.senderName?.split(separator: " ").first.map(String.init) ?? "Unknown")
            return MessageSnippet(
                messageId: msg.id,
                senderFirstName: name,
                text: text,
                relativeTimestamp: msg.relativeDate,
                chatId: msg.chatId,
                chatName: chatTitle,
                date: msg.date
            )
        }
    }

    /// Validates AI provider connection by making a minimal test request.
    func testConnection() async throws -> Bool {
        return try await provider.testConnection()
    }

    func loadUsageOverview() async -> AIUsageOverview {
        await AIUsageStore.shared.loadOverview()
    }

    // MARK: - Persistence

    private func loadConfiguration() {
        guard !LocalAgentSettings.isDisabled else { return }
        if let agent = LocalAgentSettings.selectedEngine {
            configure(type: agent.providerType, persist: false)
            return
        }
        // No choice yet: use whichever CLI is installed (Claude Code first).
        // `refreshEngineStatus()` later confirms it is signed in.
        if let agent = LocalAgentKind.allCases.first(where: { LocalAgentLocator.locateQuickly($0) != nil }) {
            configure(type: agent.providerType, persist: false)
        }
    }

    func clearConfigurationState() {
        provider = NoAIProvider()
        queryRouter.updateProvider(provider)
        providerType = .none
        providerModel = ""
        isConfigured = false
    }
}

/// Classifier input for open-loop reply/action splitting.
struct LoopClassificationItem: Encodable, Sendable {
    let id: Int64
    let text: String
}

/// One-time wipe of every AI credential older builds stored (API keys,
/// BYOK endpoints, ChatGPT plan tokens, TypeSafe key). AI now runs only
/// through the user's local Claude Code / Codex sign-in.
enum LegacyAICredentialCleanup {
    private static let doneKey = "pidgy.ai.legacyCredentialsCleared.v1"

    static let legacyKeys: [KeychainManager.Key] = [
        .aiApiKeyOpenAI, .aiApiKeyClaude, .aiApiKeyTypeSafe,
        .aiModelOpenAI, .aiModelClaude, .aiModelChatGPT, .aiBaseURLOpenAI,
        .aiApiKey, .aiModel, .chatGPTAccounts, .chatGPTHostID,
        .aiProviderType, .gmailClientId,
    ]

    static func runOnce() {
        guard !UserDefaults.standard.bool(forKey: doneKey) else { return }
        for key in legacyKeys { try? KeychainManager.delete(for: key) }
        UserDefaults.standard.set(true, forKey: doneKey)
    }
}
