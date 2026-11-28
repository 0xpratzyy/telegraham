import Foundation

/// Decoding models for the X API v2 `dm_events` and `users/me` endpoints.

struct XUser: Decodable, Sendable, Equatable {
    let id: String
    let name: String?
    let username: String?
    let profileImageUrl: String?

    enum CodingKeys: String, CodingKey {
        case id, name, username
        case profileImageUrl = "profile_image_url"
    }

    /// Best human label: display name, then @handle.
    var label: String? {
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        if let username, !username.isEmpty { return "@\(username)" }
        return nil
    }
}

struct XMeResponse: Decodable, Sendable {
    let data: XUser
}

struct XDMEvent: Decodable, Sendable, Equatable {
    let id: String
    let eventType: String
    let text: String?
    let createdAt: String?
    let senderId: String?
    let dmConversationId: String?
    let participantIds: [String]?

    enum CodingKeys: String, CodingKey {
        case id, text
        case eventType = "event_type"
        case createdAt = "created_at"
        case senderId = "sender_id"
        case dmConversationId = "dm_conversation_id"
        case participantIds = "participant_ids"
    }

    var isMessageCreate: Bool { eventType == "MessageCreate" }

    var createdDate: Date? { XDates.parse(createdAt) }
}

struct XDMEventsPage: Decodable, Sendable {
    struct Includes: Decodable, Sendable {
        let users: [XUser]?
    }
    struct Meta: Decodable, Sendable {
        let nextToken: String?
        let resultCount: Int?

        enum CodingKeys: String, CodingKey {
            case nextToken = "next_token"
            case resultCount = "result_count"
        }
    }

    let data: [XDMEvent]?
    let includes: Includes?
    let meta: Meta?
}

enum XDates {
    static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        return ISO8601DateFormatter().date(from: raw)
    }
}

/// Newest DM event already ingested. Persisted (as JSON in a `SyncCursor`) so
/// an incremental sync can stop paginating the moment it reaches known events,
/// which is what keeps the per-event-read X bill small.
struct XSyncCursor: Codable, Sendable, Equatable {
    let newestEventId: String
    let newestCreatedAt: Date?

    var syncCursor: SyncCursor {
        let data = (try? JSONEncoder().encode(self)) ?? Data()
        return SyncCursor(rawValue: String(data: data, encoding: .utf8) ?? "")
    }

    init(newestEventId: String, newestCreatedAt: Date?) {
        self.newestEventId = newestEventId
        self.newestCreatedAt = newestCreatedAt
    }

    init?(_ cursor: SyncCursor?) {
        guard let raw = cursor?.rawValue.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(XSyncCursor.self, from: raw),
              !decoded.newestEventId.isEmpty else { return nil }
        self = decoded
    }

    /// X event ids are numeric snowflakes that grow over time; compare as
    /// numbers without overflowing by length-then-lexicographic.
    static func isNewer(_ lhs: String, than rhs: String) -> Bool {
        if lhs.count != rhs.count { return lhs.count > rhs.count }
        return lhs > rhs
    }
}
