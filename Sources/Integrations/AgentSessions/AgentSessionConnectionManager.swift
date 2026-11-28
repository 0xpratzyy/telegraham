import Foundation

/// Local, auth-free connections for Claude Code and Codex: "connect" is just
/// "enable". Enabled agents are watched on disk and synced through the shared
/// `SourceSyncCoordinator`, so their sessions become canonical conversations
/// the existing fact pipeline reads like any other chat.
@MainActor
final class AgentSessionConnectionManager: ObservableObject {
    static let shared = AgentSessionConnectionManager()

    @Published private(set) var syncing: Set<AgentSessionKind> = []
    @Published private(set) var statusMessage: [AgentSessionKind: String] = [:]
    @Published private(set) var lastSyncAt: [AgentSessionKind: Date] = [:]

    private let defaults: UserDefaults
    private var watchers: [AgentSessionKind: AgentSessionWatcher] = [:]
    private var fallbackTimer: Timer?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func enabledKey(_ agent: AgentSessionKind) -> String {
        "pidgy.agentSessions.\(agent.rawValue).enabled"
    }

    func isEnabled(_ agent: AgentSessionKind) -> Bool {
        defaults.bool(forKey: enabledKey(agent))
    }

    /// Whether the agent has ever written history on this Mac.
    func isInstalled(_ agent: AgentSessionKind, locations: AgentSessionLocations = .current()) -> Bool {
        let dir = agent == .claudeCode ? locations.claudeProjectsDir : locations.codexSessionsDir
        return FileManager.default.fileExists(atPath: dir.path)
    }

    /// Called at launch through `IntegrationConnectionStore.load()`.
    func restore() {
        for agent in AgentSessionKind.allCases where isEnabled(agent) {
            startWatching(agent)
            Task { await sync(agent) }
        }
    }

    func setEnabled(_ agent: AgentSessionKind, _ enabled: Bool) async {
        defaults.set(enabled, forKey: enabledKey(agent))
        objectWillChange.send()
        if enabled {
            let ownerName = AgentSessionAdapter.defaultOwnerName()
            let account = SourceAccount(
                id: agent.accountID,
                source: agent.source,
                externalID: AgentSessionKind.accountExternalID,
                displayName: ownerName,
                email: nil,
                connectedAt: Date(),
                lastSyncedAt: nil
            )
            try? await DatabaseManager.shared.upsertSourceAccount(account)
            await IntegrationConnectionStore.shared.load()
            startWatching(agent)
            await sync(agent)
        } else {
            watchers[agent]?.stop()
            watchers[agent] = nil
            statusMessage[agent] = nil
            await IntegrationConnectionStore.shared.load()
        }
    }

    func sync(_ agent: AgentSessionKind, locations: AgentSessionLocations = .current()) async {
        guard isEnabled(agent), !syncing.contains(agent) else { return }
        syncing.insert(agent)
        defer { syncing.remove(agent) }

        let store = AgentSessionStateStore(agent: agent, defaults: defaults)
        do {
            let now = Date()
            let (plan, archived) = await Task.detached(priority: .utility) { () -> ([AgentSessionFile], [String: Bool]) in
                let files = AgentSessionScanner.discover(agent: agent, locations: locations)
                let plan = AgentSessionScanner.plan(files: files, knownSignatures: store.signatures(), now: now)
                var archived: [String: Bool] = [:]
                if agent == .claudeCode {
                    for meta in AgentSessionScanner.loadDesktopMetas(locations: locations).values {
                        let id = CanonicalID.conversation(
                            source: .claudeCode, accountID: agent.accountID, externalID: meta.cliSessionID
                        )
                        archived[id] = meta.isArchived
                    }
                }
                return (plan, archived)
            }.value

            var summary = "Up to date"
            if !plan.isEmpty {
                let adapter = AgentSessionAdapter(agent: agent, files: plan, locations: locations, now: now)
                let result = try await SourceSyncCoordinator.shared.sync(
                    adapter: adapter,
                    conversationLimit: 400,
                    messageLimit: 400,
                    maxConversations: 400
                )
                // The cursor only advances once the import is saved, and only
                // for files that have stopped changing: a file still being
                // written keeps its old signature so the next sync re-reads
                // it with its final turn.
                store.commit(plan.filter { $0.isSettled(now: now) })
                summary = "Read \(result.messages) messages from \(result.conversations) sessions"
            }
            // Archive state lives in desktop metadata, not the transcript, so
            // it is re-applied on every pass.
            try await DatabaseManager.shared.setSourceConversationsArchived(archived)
            await IntegrationConnectionStore.shared.load()
            lastSyncAt[agent] = Date()
            statusMessage[agent] = summary
            if !plan.isEmpty { FactExtractionCoordinator.shared.triggerPass() }
            if plan.contains(where: { !$0.isSettled(now: now) }) {
                // Re-read the files that were still being written once they
                // have gone quiet, so a turn's final reply isn't missed.
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64((AgentSessionScanner.settleWindow + 10) * 1_000_000_000))
                    await self?.sync(agent)
                }
            }
        } catch {
            statusMessage[agent] = error.localizedDescription
        }
    }

    private func startWatching(_ agent: AgentSessionKind) {
        guard watchers[agent] == nil else { return }
        let locations = AgentSessionLocations.current()
        let watcher = AgentSessionWatcher(directories: locations.watchedDirectories(for: agent)) { [weak self] in
            Task { @MainActor in await self?.sync(agent) }
        }
        watcher.start()
        watchers[agent] = watcher
        // A turn that is still being written when the last event fires would
        // otherwise wait for the next write; a slow sweep also covers
        // directories that did not exist when watching began.
        if fallbackTimer == nil {
            fallbackTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    for agent in AgentSessionKind.allCases where self.isEnabled(agent) {
                        await self.sync(agent)
                    }
                }
            }
        }
    }
}
