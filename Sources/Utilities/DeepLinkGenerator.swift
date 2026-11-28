import AppKit
import Combine

/// Shared "a chat is being opened right now" flag so the tapped "Open in chat"
/// control can show a spinner while we resolve the Telegram deep link — a TDLib
/// username/phone lookup (`getDeepLinkHints`) that isn't instant on a cache miss.
/// Set + cleared by the openChat paths in DashboardView / LauncherView; observed
/// by the buttons. Only one open runs at a time, so a single id is enough.
@MainActor
final class ChatOpenState: ObservableObject {
    static let shared = ChatOpenState()
    @Published var openingChatId: Int64?
    private init() {}
}

/// Where "Open in chat" sends the user. Configurable in Preferences and
/// asked once on the onboarding Done screen; until the user chooses, the
/// default is detected from whether a tg:// handler (Telegram Desktop /
/// macOS Telegram) is installed.
enum ChatOpenTarget: String, CaseIterable, Identifiable {
    case desktop
    case web

    var id: String { rawValue }

    var label: String {
        switch self {
        case .desktop: return "Telegram Desktop"
        case .web: return "Telegram Web"
        }
    }

    /// The user's choice, or the detected default when they never chose.
    static var current: ChatOpenTarget {
        if let raw = UserDefaults.standard.string(forKey: AppConstants.Preferences.chatOpenTargetKey),
           let target = ChatOpenTarget(rawValue: raw) {
            return target
        }
        return detectedDefault()
    }

    /// Desktop when something handles tg:// URLs, web otherwise.
    static func detectedDefault() -> ChatOpenTarget {
        guard let probe = URL(string: "tg://resolve") else { return .web }
        return NSWorkspace.shared.urlForApplication(toOpen: probe) != nil ? .desktop : .web
    }
}

enum DeepLinkGenerator {
    @MainActor @discardableResult
    static func openExternalChat(_ chat: TGChat, targetMessageId: Int64? = nil) async -> Bool {
        guard let native = try? await DatabaseManager.shared.nativeId(source: chat.source, intId: chat.id) else {
            return false
        }
        let urls: [URL]
        switch chat.source.kind {
        case .telegram:
            return false
        case .claudeCode, .codex:
            // Not a URL: resume the session in Terminal.
            guard let agent = AgentSessionKind(source: chat.source.kind) else { return false }
            return AgentSessionLauncher.open(agent: agent, sessionID: native)
        case .slack:
            let team = chat.source.account
            // Slack's documented URI scheme opens a conversation, not an
            // individual message. The persisted reply intent still carries the
            // exact thread root and will only close on a matching synced reply.
            _ = targetMessageId
            urls = [
                URL(string: "slack://channel?team=\(team)&id=\(native)"),
                URL(string: "https://app.slack.com/client/\(team)/\(native)")
            ].compactMap { $0 }
        case .x:
            // `native` is the dm_conversation_id; x.com resolves it to the DM thread.
            urls = [URL(string: "https://x.com/messages/\(native)")].compactMap { $0 }
        case .gmail:
            urls = [gmailThreadURL(account: chat.source.account, threadID: native)].compactMap { $0 }
        case .whatsapp:
            let recipient = native.components(separatedBy: "@").first ?? ""
            let digits = recipient.filter(\.isNumber)
            if native.hasSuffix("@s.whatsapp.net"), !digits.isEmpty {
                urls = [
                    URL(string: "whatsapp://send?phone=\(digits)"),
                    URL(string: "https://wa.me/\(digits)")
                ].compactMap { $0 }
            } else {
                // WhatsApp has no stable public deep link for an arbitrary
                // linked-device group JID, so fall back to opening the app.
                urls = [URL(string: "whatsapp://")].compactMap { $0 }
            }
        }
        for url in urls where NSWorkspace.shared.open(url) {
            return true
        }
        return false
    }

    /// Gmail's `/mail/u/<value>/` segment is an account *slot* (`0`, `1`, ...),
    /// not a stable place for an email address. Slots also change with browser
    /// sign-in order, so use Gmail's account selector query for multi-account
    /// routing and keep the native thread id in the hash route.
    static func gmailThreadURL(account: String, threadID: String) -> URL? {
        var components = URLComponents(string: "https://mail.google.com/mail/u/")
        let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAccount.isEmpty {
            components?.queryItems = [URLQueryItem(name: "authuser", value: trimmedAccount)]
        }
        components?.fragment = "all/\(threadID)"
        return components?.url
    }

    /// TDLib message ids are MTProto server ids shifted left 20 bits.
    /// Telegram's link formats (t.me/c/…, privatepost, openmessage)
    /// expect the SERVER id — passing the raw TDLib id navigates to a
    /// nonsense message. Locally-generated ids (drafts, scheduled) are
    /// not exact multiples of 2^20; return nil for those so callers
    /// skip message anchoring instead of deep-linking to garbage.
    static func serverMessageId(_ tdlibMessageId: Int64) -> Int64? {
        let serverId = tdlibMessageId >> 20
        guard serverId > 0, serverId << 20 == tdlibMessageId else { return nil }
        return serverId
    }

    /// Build candidate links (most specific first; legacy fallbacks
    /// last). Candidates are tried in order until the OS accepts one —
    /// note NSWorkspace only confirms a handler accepted the URL, not
    /// that Telegram navigated successfully, so ORDER matters.
    static func candidateChatURLs(
        chat: TGChat,
        username: String? = nil,
        phoneNumber: String? = nil,
        target: ChatOpenTarget = .current,
        targetMessageId: Int64? = nil
    ) -> [URL] {
        var candidates: [String] = []

        switch target {
        case .web:
            // Web K accepts #@username, #<user_id> for DMs, and the
            // raw (negative) TDLib chat id for groups and supergroups.
            // Message-level anchors aren't reliably supported — open
            // the chat itself.
            if let username, !username.isEmpty {
                candidates.append("https://web.telegram.org/k/#@\(username)")
            }
            switch chat.chatType {
            case .privateChat(let userId):
                candidates.append("https://web.telegram.org/k/#\(userId)")
            case .basicGroup, .supergroup:
                candidates.append("https://web.telegram.org/k/#\(chat.id)")
            case .secretChat:
                return []
            }

        case .desktop:
            // Prefer the requested target message; fall back to the chat's latest
            // message so a plain "open chat" still lands on something real.
            let anchorServerId = targetMessageId.flatMap { serverMessageId($0) }
                ?? chat.lastMessage.flatMap { serverMessageId($0.id) }

            switch chat.chatType {
            case .privateChat(let userId):
                if let username, !username.isEmpty {
                    candidates.append("tg://resolve?domain=\(username)")
                }
                if let phone = sanitizePhone(phoneNumber), !phone.isEmpty {
                    candidates.append("tg://resolve?phone=\(phone)")
                }
                if candidates.isEmpty {
                    // No @username and no known phone → the only remaining tg://
                    // options are openmessage?user_id / ?chat_id, which Telegram
                    // Desktop ACCEPTS (so NSWorkspace.open reports success) but
                    // silently refuses to navigate — the same dead behavior as
                    // basic groups, verified live on com.tdesktop.Telegram. Emitting
                    // them would "succeed" and block the web fallback, leaving the
                    // user on whatever Telegram already showed ("opens the app but
                    // not the conversation"). Web K navigates by user id, so a
                    // hint-less DM goes straight there.
                    candidates.append("https://web.telegram.org/k/#\(userId)")
                } else {
                    // resolve?domain / resolve?phone above navigate in-app; keep
                    // openmessage only as a rarely-reached last-ditch (it's never
                    // hit when a resolve link is accepted first).
                    candidates.append("tg://openmessage?user_id=\(userId)")
                    candidates.append("tg://openmessage?chat_id=\(chat.id)")
                }

            case .basicGroup:
                // Basic (legacy, non-super) groups have NO working tg://
                // deep link on macOS: tdesktop accepts
                // tg://openmessage?chat_id=… (so NSWorkspace reports
                // success and fallbacks never fire) but silently refuses
                // to navigate — verified live on com.tdesktop.Telegram
                // 2026-06-11. Telegram Web handles the raw negative chat
                // id reliably, so basic groups go to the browser even
                // when the user prefers the desktop app.
                candidates.append("https://web.telegram.org/k/#\(chat.id)")

            case .supergroup(let supergroupId, _):
                if let username, !username.isEmpty {
                    // Public group/channel: anchor on the message when we have one.
                    if let anchorServerId {
                        candidates.append("tg://resolve?domain=\(username)&post=\(anchorServerId)")
                        candidates.append("https://t.me/\(username)/\(anchorServerId)")
                    } else {
                        candidates.append("tg://resolve?domain=\(username)")
                    }
                }
                // privatepost / t.me/c need a real message to land on — use the
                // target message's SERVER id (falls back to the latest message).
                // (This used to hardcode post=1, virtually always a deleted
                // message → Telegram showed "message not found".)
                if let anchorServerId {
                    candidates.append("tg://privatepost?channel=\(supergroupId)&post=\(anchorServerId)")
                    candidates.append("https://t.me/c/\(supergroupId)/\(anchorServerId)")
                }
                candidates.append("tg://openmessage?chat_id=\(chat.id)")

            case .secretChat:
                return []
            }
        }

        var seen = Set<String>()
        return candidates
            .filter { seen.insert($0).inserted }
            .compactMap(URL.init(string:))
    }

    /// Attempts to open a specific chat, trying multiple link strategies.
    @discardableResult
    static func openChat(
        _ chat: TGChat,
        username: String? = nil,
        phoneNumber: String? = nil,
        target: ChatOpenTarget = .current,
        targetMessageId: Int64? = nil
    ) -> Bool {
        let urls = candidateChatURLs(
            chat: chat,
            username: username,
            phoneNumber: phoneNumber,
            target: target,
            targetMessageId: targetMessageId
        )
        for url in urls where NSWorkspace.shared.open(url) {
            return true
        }
        return false
    }

    /// Opens a URL with the default handler (Telegram for tg:// links).
    @discardableResult
    static func openInTelegram(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }

    private static func sanitizePhone(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let digits = raw.filter { $0.isNumber }
        return digits.isEmpty ? nil : digits
    }
}
