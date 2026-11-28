import Foundation
import Combine

/// Keychain + UserDefaults persistence for the single connected X account.
/// Kept separate from the manager so tests can exercise rotation handling.
enum XCredentialStore {
    struct Stored: Equatable {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: TimeInterval
        var userId: String
        var username: String?
    }

    static func load() -> Stored? {
        guard let access = try? KeychainManager.retrieve(for: .xAccessToken),
              let userId = try? KeychainManager.retrieve(for: .xUserId),
              !access.isEmpty, !userId.isEmpty else { return nil }
        let refresh = (try? KeychainManager.retrieve(for: .xRefreshToken)).flatMap { $0.isEmpty ? nil : $0 }
        let expiry = (try? KeychainManager.retrieve(for: .xTokenExpiry)).flatMap(Double.init) ?? 0
        let username = (try? KeychainManager.retrieve(for: .xUsername)).flatMap { $0.isEmpty ? nil : $0 }
        return Stored(accessToken: access, refreshToken: refresh, expiresAt: expiry, userId: userId, username: username)
    }

    /// Refresh tokens rotate: the old one is dead the moment X answers a
    /// refresh. Write the refresh token FIRST so a failure part-way can never
    /// leave us holding only a consumed refresh token next to a fresh access
    /// token; any throw aborts before the access token is replaced.
    static func saveTokens(_ token: XOAuthToken, previousRefresh: String?, now: Date = Date()) throws {
        if let refresh = token.refreshToken ?? previousRefresh {
            try KeychainManager.save(refresh, for: .xRefreshToken)
        }
        try KeychainManager.save(token.accessToken, for: .xAccessToken)
        let expiry = now.addingTimeInterval(TimeInterval(token.expiresIn)).timeIntervalSince1970
        try KeychainManager.save(String(expiry), for: .xTokenExpiry)
    }

    static func saveIdentity(userId: String, username: String?) throws {
        try KeychainManager.save(userId, for: .xUserId)
        if let username { try KeychainManager.save(username, for: .xUsername) }
    }

    static func clear() {
        for key: KeychainManager.Key in [.xAccessToken, .xRefreshToken, .xTokenExpiry, .xUserId, .xUsername] {
            try? KeychainManager.delete(for: key)
        }
    }

    // MARK: Sync cursor

    static func cursorDefaultsKey(userId: String) -> String { "pidgy.x.syncCursor.\(userId)" }

    static func loadCursor(userId: String, defaults: UserDefaults = .standard) -> XSyncCursor? {
        defaults.string(forKey: cursorDefaultsKey(userId: userId))
            .flatMap { XSyncCursor(SyncCursor(rawValue: $0)) }
    }

    static func saveCursor(_ cursor: XSyncCursor, userId: String, defaults: UserDefaults = .standard) {
        defaults.set(cursor.syncCursor.rawValue, forKey: cursorDefaultsKey(userId: userId))
    }

    static func clearCursor(userId: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: cursorDefaultsKey(userId: userId))
    }
}

/// Owns the X connection lifecycle: interactive connect, launch-time restore,
/// periodic incremental sync, disconnect. Read-only.
@MainActor
final class XConnectionManager: ObservableObject {
    /// Incremental syncs stop at already-seen events, but every poll still
    /// costs at least one page; keep the cadence modest.
    nonisolated static let automaticRefreshInterval: TimeInterval = 15 * 60

    enum State: Equatable {
        case unavailable                // no client id bundled
        case disconnected
        case connecting
        case connected(String)          // @username
        case syncing(String)
        case failed(String)
    }

    static let shared = XConnectionManager()

    @Published private(set) var state: State
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var statusMessage: String?
    /// True while credentials are stored, even if the last sync failed.
    @Published private(set) var hasAccount = false

    private var didRestore = false
    private var automaticRefreshTask: Task<Void, Never>?
    private var refreshTask: Task<String, Error>?
    private var isSyncing = false

    private init() {
        state = BundledSecrets.hasXClientId ? .disconnected : .unavailable
    }

    var isConnected: Bool {
        switch state {
        case .connected, .syncing: return true
        default: return false
        }
    }

    var canConnect: Bool { BundledSecrets.hasXClientId && state != .connecting }

    /// Idempotent. Called from `IntegrationConnectionStore.load()` (which the
    /// Gmail restore runs at launch) so X comes back without an AppDelegate hook.
    func restore() {
        guard !didRestore else { return }
        guard BundledSecrets.hasXClientId else { state = .unavailable; return }
        didRestore = true
        guard let stored = XCredentialStore.load() else { state = .disconnected; return }
        hasAccount = true
        state = .connected(Self.label(stored.username, stored.userId))
        Task {
            await loadLastSynced(userId: stored.userId)
            startAutomaticRefresh(immediate: true)
        }
    }

    func connect() async {
        guard let clientId = BundledSecrets.xClientId else { state = .unavailable; return }
        state = .connecting
        statusMessage = nil
        do {
            let token = try await XOAuth.connect(clientId: clientId)
            let adapter = try XSourceAdapter(accessToken: token.accessToken)
            let me = try await adapter.currentAccount()
            let previous = XCredentialStore.load()
            // A different X account must not inherit the previous cursor.
            if let previous, previous.userId != me.externalID {
                XCredentialStore.clearCursor(userId: previous.userId)
            }
            try XCredentialStore.saveTokens(token, previousRefresh: nil)
            try XCredentialStore.saveIdentity(
                userId: me.externalID,
                username: me.displayName.hasPrefix("@") ? String(me.displayName.dropFirst()) : nil
            )
            didRestore = true
            hasAccount = true
            state = .connected(me.displayName)
            await sync()
            startAutomaticRefresh(immediate: false)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func sync() async {
        guard !isSyncing, let stored = XCredentialStore.load() else { return }
        isSyncing = true
        defer { isSyncing = false }
        let name = Self.label(stored.username, stored.userId)
        state = .syncing(name)
        statusMessage = nil
        do {
            let token = try await validAccessToken()
            let adapter = try XSourceAdapter(
                accessToken: token,
                cursor: XCredentialStore.loadCursor(userId: stored.userId)
            )
            let result = try await SourceSyncCoordinator.shared.sync(
                adapter: adapter,
                conversationLimit: XDMPolicy.maxEventsPerSync,
                messageLimit: XDMPolicy.maxEventsPerSync,
                maxConversations: XDMPolicy.maxEventsPerSync
            )
            // Only advance the cursor after the messages are safely stored.
            if let cursor = adapter.cursorToCommit {
                XCredentialStore.saveCursor(cursor, userId: stored.userId)
            }
            await IntegrationConnectionStore.shared.load()
            await loadLastSynced(userId: stored.userId)
            FactExtractionCoordinator.shared.triggerPass(bypassProviderCooldown: true)
            statusMessage = result.messages == 0
                ? "Up to date"
                : "Read \(result.messages) messages from \(result.conversations) conversations"
            state = .connected(name)
        } catch {
            statusMessage = error.localizedDescription
            state = .failed(error.localizedDescription)
        }
    }

    /// Removes only the authorization and sync cursor. Imported local records
    /// stay until the user chooses "Delete all local data".
    func disconnect() {
        automaticRefreshTask?.cancel()
        automaticRefreshTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        if let stored = XCredentialStore.load() { XCredentialStore.clearCursor(userId: stored.userId) }
        XCredentialStore.clear()
        lastSyncedAt = nil
        statusMessage = nil
        hasAccount = false
        state = BundledSecrets.hasXClientId ? .disconnected : .unavailable
    }

    // MARK: - Token handling

    /// Single-flight: a rotating refresh token can only be spent once, so two
    /// concurrent callers must share one refresh request.
    private func validAccessToken() async throws -> String {
        guard let stored = XCredentialStore.load() else { throw SourceAdapterError.invalidCredential }
        if Date().timeIntervalSince1970 < stored.expiresAt - 60 { return stored.accessToken }
        if let refreshTask { return try await refreshTask.value }
        guard let clientId = BundledSecrets.xClientId,
              let refresh = stored.refreshToken else {
            throw SourceAdapterError.invalidCredential
        }
        let task = Task<String, Error> {
            let token = try await XOAuth.refresh(clientId: clientId, refreshToken: refresh)
            try XCredentialStore.saveTokens(token, previousRefresh: refresh)
            return token.accessToken
        }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            return try await task.value
        } catch let error as XOAuth.OAuthError {
            if case .tokenRequestFailed = error {
                throw XOAuth.OAuthError.tokenRequestFailed("Your X session expired. Disconnect and connect X again.")
            }
            throw error
        }
    }

    // MARK: - Helpers

    private func loadLastSynced(userId: String) async {
        let accountID = CanonicalID.account(source: .x, externalID: userId)
        lastSyncedAt = await DatabaseManager.shared.loadSourceAccounts()
            .first { $0.id == accountID }?.lastSyncedAt
    }

    private func startAutomaticRefresh(immediate: Bool) {
        automaticRefreshTask?.cancel()
        automaticRefreshTask = Task { [weak self] in
            if immediate { await self?.sync() }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(Self.automaticRefreshInterval * 1_000_000_000))
                } catch { return }
                guard !Task.isCancelled else { return }
                await self?.sync()
            }
        }
    }

    private static func label(_ username: String?, _ userId: String) -> String {
        username.map { "@\($0)" } ?? "X account \(userId)"
    }
}
