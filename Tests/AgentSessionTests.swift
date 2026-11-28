import XCTest
@testable import Pidgy

final class AgentSessionTests: XCTestCase {
    // MARK: - Helpers

    private func jsonl(_ lines: [String]) -> Data {
        Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private func claudeUser(_ uuid: String, _ text: String, ts: String, extra: String = "") -> String {
        let escaped = text.replacingOccurrences(of: "\"", with: "\\\"")
        return #"{"type":"user","uuid":"\#(uuid)","sessionId":"S1","timestamp":"\#(ts)","cwd":"/Users/me/proj","gitBranch":"main","entrypoint":"cli"\#(extra),"message":{"role":"user","content":"\#(escaped)"}}"#
    }

    private func claudeAssistant(_ uuid: String, blocks: String, ts: String, extra: String = "") -> String {
        #"{"type":"assistant","uuid":"\#(uuid)","sessionId":"S1","timestamp":"\#(ts)","cwd":"/Users/me/proj","entrypoint":"cli"\#(extra),"message":{"role":"assistant","content":\#(blocks)}}"#
    }

    private func parseClaude(_ lines: [String], settled: Bool = true) -> ParsedAgentSession? {
        ClaudeCodeTranscriptParser.parse(data: jsonl(lines), fallbackSessionID: "S1", includeTrailingReply: settled)
    }

    // MARK: - Claude Code

    func testHumanTurnVersusToolResult() {
        let toolResult = #"{"type":"user","uuid":"u2","sessionId":"S1","timestamp":"2026-11-01T10:00:02.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}"#
        let session = parseClaude([
            claudeUser("u1", "fix the login bug", ts: "2026-11-01T10:00:00.000Z"),
            claudeAssistant("a1", blocks: #"[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]"#, ts: "2026-11-01T10:00:01.000Z"),
            toolResult,
            claudeAssistant("a2", blocks: #"[{"type":"text","text":"Fixed it."}]"#, ts: "2026-11-01T10:00:03.000Z")
        ])
        XCTAssertEqual(session?.messages.map(\.text), ["fix the login bug", "Fixed it."])
        XCTAssertEqual(session?.messages.map(\.isFromUser), [true, false])
    }

    func testSidechainAndMetaAreSkipped() {
        let session = parseClaude([
            claudeUser("u1", "real ask", ts: "2026-11-01T10:00:00.000Z"),
            claudeUser("u2", "subagent prompt", ts: "2026-11-01T10:00:01.000Z", extra: #","isSidechain":true"#),
            claudeUser("u3", "meta injected", ts: "2026-11-01T10:00:02.000Z", extra: #","isMeta":true"#),
            claudeAssistant("a1", blocks: #"[{"type":"text","text":"sub reply"}]"#, ts: "2026-11-01T10:00:03.000Z", extra: #","isSidechain":true"#),
            claudeAssistant("a2", blocks: #"[{"type":"text","text":"Done."}]"#, ts: "2026-11-01T10:00:04.000Z")
        ])
        XCTAssertEqual(session?.messages.map(\.text), ["real ask", "Done."])
    }

    func testFinalAssistantTextOfEachTurnWins() {
        let session = parseClaude([
            claudeUser("u1", "add dark mode", ts: "2026-11-01T10:00:00.000Z"),
            claudeAssistant("a1", blocks: #"[{"type":"text","text":"Let me look at the code."},{"type":"tool_use","id":"t","name":"Read","input":{}}]"#, ts: "2026-11-01T10:00:01.000Z"),
            claudeAssistant("a2", blocks: #"[{"type":"thinking","thinking":"hmm"}]"#, ts: "2026-11-01T10:00:02.000Z"),
            claudeAssistant("a3", blocks: #"[{"type":"text","text":"Dark mode added. Want me to also update the docs?"}]"#, ts: "2026-11-01T10:00:03.000Z"),
            claudeUser("u2", "yes", ts: "2026-11-01T10:05:00.000Z"),
            claudeAssistant("a4", blocks: #"[{"type":"text","text":"Docs updated."}]"#, ts: "2026-11-01T10:06:00.000Z")
        ])
        XCTAssertEqual(session?.messages.map(\.text), [
            "add dark mode", "Dark mode added. Want me to also update the docs?", "yes", "Docs updated."
        ])
    }

    func testUnsettledFileDropsTrailingReplyOnly() {
        let lines = [
            claudeUser("u1", "first", ts: "2026-11-01T10:00:00.000Z"),
            claudeAssistant("a1", blocks: #"[{"type":"text","text":"first reply"}]"#, ts: "2026-11-01T10:00:01.000Z"),
            claudeUser("u2", "second", ts: "2026-11-01T10:01:00.000Z"),
            claudeAssistant("a2", blocks: #"[{"type":"text","text":"in progress"}]"#, ts: "2026-11-01T10:01:01.000Z")
        ]
        XCTAssertEqual(parseClaude(lines, settled: false)?.messages.map(\.text), ["first", "first reply", "second"])
        XCTAssertEqual(parseClaude(lines, settled: true)?.messages.count, 4)
    }

    func testCommandNoiseAndReminderBlocksAreDropped() {
        let session = parseClaude([
            claudeUser("u1", "<command-name>/clear</command-name>", ts: "2026-11-01T10:00:00.000Z"),
            claudeUser("u2", "<local-command-stdout>output</local-command-stdout>", ts: "2026-11-01T10:00:01.000Z"),
            claudeUser("u3", "<system-reminder>be careful</system-reminder>", ts: "2026-11-01T10:00:02.000Z"),
            claudeUser("u4", "ship it<system-reminder>noise</system-reminder>", ts: "2026-11-01T10:00:03.000Z")
        ])
        XCTAssertEqual(session?.messages.map(\.text), ["ship it"])
    }

    func testPidgyAndSdkEntrypointsAreExcluded() {
        for entry in ["pidgy", "sdk-cli"] {
            let line = claudeUser("u1", "summarize this chat", ts: "2026-11-01T10:00:00.000Z")
                .replacingOccurrences(of: #""entrypoint":"cli""#, with: #""entrypoint":"\#(entry)""#)
            XCTAssertNil(parseClaude([line]), entry)
        }
        XCTAssertNotNil(parseClaude([claudeUser("u1", "hello", ts: "2026-11-01T10:00:00.000Z")]))
    }

    func testMalformedLinesAreTolerated() {
        let session = parseClaude([
            "not json at all",
            claudeUser("u1", "ask", ts: "2026-11-01T10:00:00.000Z"),
            "{\"type\":",
            claudeAssistant("a1", blocks: #"[{"type":"text","text":"ok"}]"#, ts: "2026-11-01T10:00:01.000Z")
        ])
        XCTAssertEqual(session?.messages.count, 2)
        XCTAssertEqual(session?.cwd, "/Users/me/proj")
    }

    func testDesktopMetaTitleArchivedAndScheduled() throws {
        let meta = try XCTUnwrap(ClaudeCodeTranscriptParser.parseDesktopMeta(Data(#"""
        {"sessionId":"local_1","cliSessionId":"S1","title":"Fix login","isArchived":true,"cwd":"/Users/me/proj","lastActivityAt":1794487386381,"scheduledTaskId":null}
        """#.utf8)))
        XCTAssertEqual(meta.title, "Fix login")
        XCTAssertTrue(meta.isArchived)
        XCTAssertFalse(meta.isScheduled)

        let lines = [claudeUser("u1", "fix login", ts: "2026-11-01T10:00:00.000Z")]
        let session = ClaudeCodeTranscriptParser.parse(data: jsonl(lines), fallbackSessionID: "S1", desktop: meta)
        XCTAssertEqual(session?.title, "Fix login")
        XCTAssertEqual(session?.isArchived, true)
        XCTAssertEqual(session?.displayTitle, "Fix login · proj")

        let scheduled = try XCTUnwrap(ClaudeCodeTranscriptParser.parseDesktopMeta(Data(#"{"cliSessionId":"S1","scheduledTaskId":"daily"}"#.utf8)))
        XCTAssertNil(ClaudeCodeTranscriptParser.parse(data: jsonl(lines), fallbackSessionID: "S1", desktop: scheduled))
    }

    func testTitleFallsBackToTruncatedFirstAskWithProject() {
        let long = String(repeating: "word ", count: 40)
        let session = parseClaude([claudeUser("u1", long, ts: "2026-11-01T10:00:00.000Z")])
        let title = session?.displayTitle ?? ""
        XCTAssertTrue(title.hasSuffix("… · proj"), title)
    }

    // MARK: - Codex

    private func codexMeta(originator: String) -> String {
        #"{"timestamp":"2026-11-01T10:00:00.000Z","type":"session_meta","payload":{"id":"C1","cwd":"/Users/me/repo","timestamp":"2026-11-01T10:00:00.000Z","originator":"\#(originator)"}}"#
    }

    private func codexMessage(_ role: String, _ text: String, kind: String, ts: String) -> String {
        #"{"timestamp":"\#(ts)","type":"response_item","payload":{"type":"message","role":"\#(role)","content":[{"type":"\#(kind)","text":"\#(text)"}]}}"#
    }

    func testCodexSkipsInjectedContextAndKeepsFinalReply() {
        let data = jsonl([
            codexMeta(originator: "Codex Desktop"),
            codexMessage("user", "<environment_context>cwd: /x</environment_context>", kind: "input_text", ts: "2026-11-01T10:00:01.000Z"),
            codexMessage("user", "# AGENTS.md instructions for /x", kind: "input_text", ts: "2026-11-01T10:00:02.000Z"),
            codexMessage("developer", "system stuff", kind: "input_text", ts: "2026-11-01T10:00:03.000Z"),
            codexMessage("user", "refactor the parser", kind: "input_text", ts: "2026-11-01T10:00:04.000Z"),
            codexMessage("assistant", "Looking now.", kind: "output_text", ts: "2026-11-01T10:00:05.000Z"),
            #"{"timestamp":"2026-11-01T10:00:06.000Z","type":"response_item","payload":{"type":"function_call","name":"shell"}}"#,
            codexMessage("assistant", "Refactor done, tests pass.", kind: "output_text", ts: "2026-11-01T10:00:07.000Z")
        ])
        let session = CodexRolloutParser.parse(data: data, fallbackSessionID: "file", threadName: "Parser refactor")
        XCTAssertEqual(session?.sessionID, "C1")
        XCTAssertEqual(session?.cwd, "/Users/me/repo")
        XCTAssertEqual(session?.messages.map(\.text), ["refactor the parser", "Refactor done, tests pass."])
        XCTAssertEqual(session?.displayTitle, "Parser refactor · repo")
    }

    func testCodexPidgyOriginatorIsExcluded() {
        let data = jsonl([
            codexMeta(originator: "pidgy"),
            codexMessage("user", "summarize", kind: "input_text", ts: "2026-11-01T10:00:04.000Z")
        ])
        XCTAssertNil(CodexRolloutParser.parse(data: data, fallbackSessionID: "x"))
    }

    func testCodexThreadIndex() {
        let data = jsonl([
            #"{"id":"C1","thread_name":"Parser refactor","updated_at":"2026-11-01T10:00:00Z"}"#,
            #"{"id":"C2","thread_name":"","updated_at":"2026-11-01T10:00:00Z"}"#
        ])
        XCTAssertEqual(CodexRolloutParser.parseThreadIndex(data), ["C1": "Parser refactor"])
    }

    // MARK: - Incremental cursor

    func testPlanTakesOnlyChangedFilesAndBoundsFirstSync() {
        let now = Date()
        func file(_ name: String, ageDays: Double, size: Int64) -> AgentSessionFile {
            AgentSessionFile(
                agent: .claudeCode,
                url: URL(fileURLWithPath: "/tmp/\(name).jsonl"),
                size: size,
                modified: now.addingTimeInterval(-ageDays * 86400)
            )
        }
        let recent = file("recent", ageDays: 1, size: 100)
        let old = file("old", ageDays: 30, size: 100)
        let known = file("known", ageDays: 2, size: 100)

        // First sync: only sessions active in the last 14 days.
        XCTAssertEqual(AgentSessionScanner.plan(files: [recent, old, known], knownSignatures: [:], now: now).map(\.path),
                       [recent.path, known.path])

        // Later: unchanged files are skipped, grown files come back even if old.
        let signatures = [recent.path: recent.signature, known.path: known.signature]
        XCTAssertTrue(AgentSessionScanner.plan(files: [recent, old, known], knownSignatures: signatures, now: now).isEmpty)
        let grown = file("known", ageDays: 2, size: 250)
        XCTAssertEqual(AgentSessionScanner.plan(files: [grown], knownSignatures: signatures, now: now).map(\.path), [known.path])
    }

    func testStateStoreCommitsSignatures() throws {
        let suite = "pidgy.tests.agentSessions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AgentSessionStateStore(agent: .codex, defaults: defaults)
        let file = AgentSessionFile(agent: .codex, url: URL(fileURLWithPath: "/tmp/rollout-x.jsonl"), size: 5, modified: Date())
        XCTAssertTrue(store.signatures().isEmpty)
        store.commit([file])
        XCTAssertEqual(store.signatures()[file.path], file.signature)
    }

    func testSettleWindow() {
        let now = Date()
        let fresh = AgentSessionFile(agent: .claudeCode, url: URL(fileURLWithPath: "/tmp/a.jsonl"), size: 1, modified: now.addingTimeInterval(-5))
        let quiet = AgentSessionFile(agent: .claudeCode, url: URL(fileURLWithPath: "/tmp/b.jsonl"), size: 1, modified: now.addingTimeInterval(-300))
        XCTAssertFalse(fresh.isSettled(now: now))
        XCTAssertTrue(quiet.isSettled(now: now))
    }

    // MARK: - End to end over a temp directory

    func testAdapterReadsTempDirectoryAndMapsDirections() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pidgy-agent-\(UUID().uuidString)")
        let projects = root.appendingPathComponent(".claude/projects/-Users-me-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = projects.appendingPathComponent("S1.jsonl")
        try jsonl([
            claudeUser("u1", "add retries", ts: "2026-11-01T10:00:00.000Z"),
            claudeAssistant("a1", blocks: #"[{"type":"text","text":"Which backoff do you want?"}]"#, ts: "2026-11-01T10:00:05.000Z")
        ]).write(to: file)
        // Age the file so the trailing reply counts as settled.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: file.path)

        let locations = AgentSessionLocations(
            claudeConfigDir: root.appendingPathComponent(".claude"),
            claudeDesktopSessionsDir: root.appendingPathComponent("desktop"),
            codexHome: root.appendingPathComponent(".codex")
        )
        let files = AgentSessionScanner.discover(agent: .claudeCode, locations: locations)
        XCTAssertEqual(files.count, 1)
        let adapter = AgentSessionAdapter(agent: .claudeCode, files: files, locations: locations, ownerName: "Pat")
        let page = try await adapter.listConversations(cursor: nil, limit: 10)
        let conversation = try XCTUnwrap(page.conversations.first)
        XCTAssertEqual(conversation.kind, .thread)
        XCTAssertEqual(conversation.source, .claudeCode)
        XCTAssertEqual(conversation.title, "add retries · proj")

        let messages = try await adapter.fetchMessages(conversation: conversation, cursor: nil, limit: 50).messages
        XCTAssertEqual(messages.map(\.isOutgoing), [true, false])
        XCTAssertEqual(messages.map(\.senderName), ["Pat", "Claude"])
        XCTAssertEqual(messages[0].senderExternalID, AgentSessionKind.accountExternalID)
    }

    // MARK: - Open session

    func testResumeCommandsAndQuoting() {
        XCTAssertEqual(
            AgentSessionLauncher.shellCommand(agent: .claudeCode, sessionID: "abc-123", cwd: "/Users/me/my proj"),
            "cd '/Users/me/my proj' && claude --resume abc-123"
        )
        XCTAssertEqual(
            AgentSessionLauncher.shellCommand(agent: .codex, sessionID: "abc-123", cwd: "/a/it's"),
            "cd '/a/it'\\''s' && codex resume abc-123"
        )
        XCTAssertNil(AgentSessionLauncher.shellCommand(agent: .codex, sessionID: "x; rm -rf ~", cwd: nil))
    }

    func testSourceKindRawValuesAndPromptIsolation() {
        XCTAssertEqual(MessageSourceKind.claudeCode.rawValue, "claude_code")
        XCTAssertEqual(MessageSourceKind.codex.displayName, "Codex")
        let chat = FactExtractionPrompt.contextBlock(
            myName: "Pat", myUsername: nil, chatTitle: "t", chatType: "x",
            sourceKind: .telegram, openLoops: []
        )
        XCTAssertFalse(chat.contains("AGENT SESSION RULES"))
        let agent = FactExtractionPrompt.contextBlock(
            myName: "Pat", myUsername: nil, chatTitle: "t", chatType: "x",
            sourceKind: .claudeCode, openLoops: []
        )
        XCTAssertTrue(agent.contains("AGENT SESSION RULES"))
    }
}
