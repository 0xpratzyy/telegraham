import Foundation

/// Where each agent keeps its history. Injectable so tests can point at a
/// temp directory; `current()` honors CLAUDE_CONFIG_DIR / CODEX_HOME.
struct AgentSessionLocations: Sendable {
    let claudeConfigDir: URL
    let claudeDesktopSessionsDir: URL
    let codexHome: URL

    var claudeProjectsDir: URL { claudeConfigDir.appendingPathComponent("projects", isDirectory: true) }
    var codexSessionsDir: URL { codexHome.appendingPathComponent("sessions", isDirectory: true) }
    var codexIndexFile: URL { codexHome.appendingPathComponent("session_index.jsonl") }

    static func current(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentSessionLocations {
        func dir(_ key: String, fallback: String) -> URL {
            if let value = environment[key], !value.isEmpty {
                return URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true)
            }
            return home.appendingPathComponent(fallback, isDirectory: true)
        }
        return AgentSessionLocations(
            claudeConfigDir: dir("CLAUDE_CONFIG_DIR", fallback: ".claude"),
            claudeDesktopSessionsDir: home.appendingPathComponent(
                "Library/Application Support/Claude/claude-code-sessions", isDirectory: true
            ),
            codexHome: dir("CODEX_HOME", fallback: ".codex")
        )
    }

    func watchedDirectories(for agent: AgentSessionKind) -> [URL] {
        switch agent {
        case .claudeCode: return [claudeProjectsDir, claudeDesktopSessionsDir]
        case .codex: return [codexSessionsDir, codexHome]
        }
    }
}

struct AgentSessionFile: Sendable, Equatable {
    let agent: AgentSessionKind
    let url: URL
    let size: Int64
    let modified: Date

    /// Changes whenever the file is appended to or rewritten.
    var signature: String { "\(Int64(modified.timeIntervalSince1970 * 1000))|\(size)" }
    var path: String { url.path }

    /// Id guess from the filename; the record's own id wins when present.
    var fileSessionID: String {
        let base = url.deletingPathExtension().lastPathComponent
        guard agent == .codex, base.hasPrefix("rollout-") else { return base }
        // rollout-2026-11-28T12-39-48-<uuid>: the uuid is the last 36 chars.
        return base.count >= 36 ? String(base.suffix(36)) : base
    }

    /// A file written to a moment ago may still be mid-turn: its trailing
    /// agent text isn't final yet and the file must be re-read later.
    func isSettled(now: Date, window: TimeInterval = AgentSessionScanner.settleWindow) -> Bool {
        now.timeIntervalSince(modified) >= window
    }
}

enum AgentSessionScanner {
    static let settleWindow: TimeInterval = 60
    static let activeWindow: TimeInterval = 14 * 24 * 3600

    static func discover(agent: AgentSessionKind, locations: AgentSessionLocations) -> [AgentSessionFile] {
        let root = agent == .claudeCode ? locations.claudeProjectsDir : locations.codexSessionsDir
        let fm = FileManager.default
        guard let walker = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var files: [AgentSessionFile] = []
        for case let url as URL in walker {
            guard url.pathExtension == "jsonl" else { continue }
            if agent == .codex, !url.lastPathComponent.hasPrefix("rollout-") { continue }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate else { continue }
            files.append(AgentSessionFile(
                agent: agent, url: url, size: Int64(values.fileSize ?? 0), modified: modified
            ))
        }
        return files
    }

    /// Files that are new or changed since the stored signatures, newest
    /// first. A file never seen before is only taken when active within the
    /// last 14 days, which is also what bounds the very first sync.
    static func plan(
        files: [AgentSessionFile],
        knownSignatures: [String: String],
        now: Date = Date(),
        limit: Int = 400
    ) -> [AgentSessionFile] {
        let cutoff = now.addingTimeInterval(-activeWindow)
        return files
            .filter { file in
                if let known = knownSignatures[file.path] { return known != file.signature }
                return file.modified >= cutoff
            }
            .sorted { $0.modified > $1.modified }
            .prefix(limit)
            .map { $0 }
    }

    static func loadDesktopMetas(locations: AgentSessionLocations) -> [String: ClaudeDesktopSessionMeta] {
        guard let walker = FileManager.default.enumerator(
            at: locations.claudeDesktopSessionsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var out: [String: ClaudeDesktopSessionMeta] = [:]
        for case let url as URL in walker {
            guard url.pathExtension == "json", url.lastPathComponent.hasPrefix("local_"),
                  let data = try? Data(contentsOf: url),
                  let meta = ClaudeCodeTranscriptParser.parseDesktopMeta(data) else { continue }
            out[meta.cliSessionID] = meta
        }
        return out
    }
}

/// Persists "path -> signature" so a sync only re-reads files that changed.
/// Held in UserDefaults (injectable suite) as the per-file cursor.
struct AgentSessionStateStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String

    init(agent: AgentSessionKind, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.key = "pidgy.agentSessions.\(agent.rawValue).fileSignatures.v1"
    }

    func signatures() -> [String: String] {
        defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    func commit(_ files: [AgentSessionFile]) {
        guard !files.isEmpty else { return }
        var current = signatures()
        for file in files { current[file.path] = file.signature }
        defaults.set(current, forKey: key)
    }

    func reset() { defaults.removeObject(forKey: key) }
}

/// One adapter per agent over the shared `SourceAdapter` pipeline. It serves
/// a fixed, pre-planned list of changed session files: `listConversations`
/// parses them, `fetchMessages` hands back the parsed turns. The sync cursor
/// is the per-file signature store, advanced by the caller only after the
/// coordinator has saved the import.
final class AgentSessionAdapter: SourceAdapter, @unchecked Sendable {
    let source: IntegrationSource
    let capabilities = SourceCapabilities.readOnly

    private let agent: AgentSessionKind
    private let files: [AgentSessionFile]
    private let locations: AgentSessionLocations
    private let ownerName: String
    private let now: Date
    private let lock = NSLock()
    private var parsed: [String: ParsedAgentSession] = [:]

    init(
        agent: AgentSessionKind,
        files: [AgentSessionFile],
        locations: AgentSessionLocations,
        ownerName: String = AgentSessionAdapter.defaultOwnerName(),
        now: Date = Date()
    ) {
        self.agent = agent
        self.source = agent.source
        self.files = files
        self.locations = locations
        self.ownerName = ownerName
        self.now = now
    }

    static func defaultOwnerName() -> String {
        let name = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Me" : name
    }

    func currentAccount() async throws -> ExternalSourceAccount {
        // [ME] in the extraction prompt is the account's display name, so it
        // is the person, not "Claude Code".
        ExternalSourceAccount(externalID: AgentSessionKind.accountExternalID, displayName: ownerName, email: nil)
    }

    func listConversations(cursor: SyncCursor?, limit: Int) async throws -> ConversationPage {
        guard cursor == nil else { return ConversationPage(conversations: [], nextCursor: nil) }
        let desktop = agent == .claudeCode ? AgentSessionScanner.loadDesktopMetas(locations: locations) : [:]
        let index: [String: String] = agent == .codex
            ? ((try? Data(contentsOf: locations.codexIndexFile)).map(CodexRolloutParser.parseThreadIndex) ?? [:])
            : [:]
        var conversations: [CanonicalConversation] = []
        for file in files {
            guard let data = try? Data(contentsOf: file.url) else { continue }
            let settled = file.isSettled(now: now)
            let session: ParsedAgentSession?
            switch agent {
            case .claudeCode:
                session = ClaudeCodeTranscriptParser.parse(
                    data: data,
                    fallbackSessionID: file.fileSessionID,
                    desktop: desktop[file.fileSessionID],
                    includeTrailingReply: settled
                )
            case .codex:
                session = CodexRolloutParser.parse(
                    data: data,
                    fallbackSessionID: file.fileSessionID,
                    threadName: index[file.fileSessionID],
                    includeTrailingReply: settled
                )
            }
            guard let session else { continue }
            lock.lock(); parsed[session.sessionID] = session; lock.unlock()
            conversations.append(Self.conversation(for: session))
        }
        return ConversationPage(conversations: conversations, nextCursor: nil)
    }

    func fetchMessages(
        conversation: CanonicalConversation,
        cursor: SyncCursor?,
        limit: Int
    ) async throws -> MessagePage {
        lock.lock(); let session = parsed[conversation.externalID]; lock.unlock()
        guard let session else { return MessagePage(messages: [], nextCursor: nil) }
        return MessagePage(
            messages: Self.messages(for: session, conversation: conversation, ownerName: ownerName).suffix(max(1, limit)).map { $0 },
            nextCursor: nil
        )
    }

    static func conversation(for session: ParsedAgentSession) -> CanonicalConversation {
        let accountID = session.agent.accountID
        return CanonicalConversation(
            id: CanonicalID.conversation(source: session.agent.source, accountID: accountID, externalID: session.sessionID),
            accountID: accountID,
            source: session.agent.source,
            externalID: session.sessionID,
            kind: .thread,
            title: session.displayTitle,
            updatedAt: session.lastActivity,
            isArchived: session.isArchived
        )
    }

    static func messages(
        for session: ParsedAgentSession,
        conversation: CanonicalConversation,
        ownerName: String
    ) -> [CanonicalMessage] {
        session.messages.map { message in
            CanonicalMessage(
                id: CanonicalID.message(source: session.agent.source, conversationID: conversation.id, externalID: message.id),
                conversationID: conversation.id,
                source: session.agent.source,
                externalID: message.id,
                threadRootID: nil,
                // The user's sender id must equal the account external id:
                // that is how [ME] is recognised across sources.
                senderExternalID: message.isFromUser ? AgentSessionKind.accountExternalID : "agent",
                senderName: message.isFromUser ? ownerName : session.agent.agentName,
                subject: nil,
                date: message.date,
                text: message.text,
                isOutgoing: message.isFromUser
            )
        }
    }
}
