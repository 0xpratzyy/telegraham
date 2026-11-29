# Pidgy Architecture

Last updated: 2026-11-28 (local Claude Code / Codex engine, agent-session and X sources)

Pidgy is a local-first macOS task hub. It reads Telegram, Slack, Gmail,
WhatsApp, X DMs and the user's own Claude Code / Codex sessions, and turns
them into one list of tasks and replies, without becoming a full CRM. The launcher is the fastest query
surface; the dashboard is the operating surface for replies, tasks, topics,
and people.

The defining shift since the last revision: **one fact store now powers the
product.** The old per-surface AI pipelines (agentic reply-queue search, AI
task triage/extraction, pipeline-category cache) are deleted — tasks and the
reply queue are pure *views* over extracted facts, and the launcher's "Ask
Pidgy" chat answers from the same store.

## System Shape

1. App shell and presentation
2. Telegram sync and local data
3. Context layer (facts) — extraction, projection, answering
4. Query planning and search engines
5. Dashboard and launcher UI

```mermaid
flowchart TD
    A["TDLib / Telegram"] --> B["TelegramService"]
    S["Slack · Gmail · WhatsApp · X · Claude Code / Codex sessions"] --> SA["SourceAdapters → SourceSyncCoordinator"]
    B --> C["SQLite (messages, FTS, embeddings)"]
    SA --> C
    L["Local Claude Code / Codex CLI"] -.-> X
    C --> X["FactExtractionCoordinator"]
    X --> Y["facts + entity_summaries"]
    Y --> T["TaskIndexCoordinator (Tasks view)"]
    Y --> R["AttentionStore (Reply queue view)"]
    Y --> AE["FactAnswerEngine (Ask Pidgy chat)"]
    C --> D["QueryInterpreter + QueryRouter"]
    D --> E["PatternSearchEngine (exact lookup)"]
    D --> F["SearchCoordinator semantic path"]
    D --> H["SummaryEngine (deep recap)"]
    T --> N["Dashboard"]
    R --> N
    AE --> J["Launcher"]
    E --> J
    F --> J
    H --> J
    C --> G["GraphBuilder → RelationGraph"]
    G --> P["Dashboard People page"]
```

## 1. App Shell

Entry points: `Sources/App/` — `PidgyApp`, `AppDelegate`, `PanelManager`,
`MenuBarManager`, `HotkeyManager`.

Responsibilities:

- boot the menu bar app / dashboard window
- initialize the database before Telegram startup
- restore credentials and start TDLib if available
- start, in order: recent sync → major-chat coverage → index scheduler →
  task-view coordinator → **FactExtractionCoordinator** → graph build loop
- manage launcher, dashboard, and preferences presentation

Startup orchestration lives in `AppDelegate`; extraction and search logic do
not.

## 2. Telegram Sync And Local Data

Core files: `Sources/Telegram/` (`TelegramService`, `RateLimiter`,
`MessageCacheService`), `Sources/Indexing/` (`RecentSyncCoordinator`,
`MajorChatCoverageCoordinator`, `IndexScheduler`, `EmbeddingService`,
`PhotoOCRIndexer`), `Sources/Storage/`.

`DatabaseManager` is one actor split across domain extension files:

| File | Owns |
|---|---|
| `DatabaseManager.swift` | init/migrations glue, shared statics, generic read/write |
| `+Messages` | messages CRUD, live upserts (incl. structural reply-close hook) |
| `+SyncState` | recent-sync, coverage, deep-index cursors |
| `+Search` | FTS raw queries, searchable-message loads |
| `+Embeddings` | chunking + embedding state |
| `+Facts` | the context layer's fact store (see §3) |
| `+Summaries` | rolling per-chat entity summaries |
| `+Topics` | user-curated dashboard topics |
| `+People` | person profiles, sender backfill |
| `+OCR` | on-device photo OCR state (`[photo text: …]` appends) |

Storage rules:

- `messages` is the durable source of local history; `MessageCacheService`
  is only the hot recent window.
- `facts` + `entity_summaries` are the context layer's derived store —
  bi-temporal (invalidate, never overwrite), fingerprint-deduped.
- `dashboard_topics` is user-curated. (The legacy `pipeline_cache` +
  `dashboard_task_sync_state` tables were dropped in migration v33;
  `dashboard_tasks`/`_sources` and the dev-era `facts_backup_*` copies
  in v34.)
- Search-time networking is an anti-goal; the launcher searches local state.
- `RateLimiter` is the only flood-safety boundary for TDLib calls, with a
  fast lane for user-facing downloads (avatars) over background work (OCR).

## 2b. Other Sources (SourceAdapter)

Non-Telegram sources implement `SourceAdapter` and sync through
`SourceSyncCoordinator` into `source_conversations` / messages, exposed to
the rest of the app by `LocalCanonicalSourceService` (registered by
`IntegrationConnectionStore`). All are read-only; auth is always the
provider's own OAuth with a bundled client id, never a user-pasted token.

- **Gmail** (`Sources/Integrations/Gmail*`) — Google OAuth, `gmail.readonly`.
- **Slack** (`Sources/Slack/`) — Slack OAuth (PKCE, loopback).
- **WhatsApp** — read-only linked device via the Go bridge, or export import.
- **X DMs** (`Sources/X/`) — OAuth 2.0 PKCE (`dm.read tweet.read users.read
  offline.access`), client id from `PIDGY_X_CLIENT_ID`. X bills per DM event
  read, so the first sync is capped at 30 days / 1,000 events and later syncs
  stop at the first already-seen event.
- **Claude Code / Codex sessions** (`Sources/Integrations/AgentSessions/`) —
  local files, no auth, an enable toggle per agent. Reads
  `~/.claude/projects/**/*.jsonl` (titles + archived flag from the Claude
  desktop app's `claude-code-sessions/**/local_*.json`) and
  `~/.codex/sessions/**/rollout-*.jsonl` (+ `session_index.jsonl` titles).
  Only human turns and the agent's final reply per turn are kept — no tool
  calls/results, sidechains, meta records, scheduled tasks, Pidgy's own calls,
  or other apps' scripted runs (`sdk-cli`, `codex_exec`). Incremental by
  per-file mtime/size; first sync covers 14 days; an FSEvents watcher syncs
  ~30 s after activity. `AgentSessionPrompt` adds agent rules to fact
  extraction for these sources only: the user's ask → `owes_me` (agent
  working), the agent waiting on the user → `i_owe`·reply (Reply queue), an
  explicit hand-off → `i_owe`·action (Tasks), a reported finish closes the
  ask. "Open session" resumes it in Terminal (`claude --resume` /
  `codex resume`).

## 3. Context Layer (Facts) — the core

Files: `Sources/Context/` — `ContextLayer` (flag + vocabulary),
`FactExtraction` (prompt + parser), `FactExtractionCoordinator` (crawl),
`FactProjections` (views), `FactAnswerEngine` (Ask Pidgy prompt),
`FactEntityResolver`, `SummaryFold`, `VoiceProfileService`.

The model:

- A **fact** is a subject–predicate–object triple with provenance (source
  chat/message/text) and a bi-temporal validity window. Open-loop predicates
  (`i_owe`, `owes_me`) ARE the product's tasks and reply queue.
- `i_owe` loops carry a **loopKind**: `reply` (closable by sending a message
  now — the Reply queue) vs `action` (needs real work — Tasks).
- **Structural close, never content-based:** any later outgoing message in
  the chat closes a reply-kind loop (live on send, per-window sweep, and a
  pass-start heal). Action loops and `owes_me` never close on the user's own
  message.
- **Rolling entity summaries** fold each chat's history into one living
  paragraph (forward-paginated, folded in batches once enough unfolded
  messages accumulate).

Views over the store:

- `TaskIndexCoordinator` — projects open + user-closed facts into the Tasks
  page. Pure load/re-project; generation-guarded so overlapping loads can't
  publish stale snapshots. Status changes invalidate/reopen facts.
- `AttentionStore` — projects reply lanes (`FactProjection.replyLanes`) into
  the Reply queue. Leading+trailing debounce; the running projection is never
  cancelled mid-read (a coalesced rerun queues instead).
- `FactAnswerEngine` — the Ask Pidgy chat's grounded prompt: open loops
  (tagged `I OWE · REPLY` / `I OWE · TASK` / `OWES ME`), durable facts, and
  entity summaries, with `pidgy://chat/<id>` backlinks and conversation
  history for follow-ups.

**Kill-switch semantics** (Preferences → Memory engine, read once per
launch): OFF stops fact extraction (no AI spend). The views keep projecting
the last-known facts — they freeze; there is **no legacy-pipeline fallback**
(that code is deleted).

## 4. Query Planning And Search Execution

Files: `Sources/AI/` (`QueryInterpreter`, `QueryRouter`, `AIService`,
providers), `Sources/Views/SearchCoordinator.swift`, `Sources/Search/`.

Routing is one table: `QueryFamily.preferredEngine` +
`QueryEngine.runtimeMode` (in `AIModels.swift`) — the interpreter's
deterministic parse and the router's planner merge both consume it.

| Family | Engine | Surface |
|---|---|---|
| `exact_lookup` | `PatternSearchEngine` | literal/artifact rows |
| `topic_search` | local semantic (FTS variants + vectors, RRF-fused) — **no AI in the path**, results are local and instant | ranked chats |
| `reply_queue` | local semantic **+ Ask Pidgy chat auto-open** | answer from REPLY loops |
| `summary` (person question) | local semantic **+ Ask Pidgy chat auto-open** | answer card is the summary |
| `summary` (chat recap) | `SummaryEngine` | deep map-reduce recap |
| `relationship` | recognized, not shipped | — |

`QuerySpec.isAnswerEngineQuestion` is THE single definition of "the Ask
Pidgy chat owns this query" (summary-family person questions + reply-queue
family), shared by the router and the launcher auto-open. The launcher
observes `SearchCoordinator.resolvedQuerySpec` (published only after the
planner resolves, from inside the search task) — never the per-keystroke
deterministic spec.

## 5. Dashboard And Launcher UI

Dashboard: `Sources/Dashboard/` — `DashboardView` (shell + navigation),
Home (blended task/reply feed, deduped by chat), Reply queue, Tasks, Topics
(editorial catch-me-up + fused topic search), People (RelationGraph), and
Preferences (`DashboardPreferencesPage` + `DashboardPreferenceAtoms` design
atoms + `DashboardPreferenceDiagnostics` debug components).

Launcher: `Sources/Views/` — `LauncherView` (input, filters, results,
keyboard nav), `AskPidgyChat` (chat model + thread UI, shared with the
dashboard entry), `LauncherSupport` (preview resolver, onboarding handoff),
`SearchCoordinator` (orchestration boundary — engine heuristics live in
engines, not the view).

Onboarding: `Sources/Onboarding/` — a full-screen photo stage: a bundled
garden photograph (`OnboardingBackdrop` asset, vignetted and warmed toward the
edges, `OnboardingPhotoBackdrop`) with ONE frosted glass window centred on it
(`OnboardingGlass`: palette, tabs, meta row, rules). The window is drawn by
`VoicePanelCanvas` from a pre-blurred copy of the same photo (so it frosts the
same on screen and in offscreen snapshots) under an olive-black tint, with a
bright top edge, a soft shadow and decorative traffic-light dots. Folder tabs
on its top edge (SOURCES / AI / SHORTCUT) mark the step; the meta row, headline
(Fraunces SOFT 100 / opsz 144, cream; buttons and names in Geist, small caps in Geist Mono — `GlassType`), ✦ rule, monospace-caps caption, controls and a
keyboard-hint footer all live inside it. `VoiceLight` keeps animating, now as a
faint glow along the window's bottom edge (it follows the caret while you type,
breathes while something is checked, sweeps under each spoken line, flares teal
on success and warm on an error); `VoicePanelCanvas` only redraws while those
numbers animate. A short film
(`OnboardingFilmView`, cue sheet in the window controller's `playFilm`) has
a flock write the wordmark (`OnboardingFlock`, set from Fraunces'
outlines so Pidgy can land exactly on the dotless i), draws the light under
the tagline, grows it into the panel and answers three real questions;
every beat is a state change SwiftUI animates, not a per-frame timeline.
The film's launcher becomes setup's first tile. `OnboardingHero` is the
pure, unit-tested geometry: five glass tiles (the primary action is the one solid warm-white pill) with stable identities, rearranged per step — CTA, field and
return bead, four source droplets with the real brand marks, a QR tile the
others melt into, AI choices, keycaps that melt back into the launcher, a
login card, "Open Pidgy". `OnboardingCardView` renders it with the heading
and caption at the top of the window and quiet links underneath.
`OnboardingPigeon` + `OnboardingPigeonArt` are the solid Pidgy: it perches on
the panel, looks at what you're doing, hops on success, and at the end the
window folds into its light, the bird flies into the menu bar item and the
photo lifts. Clicking the photo (away from the controls) steps out of setup
with progress kept; Pidgy's own windows hide while setup is up.
The setup window hugs each step's content (`OnboardingLayout.hugging`, driven by `OnboardingCardView`). `OnboardingSky` draws six drifting pigeon silhouettes behind the glass plus a cream takeoff burst on each good moment (`flockToken`); `OnboardingAgentIcons` reads the real Claude/ChatGPT app icons from the user's Mac at runtime (never bundled). `OnboardingSound` also loops a quiet ambient pad under setup (`onboarding-ambient.wav`) and plays original synthesized cues
(`scripts/generate_onboarding_sounds.py`), on by default with a mute button,
starting muted when macOS UI sounds are off. `OnboardingModel` holds the
tested step graph, the state machine, the film's cue sheet, and the
resumable window session.
All four source types remain discoverable; unavailable connections explain
that state. A source connection never advances or closes setup on its own.
The AI step shows two tiles, Claude Code and Codex, from what
`AIService.refreshEngineStatus()` finds (re-checked every few seconds while
the step is up): Use (signed in), Sign in (opens Terminal on `claude auth
login` / `codex login`), or Get (install page). There is no key entry.
Sources and AI can be deferred explicitly.
The shortcut is taught by pressing ⌘⇧T. Launch at login is opt-in.
Completed setup does not require Telegram credentials to open the dashboard,
so Slack/Gmail/WhatsApp-only users are not sent back through onboarding.
The introduction remains skippable, and Finish later retains session progress.
Debug builds accept `PIDGY_ONBOARDING_REPLAY=1` or
`PIDGY_ONBOARDING_STEP=<step>` (passed through by `script/build_and_run.sh`)
to review any screen; `PIDGY_ONBOARDING_SNAPSHOTS` makes the review tests
export every setup screen (two screen sizes) and the film's keyframes.


**Accounts (Clerk)**: `Sources/Account/AccountService` wraps ClerkKit —
Continue with Google / Apple through the hosted OAuth redirect
(`com.pidgy.app://callback`, registered in Info.plist). The account is the
cross-machine identity for invites, referrals, and the Dodo license; it
stores only email + name and never sees messages. Optional at every
level: no bundled `PIDGY_CLERK_PUBLISHABLE_KEY` ⇒ no sign-in step, and
"Skip for now" keeps the install-id identity. Signed-in requests to the
proxy carry the session JWT in `X-Pidgy-Account`; the Worker verifies it
against `CLERK_JWKS_URL` and links `account:<userId>` → install ids so a
fresh machine inherits its registration instead of burning an invite.

**Invite gate + referrals**: beta builds hard-gate onboarding on an
invite code (`InviteService` → the AI proxy's `/v1/invite/*` routes,
KV-backed). Every onboarded install gets 3 personal codes; each
successful referral pays +2 bonus codes now and a counted referral
(free Pro months at billing cutover). Only the random install id and
the code string leave the machine. Source builds without a bundled
proxy skip the gate. Preferences → Invites shows codes/referrals and
lets pre-invite installs redeem once post-onboarding.

## 6. Graph Foundation

`Sources/Graph/` — `GraphBuilder` populates `RelationGraph` (SQLite
nodes/edges) for the People page. Deliberately kept as supporting context;
not a query-execution path. (Known debt: its rebuild loop is timer-driven —
issue #61.)

## 7. AI Engine: The User's Own Claude Code / Codex

Files: `Sources/AI/LocalAgent/` — `LocalAgent.swift` (kinds, settings,
binary discovery, sign-in probe, process runner, `LocalAgentGate`,
Terminal handoff) and `LocalAgentProvider.swift` (the only `AIProvider`).

- Pidgy holds **no AI credential**. Every call runs the CLI the user already
  signed in to, so it rides their Claude or ChatGPT subscription. There is
  no BYOK, no managed proxy AI, no ChatGPT OAuth, no TypeSafe, and no
  billing gate; `LegacyAICredentialCleanup` wipes keys older builds stored.
- Discovery: Preferences override → cached path → well-known install dirs →
  login shell (`zsh -lc 'command -v …'`). Sign-in: `claude auth status`
  (JSON) and `codex login status`. On first launch the first ready engine is
  chosen (Claude Code, then Codex); Preferences → AI switches or turns it off.
- Claude: `claude -p --output-format json --tools "" --disable-slash-commands
  --no-session-persistence --strict-mcp-config --setting-sources ""
  --settings {"disableAllHooks":true} --system-prompt …`, user text on stdin.
  Codex: `codex exec --ephemeral --skip-git-repo-check --ignore-user-config
  --ignore-rules -s read-only --json -o <file> -`. Both run in an empty temp
  dir with API-key env vars stripped and `CLAUDE_CODE_ENTRYPOINT` /
  `CODEX_INTERNAL_ORIGINATOR_OVERRIDE` = `pidgy`, and never write session
  files — so the agent-session source can never read Pidgy's own calls.
- Models: every kind runs on each plan's small, fast model by default —
  Claude `haiku`, Codex `gpt-6-luna` — so Pidgy barely dents the limits the
  user codes with. Background kinds use low reasoning effort, Ask Pidgy and
  summaries medium (Codex). Both models are editable in Preferences › AI.
- `LocalAgentGate`: at most two background calls at once (fact extraction's
  `maxConcurrentChats` matches); interactive calls skip the queue. A usage-
  limit error from the CLI pauses all AI until the reported reset (30 min
  default) instead of hammering the user's plan.
- Usage is still metered per `AIRequestKind` in `AIUsageStore` (tokens and
  requests; no dollar price for subscription plans).
- Fold + extraction frequency is throttled (accumulation thresholds,
  windowed crawls, parallel chat crawl with sequential windows per chat).

## 8. Testing

`./scripts/test.sh` runs the offline Python and routing checks, Node invite
smoke tests, Go bridge tests/vet, and the complete XCTest suite. Tests use mock
providers and temporary stores; live benchmarks are opt-in. `LocalAgentTests`
cover CLI reply/usage/limit parsing, sign-in detection, env stripping and the
gate; the test `AIService` initializer never spawns the real CLIs.
Source builds use no bundled credentials.

## 9. Current Direction

CI (`.github/workflows/ci.yml`) runs a secret scan + the full suite on
every PR and push to main. Remaining work, tracked in GitHub issues:

1. SummaryEngine retrieval regressions (#59)
2. Central AI scheduler — one queue/budget for all AI calls (#60)
3. Retire remaining idle polling loops (#61)
4. Constructor injection over `.shared` as a standing convention (#62)
5. Release preflight assert for the bundled proxy URL (#63)
6. Graceful reply-queue degraded mode when AI is off (#64)
7. Auto-expiry decision for stale fact tasks (#65)

## 10. What Is Intentionally Not Core

- send automation, autonomous reminders, proactive outreach
- full CRM pipeline management / graph-backed CRM queries
- search-time Telegram fetches as a normal query path

Optimize for trustworthy local retrieval, ownership judgment, and grounded
answers before any automation.
