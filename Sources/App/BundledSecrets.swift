//
//  BundledSecrets.swift
//  Pidgy
//
//  Reads credentials baked into the app bundle at build time via the
//  `Config/BetaSecrets.xcconfig` (+ gitignored `BetaSecrets.local.xcconfig`)
//  pipeline. Empty values mean "not bundled" — the code paths that consume
//  these fall back to the user-entry / Keychain flows.
//

import Foundation

enum BundledSecrets {
    /// Telegram api_id from `PIDGY_TG_API_ID` (numeric).
    static let telegramApiId: Int32? = {
        guard let raw = stringValue(forKey: "PidgyBundledTelegramApiId"),
              let value = Int32(raw)
        else { return nil }
        return value
    }()

    /// Telegram api_hash from `PIDGY_TG_API_HASH` (hex string).
    static let telegramApiHash: String? = stringValue(forKey: "PidgyBundledTelegramApiHash")

    /// Public Slack OAuth Client ID. PKCE means no client secret ships.
    static let slackClientId: String? = stringValue(forKey: "PidgyBundledSlackClientId")
    /// Public X (Twitter) OAuth 2.0 client ID. PKCE public client, no secret.
    static let xClientId: String? = stringValue(forKey: "PidgyBundledXClientId")
    static let googleClientId: String? = stringValue(forKey: "PidgyBundledGoogleClientId")
    static let googleClientSecret: String? = stringValue(forKey: "PidgyBundledGoogleClientSecret")
    /// Clerk publishable key — public by design. Nil disables the account
    /// layer (no sign-in step, install-id identity only).
    static let clerkPublishableKey: String? = stringValue(forKey: "PidgyBundledClerkPublishableKey")

    /// AI proxy endpoint (`PIDGY_AI_PROXY_URL`) — the deployed
    /// infra/ai-proxy Worker's chat-completions URL. When present together
    /// with `aiProxyToken`, the zero-setup flow routes OpenAI requests
    /// through the proxy with the revocable gate token, so the raw OpenAI
    /// key no longer needs to ship in the bundle (issue #26).
    static let aiProxyURL: URL? = {
        guard let raw = stringValue(forKey: "PidgyBundledAIProxyURL"),
              let url = URL(string: raw),
              url.scheme == "https"
        else { return nil }
        return url
    }()

    /// Gate token (`PIDGY_AI_PROXY_TOKEN`) the app presents to the AI proxy
    /// as its Bearer credential. Bundled → extractable like any baked-in
    /// value, but revocable server-side and worthless outside the proxy.
    static let aiProxyToken: String? = stringValue(forKey: "PidgyBundledAIProxyToken")

    /// True when both proxy values are present — the zero-setup AI
    /// bootstrap then prefers the proxy over the bundled raw key.
    static var hasBundledAIProxy: Bool {
        aiProxyURL != nil && (aiProxyToken?.isEmpty == false)
    }

    /// Sentry DSN baked in for crash + error telemetry
    /// (`PIDGY_SENTRY_DSN`). Returns nil when blank — `PidgyTelemetry.start`
    /// then skips Sentry init entirely so source builds never make
    /// outbound telemetry requests by accident.
    static let sentryDsn: String? = stringValue(forKey: "PidgyBundledSentryDsn")

    /// Short git SHA of the build. Useful in the About page + the
    /// feedback sheet so a tester's bug report can be tied to a
    /// specific build.
    ///
    /// Read from a sidecar file at `Contents/Resources/PidgyBuildSHA.txt`
    /// that the post-build script writes. We stopped stamping the
    /// Info.plist directly because Xcode's `ProcessInfoPlistFile`
    /// re-emits the plist from source on incremental builds and
    /// silently clobbers any in-place edit, leaving every dev build
    /// stuck at "unknown".
    ///
    /// Falls back to the legacy Info.plist key (still wired in
    /// project.yml as a no-op placeholder) and then to "unknown" so
    /// the field never crashes a caller.
    static let buildCommitSHA: String = {
        if let url = Bundle.main.url(forResource: "PidgyBuildSHA", withExtension: "txt"),
           let raw = try? String(contentsOf: url, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return stringValue(forKey: "PidgyBuildCommitSHA") ?? "unknown"
    }()

    // NOTE: the LangSmith key accessors were removed deliberately. LLM
    // traces (which contain raw Telegram message text) are now written
    // by LocalAITraceRecorder to a local file only — no third-party
    // tracing endpoint exists in the app, in any configuration. Don't
    // reintroduce a remote tracing key without revisiting the privacy
    // promises in README "Telemetry honesty".

    /// True when both Telegram credentials are present — the auth flow can
    /// then skip its credential entry step and go straight to QR / phone.
    static var hasBundledTelegramCredentials: Bool {
        telegramApiId != nil && (telegramApiHash?.isEmpty == false)
    }

    static var hasSlackClientId: Bool { slackClientId?.isEmpty == false }
    static var hasXClientId: Bool { xClientId?.isEmpty == false }
    static var hasGoogleClientId: Bool { googleClientId?.isEmpty == false }

    private static func stringValue(forKey key: String) -> String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Xcode leaves the literal "$(VARIABLE)" in place when nothing
        // resolves it, so treat that as "not present" too.
        if trimmed.isEmpty || trimmed.hasPrefix("$(") {
            return nil
        }
        return trimmed
    }
}
