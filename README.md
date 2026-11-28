# Pidgy

Local-first command center for Telegram, Slack, WhatsApp, and Gmail. Find conversations, track replies and tasks, and ask questions about your messages. Native macOS and SwiftUI.

How it works in one line: messages sync into a local SQLite store, an AI pass extracts durable **facts** (open loops, summaries) from them, and every surface — the reply queue, the Tasks page, and the "Ask Pidgy" answer chat — is a view over that one fact store. Details in [docs/architecture.md](docs/architecture.md).

## For developers — building from source

### Prerequisites

- macOS 26+, Xcode 26+ (validated with Xcode 27)
- [xcodegen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- Go 1.25+, Python 3.10+, and Node.js 20+ for the WhatsApp bridge and checks
- A Telegram api_id / api_hash from <https://my.telegram.org/apps> if connecting Telegram
- AI runs on the Claude Code or Codex you already use — your existing subscription, no API keys. Source builds include no shared key, telemetry DSN, or automatic update feed.

### One-time setup

```bash
# 1. Drop your beta credentials into a gitignored file. The .template lists
#    the exact variable names and where each value comes from.
cp Config/BetaSecrets.local.xcconfig.template Config/BetaSecrets.local.xcconfig
$EDITOR Config/BetaSecrets.local.xcconfig

# 2. Generate the .xcodeproj
xcodegen generate
```

`Config/BetaSecrets.local.xcconfig` is in `.gitignore` — your local configuration stays out of Git. `Config/BetaSecrets.xcconfig` (committed) holds empty defaults; the `.local` variant overrides via an optional `#include?` at the bottom of the parent file.

You can leave any value blank. Empty values fall back to the runtime user-entry flow:

| Variable | Empty → behavior |
|---|---|
| `PIDGY_TG_API_ID` / `PIDGY_TG_API_HASH` | AuthView shows the credential entry step on first launch |
| `PIDGY_X_CLIENT_ID` | The X DMs connector shows as not configured |

### Build & run

```bash
PIDGY_SOURCE_BUILD=1 ./script/build_and_run.sh run
```

Use the repository launcher instead of `open -a Pidgy` or a DerivedData glob.
macOS LaunchServices can otherwise select a stale debug bundle from another
worktree because every local build shares the same bundle identifier.

The post-build step stamps the current commit into `Contents/Resources/PidgyBuildSHA.txt`. Source archives without Git history show `unknown`. You'll see it in **Preferences → About → Build**, which makes bug reports traceable to a specific commit.

### Run tests

```bash
./scripts/test.sh
```

### AI engine: your own Claude Code or Codex

Pidgy has no API keys. All AI (reading chats into tasks, the Reply queue, Ask Pidgy, summaries) runs through the Claude Code or Codex CLI you already have installed and signed in to, so it uses your existing Claude or ChatGPT subscription. Onboarding and **Preferences → AI** detect both, show which account each is signed in with, and let you pick one. If neither is signed in, Pidgy opens Terminal on `claude auth login` / `codex login`.

Calls run headless (`claude -p … --no-session-persistence`, `codex exec --ephemeral …`) in an empty scratch folder with no tools, hooks, MCP servers or project instructions, and API-key environment variables are stripped so the subscription is used. At most two background calls run at once; if the CLI reports a usage limit, Pidgy pauses AI until the reset.

### Claude Code and Codex sessions as tasks

Pidgy also reads your Claude Code sessions (`~/.claude/projects`, plus titles from the Claude desktop app) and Codex sessions (`~/.codex/sessions`) as a source. What you asked the agent becomes a task, an agent waiting on your answer lands in the Reply queue, and finished asks close. Pidgy's own AI calls are never saved there, so they are never read back.

### Prepare a public source snapshot

```bash
python3 scripts/prepare_open_source.py
```

This exports the current source, synthetic offline fixtures, dependency locks, and notices to `Build/OpenSourceAudit/source-*.tar.gz`, with a SHA-256 manifest. It excludes credentials, databases, binaries, chat-derived reports, personal marketing media, and the private Git history. Publish the snapshot in a **fresh repository**. Making this existing checkout public would expose historical chat fixtures and any historical credentials; the export does not sanitize Git history. Pattern scanning does not replace a final review of included files.

Source builds must keep `PIDGY_UPDATE_FEED_URL` blank unless you operate your own signed release feed. Maintainer beta packaging below is a separate distribution workflow. The WhatsApp helper and its corresponding source/dependency notices must accompany releases.

### Package a beta `.dmg`

```bash
# Ad-hoc signed (testers see Gatekeeper "unverified developer" once)
scripts/make_dmg.sh

# Signed with your Developer ID (no Gatekeeper warning)
scripts/make_dmg.sh --sign "Developer ID Application: Your Name (TEAMID)"

# Signed and notarized (the gold standard)
xcrun notarytool store-credentials pidgy-beta            # one-time, uses an app-specific password
scripts/make_dmg.sh --sign "Developer ID Application: Your Name (TEAMID)" --notarize
```

Output lands in `dist/Pidgy-<short-sha>.dmg` (gitignored). Send that file to your tester. The dmg name carries the commit so you can correlate any bug report back to the exact build.

## For beta testers

You should have received a `Pidgy-<sha>.dmg` file. To install:

1. Double-click the `.dmg` to mount it. A window opens with `Pidgy.app` and an `Applications` shortcut — drag the app onto the shortcut to install. Then eject the dmg (right-click the volume on your desktop → **Eject**).
2. The first launch may trigger macOS Gatekeeper. There are two flavors of warning:
   - **"Apple cannot verify Pidgy is free of malware"** — open System Settings → Privacy & Security → scroll to the bottom → click **Open Anyway** next to the Pidgy entry. (This appears for ad-hoc-signed beta builds; a notarized build won't show it.)
   - **"Pidgy is damaged and can't be opened"** — only happens if your Mac stripped the quarantine flag oddly. Run once: `xattr -dr com.apple.quarantine /Applications/Pidgy.app`.
3. The app lives in your menu bar (the bird icon). Open the dashboard from the menu bar item or with **⌘ ⇧ T**.
4. Setup has three stages: connect a source, pick Claude Code or Codex as the AI engine, then try **⌘ ⇧ T** and decide whether Pidgy should start at login. Telegram, Slack, Gmail and WhatsApp are shown; availability depends on this build's configuration. Sources and AI can be set up later in Preferences. Connecting a source keeps setup open so you can add another.


### What hits the network

| Endpoint | When | What gets sent |
|---|---|---|
| Telegram data centers (via TDLib) | Always, while signed in | Your Telegram session — sync chats and download message history |
| Slack, Google/Gmail, X, WhatsApp service endpoints | When a source is connected | Source authorization, message sync, attachments, and connection state |
| Anthropic (via your local `claude` CLI) or OpenAI (via your local `codex` CLI) | When AI features run (fact extraction, Ask Pidgy answers, semantic search, summaries) | Recent message snippets from the chat or agent session being analyzed + the prompt for that feature, sent by the CLI under your own Claude or ChatGPT sign-in. Pidgy itself holds no AI credential |
| Pidgy AI proxy `/v1/invite/*`, `/v1/account/link` | Once at onboarding (invite-code redeem) and when you open Preferences → Invites | ONLY the invite code string + the random per-install id, plus — if you signed in — your Clerk session token so the account can be linked to this install. Never your Telegram account, never message content |
| `clerk.com` (Clerk SDK) | Only if you choose Continue with Google / Apple in onboarding or Preferences → Account | The OAuth sign-in itself (in a system browser sheet) and session refreshes. Clerk stores your email + name. Nothing about your chats. Skip sign-in and no request is made |
| `*.ingest.us.sentry.io` (Sentry SDK) | If a Sentry DSN was bundled into the build — crashes only, plus the explicit `PidgyTelemetry.capture(error:)` non-fatal sites | Stack trace + device/OS metadata. Event bodies pass through `scrubEvent` (`Sources/App/PidgyTelemetry.swift`) before send, which strips raw Telegram message text, sender names, phone numbers, and API tokens. You can disable by building from source without `PIDGY_SENTRY_DSN` set |

**Telemetry honesty:**
- **No analytics SDK** (no Mixpanel / Amplitude / PostHog / Google Analytics) — no usage events, no session tracking, no funnels.
- **One crash-reporting SDK**: Sentry, opt-in via the bundled DSN above. PII-scrubbed, no message bodies. Attaching your Telegram @username/name to crash reports is **opt-in** (Preferences → Diagnostics, default off) — by default events carry only a random per-install id. Debug-symbol (dSYM) uploads to Sentry happen only in the notarized release pipeline (`make_dmg.sh --notarize`), never as a side effect of a local build.
- **No third-party LLM tracing — in any build.** The LangSmith tracer that previously shipped raw prompts to LangChain's servers in Debug builds has been removed entirely. Its replacement (`LocalAITraceRecorder.swift`) writes LLM call traces to a local file only (`~/Library/Application Support/Pidgy/traces/`, Debug builds only, wiped by "Reset all local data"); the type contains no networking code, so there is no configuration in which prompt or message content can leave the machine through it.
- **On-device semantic search.** Embeddings run locally using Apple NaturalLanguage or SwiftEmbeddings. Model assets may download from Apple or Hugging Face; message content is not sent for embedding computation.
- **Failure shapes, not content.** When an AI call fails (parse error, HTTP error, transport error, planner fallback), a content-free event goes to Sentry: provider, model, request kind, and error class — never the prompt, the response, or any message text (`PidgyTelemetry.captureAIFailure`, throttled to one event per failure shape per 5 minutes). Full failure detail stays on-device in the local trace file.
- **"Flag answer" is preview-first.** The flag affordances (launcher AI answers, reply-queue triage via right-click, task rows via right-click) never send anything by themselves: it saves a fixture locally and opens the feedback sheet with the flagged context (your query + the shown answer) as a **visible, removable attachment** — the full payload is scrollable in the sheet, a Remove button drops it entirely, and the footer states exactly what will be sent. Your typed note travels with the attachment only if you keep it.

Open the **About** preferences page to see the exact commit you're running.

### Filing a bug

Include:
1. Your build commit SHA (Preferences → About → Build).
2. Steps to reproduce.
3. Anything Console.app shows under `subsystem == "com.pidgy.app"` if you can grab it.

### Reset

Preferences → **Reset all local data** wipes:
- All Telegram credentials and the local TDLib database
- Your AI engine choice (your Claude Code / Codex sign-in belongs to those CLIs and is untouched)
- All UserDefaults (chip pins, includeBots, etc.)
- The entire `~/Library/Application Support/Pidgy/` directory

Bundled beta credentials are *not* persisted to your Keychain (so a key rotation in the next build will take effect cleanly).

## License

First-party Swift app and supporting code: [MIT](LICENSE). The separately built WhatsApp bridge is [GPL-3.0-or-later](tools/WhatsAppBridge/LICENSE), because it links GPL-licensed libsignal. Dependencies and fonts retain their licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Do not describe the entire distributed binary bundle as MIT-only.
