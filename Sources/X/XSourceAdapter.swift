import Foundation

/// Cost policy. X bills per DM event read (~$0.01), so every limit here is a
/// spending limit, not a performance tweak.
enum XDMPolicy {
    static let firstSyncWindow: TimeInterval = 30 * 24 * 60 * 60
    static let maxEventsPerSync = 1_000
    static let firstSyncPageSize = 100
    /// Incremental syncs usually find a handful of new events; a small page
    /// means the one page that overlaps already-seen history costs ~25 reads
    /// instead of 100.
    static let incrementalPageSize = 25
}

struct XCollectedEvents: Sendable {
    var events: [XDMEvent] = []
    var users: [String: XUser] = [:]
    /// Every event X returned (all billed), including ones discarded as old.
    var eventsRead = 0
    var reachedCap = false
    var newestEventId: String?
    var newestCreatedAt: Date?
}

/// Pure paging/cap logic, driven by an injected page fetcher so it is testable
/// without a network.
enum XDMCollector {
    typealias FetchPage = @Sendable (_ paginationToken: String?, _ maxResults: Int) async throws -> XDMEventsPage

    static func collect(
        cursor: XSyncCursor?,
        now: Date,
        maxEvents: Int = XDMPolicy.maxEventsPerSync,
        fetchPage: FetchPage
    ) async throws -> XCollectedEvents {
        let incremental = cursor != nil
        let cutoff: Date? = incremental ? nil : now.addingTimeInterval(-XDMPolicy.firstSyncWindow)
        let pageSize = incremental ? XDMPolicy.incrementalPageSize : XDMPolicy.firstSyncPageSize

        var result = XCollectedEvents()
        var token: String?
        var stop = false

        while !stop {
            let remaining = maxEvents - result.eventsRead
            guard remaining > 0 else { result.reachedCap = true; break }
            let page = try await fetchPage(token, min(pageSize, remaining))
            let pageEvents = page.data ?? []
            result.eventsRead += pageEvents.count
            for user in page.includes?.users ?? [] { result.users[user.id] = user }

            // dm_events is newest-first, so the first old/seen event ends the walk.
            for event in pageEvents {
                if let cursor, !XSyncCursor.isNewer(event.id, than: cursor.newestEventId) {
                    stop = true
                    break
                }
                if let cutoff, let created = event.createdDate, created < cutoff {
                    stop = true
                    break
                }
                result.events.append(event)
                if result.newestEventId == nil || XSyncCursor.isNewer(event.id, than: result.newestEventId!) {
                    result.newestEventId = event.id
                    result.newestCreatedAt = event.createdDate
                }
            }

            token = page.meta?.nextToken
            if token == nil || pageEvents.isEmpty { break }
        }
        if result.eventsRead >= maxEvents, token != nil, !stop { result.reachedCap = true }
        return result
    }
}

/// Read-only X DM adapter. `dm_events` is one account-wide stream rather than
/// a per-conversation API, so `listConversations` performs the whole (capped)
/// walk once, groups events by `dm_conversation_id`, and `fetchMessages`
/// serves from that buffer. No extra requests are issued per conversation.
final class XSourceAdapter: SourceAdapter, @unchecked Sendable {
    let source: IntegrationSource = .x
    let capabilities = SourceCapabilities(canReadHistory: true, canReceiveLiveUpdates: false, canSend: false)

    private let client: XAPIClient
    private let cursor: XSyncCursor?
    private let now: Date
    private let lock = NSLock()
    private var account: ExternalSourceAccount?
    private var loaded: Bool = false
    private var messagesByConversation: [String: [CanonicalMessage]] = [:]
    private var pendingCursor: XSyncCursor?
    private var lastEventsRead = 0

    init(
        accessToken: String,
        cursor: XSyncCursor? = nil,
        session: URLSession = .shared,
        now: Date = Date(),
        sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil
    ) throws {
        if let sleep {
            client = try XAPIClient(bearerToken: accessToken, session: session, sleep: sleep)
        } else {
            client = try XAPIClient(bearerToken: accessToken, session: session)
        }
        self.cursor = cursor
        self.now = now
    }

    /// Cursor to persist once the sync has been written successfully.
    var cursorToCommit: XSyncCursor? { lock.withLock { pendingCursor } }
    var eventsRead: Int { lock.withLock { lastEventsRead } }

    func currentAccount() async throws -> ExternalSourceAccount {
        if let cached = lock.withLock({ account }) { return cached }
        var components = URLComponents(string: "https://api.x.com/2/users/me")!
        components.queryItems = [URLQueryItem(name: "user.fields", value: "name,username,profile_image_url")]
        let me = try JSONDecoder().decode(XMeResponse.self, from: await client.data(url: components.url!)).data
        let resolved = ExternalSourceAccount(
            externalID: me.id,
            displayName: me.username.map { "@\($0)" } ?? me.name ?? me.id,
            email: nil
        )
        lock.withLock { account = resolved }
        return resolved
    }

    func listConversations(cursor _: SyncCursor?, limit _: Int) async throws -> ConversationPage {
        if lock.withLock({ loaded }) { return ConversationPage(conversations: [], nextCursor: nil) }
        let me = try await currentAccount()
        let client = self.client
        let collected = try await XDMCollector.collect(cursor: cursor, now: now) { token, maxResults in
            try JSONDecoder().decode(
                XDMEventsPage.self,
                from: try await client.data(url: Self.dmEventsURL(paginationToken: token, maxResults: maxResults))
            )
        }
        let grouped = Self.group(events: collected.events, users: collected.users, me: me)
        lock.withLock {
            loaded = true
            lastEventsRead = collected.eventsRead
            messagesByConversation = Dictionary(
                uniqueKeysWithValues: grouped.map { ($0.conversation.externalID, $0.messages) }
            )
            if let id = collected.newestEventId {
                pendingCursor = XSyncCursor(newestEventId: id, newestCreatedAt: collected.newestCreatedAt)
            } else {
                pendingCursor = cursor
            }
        }
        return ConversationPage(conversations: grouped.map(\.conversation), nextCursor: nil)
    }

    func fetchMessages(
        conversation: CanonicalConversation,
        cursor _: SyncCursor?,
        limit: Int
    ) async throws -> MessagePage {
        let all = lock.withLock { messagesByConversation[conversation.externalID] } ?? []
        return MessagePage(messages: Array(all.suffix(max(1, limit))), nextCursor: nil)
    }

    // MARK: - Pure helpers (unit-tested)

    static func dmEventsURL(paginationToken: String?, maxResults: Int) -> URL {
        var components = URLComponents(string: "https://api.x.com/2/dm_events")!
        var items = [
            URLQueryItem(
                name: "dm_event.fields",
                value: "id,text,event_type,created_at,sender_id,dm_conversation_id,participant_ids"
            ),
            URLQueryItem(name: "event_types", value: "MessageCreate"),
            URLQueryItem(name: "expansions", value: "sender_id,participant_ids"),
            URLQueryItem(name: "user.fields", value: "name,username,profile_image_url"),
            URLQueryItem(name: "max_results", value: String(max(1, min(100, maxResults))))
        ]
        if let paginationToken { items.append(URLQueryItem(name: "pagination_token", value: paginationToken)) }
        components.queryItems = items
        return components.url!
    }

    struct GroupedConversation: Equatable {
        let conversation: CanonicalConversation
        let messages: [CanonicalMessage]
    }

    static func conversationKind(conversationId: String, participantIds: Set<String>) -> SourceConversationKind {
        if participantIds.count > 2 { return .group }
        // One-to-one ids are "<smallerUserId>-<largerUserId>"; group ids are a bare number.
        if conversationId.contains("-") { return .direct }
        return participantIds.count == 2 ? .direct : .group
    }

    static func group(
        events: [XDMEvent],
        users: [String: XUser],
        me: ExternalSourceAccount
    ) -> [GroupedConversation] {
        let accountID = CanonicalID.account(source: .x, externalID: me.externalID)
        var byConversation: [String: [XDMEvent]] = [:]
        var order: [String] = []
        for event in events where event.isMessageCreate {
            guard let conversationId = event.dmConversationId,
                  let text = event.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            if byConversation[conversationId] == nil { order.append(conversationId) }
            byConversation[conversationId, default: []].append(event)
        }

        return order.compactMap { conversationId -> GroupedConversation? in
            guard let conversationEvents = byConversation[conversationId] else { return nil }
            var participants = Set<String>()
            for event in conversationEvents {
                participants.formUnion(event.participantIds ?? [])
                if let sender = event.senderId { participants.insert(sender) }
            }
            if conversationId.contains("-") {
                participants.formUnion(conversationId.split(separator: "-").map(String.init))
            }
            let kind = conversationKind(conversationId: conversationId, participantIds: participants)
            let others = participants.subtracting([me.externalID]).sorted()

            let canonicalConversationID = CanonicalID.conversation(
                source: .x, accountID: accountID, externalID: conversationId
            )
            let messages = conversationEvents
                .sorted { lhs, rhs in
                    if lhs.createdDate != rhs.createdDate {
                        return (lhs.createdDate ?? .distantPast) < (rhs.createdDate ?? .distantPast)
                    }
                    return XSyncCursor.isNewer(rhs.id, than: lhs.id)
                }
                .map { event -> CanonicalMessage in
                    let sender = event.senderId
                    let isOutgoing = sender == me.externalID
                    let user = sender.flatMap { users[$0] }
                    return CanonicalMessage(
                        id: CanonicalID.message(
                            source: .x, conversationID: canonicalConversationID, externalID: event.id
                        ),
                        conversationID: canonicalConversationID,
                        source: .x,
                        externalID: event.id,
                        threadRootID: nil,
                        senderExternalID: sender,
                        senderName: isOutgoing ? me.displayName : user?.label,
                        subject: nil,
                        date: event.createdDate ?? .distantPast,
                        text: event.text,
                        isOutgoing: isOutgoing,
                        senderAvatarURL: isOutgoing ? nil : user?.profileImageUrl
                    )
                }

            let title: String
            var avatar: String?
            switch kind {
            case .direct:
                let other = others.first.flatMap { users[$0] }
                title = other?.label ?? "X conversation"
                avatar = other?.profileImageUrl
            default:
                let names = others.compactMap { users[$0]?.label }
                title = names.isEmpty
                    ? "X group"
                    : names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " +\(names.count - 3)" : "")
            }

            return GroupedConversation(
                conversation: CanonicalConversation(
                    id: canonicalConversationID,
                    accountID: accountID,
                    source: .x,
                    externalID: conversationId,
                    kind: kind,
                    title: title,
                    updatedAt: messages.map(\.date).max(),
                    avatarURL: avatar
                ),
                messages: messages
            )
        }
    }
}
