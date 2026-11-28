import XCTest
@testable import Pidgy

final class LocalAgentTests: XCTestCase {
    private func result(_ stdout: String, stderr: String = "", status: Int32 = 0) -> LocalAgentProcessResult {
        LocalAgentProcessResult(status: status, stdout: Data(stdout.utf8), stderr: Data(stderr.utf8))
    }

    // MARK: Claude Code

    func testClaudeReplyReadsResultAndTotalInputTokens() throws {
        let json = #"{"type":"result","subtype":"success","is_error":false,"result":"{\"items\":[]}","usage":{"input_tokens":10,"cache_read_input_tokens":90,"cache_creation_input_tokens":5,"output_tokens":7}}"#
        let reply = try LocalAgentProvider.parseClaude(result(json))
        XCTAssertEqual(reply.text, #"{"items":[]}"#)
        XCTAssertEqual(reply.usage?.inputTokens, 105)
        XCTAssertEqual(reply.usage?.cachedInputTokens, 90)
        XCTAssertEqual(reply.usage?.outputTokens, 7)
    }

    func testClaudeUsageLimitBecomesRateLimitedWithReset() {
        let reset = Int(Date().timeIntervalSince1970) + 3_600
        let json = #"{"type":"result","is_error":true,"result":"Claude AI usage limit reached|\#(reset)"}"#
        XCTAssertThrowsError(try LocalAgentProvider.parseClaude(result(json, status: 1))) { error in
            guard case AIError.rateLimited(let retryAfter) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(retryAfter ?? 0, 3_600, accuracy: 5)
        }
    }

    func testClaudeOtherErrorsAreNotRateLimits() {
        let json = #"{"type":"result","is_error":true,"result":"Invalid model name"}"#
        XCTAssertThrowsError(try LocalAgentProvider.parseClaude(result(json, status: 1))) { error in
            guard case AIError.httpError(_, let message) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(message, "Invalid model name")
        }
    }

    func testClaudeNonJSONOutputSurfacesStderr() {
        XCTAssertThrowsError(try LocalAgentProvider.parseClaude(result("", stderr: "not logged in", status: 1))) { error in
            guard case AIError.httpError(1, let message) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(message, "not logged in")
        }
    }

    // MARK: Codex

    func testCodexReplyPrefersLastMessageFileAndReadsUsage() throws {
        let stdout = """
        {"type":"thread.started","thread_id":"t"}
        {"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"from events"}}
        {"type":"turn.completed","usage":{"input_tokens":200,"cached_input_tokens":150,"output_tokens":4,"reasoning_output_tokens":6}}
        """
        let reply = try LocalAgentProvider.parseCodex(result(stdout), lastMessage: "from file")
        XCTAssertEqual(reply.text, "from file")
        XCTAssertEqual(reply.usage?.inputTokens, 200)
        XCTAssertEqual(reply.usage?.outputTokens, 10)
        let fallback = try LocalAgentProvider.parseCodex(result(stdout), lastMessage: "")
        XCTAssertEqual(fallback.text, "from events")
    }

    func testCodexFailedTurnWithUsageLimitIsRateLimited() {
        let stdout = #"{"type":"turn.failed","error":{"message":"You've hit your usage limit. Try again later."}}"#
        XCTAssertThrowsError(try LocalAgentProvider.parseCodex(result(stdout, status: 1), lastMessage: "")) { error in
            guard case AIError.rateLimited = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: Sign-in detection

    func testClaudeStatusParsing() {
        let signedIn = LocalAgentStatusProbe.parseClaudeStatus(
            Data(#"{"loggedIn":true,"authMethod":"claude.ai","email":"me@example.com","subscriptionType":"max"}"#.utf8),
            binary: "/x/claude"
        )
        XCTAssertTrue(signedIn.isReady)
        XCTAssertEqual(signedIn.accountLabel, "me@example.com · max")
        let signedOut = LocalAgentStatusProbe.parseClaudeStatus(Data(#"{"loggedIn":false}"#.utf8), binary: "/x/claude")
        XCTAssertTrue(signedOut.isInstalled)
        XCTAssertFalse(signedOut.isReady)
        XCTAssertNotNil(signedOut.problem)
    }

    func testCodexStatusParsing() {
        let ready = LocalAgentStatusProbe.parseCodexStatus("Logged in using ChatGPT\n", exitCode: 0, binary: "/x/codex")
        XCTAssertTrue(ready.isReady)
        XCTAssertEqual(ready.accountLabel, "Logged in using ChatGPT")
        let missing = LocalAgentStatusProbe.parseCodexStatus("Not logged in\n", exitCode: 1, binary: "/x/codex")
        XCTAssertFalse(missing.isReady)
    }

    // MARK: Environment + routing

    func testEnvironmentStripsKeysAndTagsPidgyCalls() {
        let env = LocalAgentLocator.environment(for: URL(fileURLWithPath: "/opt/tools/bin/claude"))
        XCTAssertNil(env["ANTHROPIC_API_KEY"])
        XCTAssertNil(env["OPENAI_API_KEY"])
        XCTAssertNil(env["CLAUDECODE"])
        XCTAssertEqual(env["CLAUDE_CODE_ENTRYPOINT"], "pidgy")
        XCTAssertEqual(env["CODEX_INTERNAL_ORIGINATOR_OVERRIDE"], "pidgy")
        XCTAssertTrue(env["PATH"]?.hasPrefix("/opt/tools/bin:") == true)
    }

    func testOnlyInteractiveKindsSkipTheBackgroundQueue() {
        XCTAssertTrue(LocalAgentProvider.isInteractive(.answerEngine))
        XCTAssertTrue(LocalAgentProvider.isInteractive(.queryPlanning))
        XCTAssertFalse(LocalAgentProvider.isInteractive(.factExtraction))
        XCTAssertFalse(LocalAgentProvider.isInteractive(.summary))
    }

    // MARK: Gate

    func testGatePausesEverythingAfterAUsageLimit() async throws {
        let gate = LocalAgentGate(limit: 1)
        do {
            _ = try await gate.run(interactive: false) { () -> String in throw AIError.rateLimited(retryAfter: 600) }
            XCTFail("expected rate limit")
        } catch AIError.rateLimited {}
        let paused = await gate.pausedUntil
        XCTAssertNotNil(paused)
        do {
            _ = try await gate.run(interactive: true) { "should not run" }
            XCTFail("paused gate must refuse interactive calls too")
        } catch AIError.rateLimited {}
        await gate.clearPause()
        let value = try await gate.run(interactive: true) { "ok" }
        XCTAssertEqual(value, "ok")
    }

    func testGateLimitsConcurrentBackgroundWork() async throws {
        let gate = LocalAgentGate(limit: 2)
        let counter = ConcurrencyCounter()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    _ = try await gate.run(interactive: false) { () -> Int in
                        await counter.enter()
                        try await Task.sleep(for: .milliseconds(30))
                        await counter.leave()
                        return 0
                    }
                }
            }
            try await group.waitForAll()
        }
        let peak = await counter.peak
        XCTAssertLessThanOrEqual(peak, 2)
        XCTAssertGreaterThanOrEqual(peak, 1)
    }

    // MARK: Engine selection

    @MainActor
    func testTestingServiceNeverProbesRealCLIs() async {
        let service = AIService(testingProvider: NoAIProvider(), providerType: .none, isConfigured: false)
        let statuses = await service.refreshEngineStatus()
        XCTAssertTrue(statuses.isEmpty)
        XCTAssertFalse(service.isConfigured)
    }
}

private actor ConcurrencyCounter {
    private(set) var current = 0
    private(set) var peak = 0
    func enter() { current += 1; peak = max(peak, current) }
    func leave() { current -= 1 }
}
