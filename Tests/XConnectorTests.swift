import XCTest
@testable import Pidgy

final class XConnectorTests: XCTestCase {
    // MARK: - PKCE / state

    func testPKCEChallengeMatchesRFC7636Vector() {
        // RFC 7636 appendix B.
        XCTAssertEqual(
            XOAuth.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        )
    }

    func testRandomStringsAreURLSafeAndUnique() {
        let a = XOAuth.randomURLSafeString(byteCount: 32)
        let b = XOAuth.randomURLSafeString(byteCount: 32)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.count, 43)
        XCTAssertNil(a.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
    }

    // MARK: - Authorize URL / token requests

    func testAuthorizationURLCarriesPKCEAndReadOnlyScopes() throws {
        let url = try XCTUnwrap(XOAuth.authorizationURL(clientId: "cid", state: "st", codeChallenge: "chal"))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "x.com")
        XCTAssertEqual(components.path, "/i/oauth2/authorize")
        let q = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q["response_type"], "code")
        XCTAssertEqual(q["client_id"], "cid")
        XCTAssertEqual(q["redirect_uri"], "http://127.0.0.1:53683/x/callback")
        XCTAssertEqual(q["scope"], "dm.read tweet.read users.read offline.access")
        XCTAssertEqual(q["state"], "st")
        XCTAssertEqual(q["code_challenge"], "chal")
        XCTAssertEqual(q["code_challenge_method"], "S256")
        XCTAssertNil(q["client_secret"])
        XCTAssertFalse(XOAuth.scopes.contains { $0.contains("write") || $0 == "dm.write" })
    }

    func testTokenRequestFieldsAreAPublicClient() {
        let exchange = XOAuth.exchangeFields(clientId: "cid", code: "c", verifier: "v")
        XCTAssertEqual(exchange["grant_type"], "authorization_code")
        XCTAssertEqual(exchange["code_verifier"], "v")
        XCTAssertEqual(exchange["redirect_uri"], XOAuth.redirectURI)
        XCTAssertNil(exchange["client_secret"])

        let refresh = XOAuth.refreshFields(clientId: "cid", refreshToken: "r1")
        XCTAssertEqual(refresh["grant_type"], "refresh_token")
        XCTAssertEqual(refresh["refresh_token"], "r1")
        XCTAssertNil(refresh["client_secret"])

        let body = String(data: XOAuth.formBody(["a": "x y&z"])!, encoding: .utf8)
        XCTAssertEqual(body, "a=x%20y%26z")
    }

    func testTokenResponseDecodesRotatedRefreshToken() throws {
        let data = Data("""
        {"token_type":"bearer","expires_in":7200,"access_token":"A2","scope":"dm.read tweet.read users.read offline.access","refresh_token":"R2"}
        """.utf8)
        let token = try XOAuth.tokenResponse(from: data, statusCode: 200)
        XCTAssertEqual(token.accessToken, "A2")
        XCTAssertEqual(token.refreshToken, "R2")
        XCTAssertEqual(token.expiresIn, 7200)
    }

    func testTokenErrorSurfacesDescription() {
        let data = Data(#"{"error":"invalid_request","error_description":"Value passed for the token was invalid."}"#.utf8)
        XCTAssertThrowsError(try XOAuth.tokenResponse(from: data, statusCode: 400)) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "X couldn't complete sign-in: Value passed for the token was invalid."
            )
        }
        XCTAssertThrowsError(try XOAuth.tokenResponse(from: Data("nope".utf8), statusCode: 200))
    }

    func testRefreshRotationPersistsBothTokensTogether() throws {
        let keys: [KeychainManager.Key] = [.xAccessToken, .xRefreshToken, .xTokenExpiry]
        let saved = keys.map { ($0, try? KeychainManager.retrieve(for: $0)) }
        defer {
            for (key, value) in saved {
                if let value { try? KeychainManager.save(value, for: key) } else { try? KeychainManager.delete(for: key) }
            }
        }
        let rotated = XOAuthToken(accessToken: "A2", expiresIn: 7200, refreshToken: "R2", scope: nil, tokenType: "bearer")
        try XCredentialStore.saveTokens(rotated, previousRefresh: "R1", now: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(try KeychainManager.retrieve(for: .xAccessToken), "A2")
        XCTAssertEqual(try KeychainManager.retrieve(for: .xRefreshToken), "R2")
        XCTAssertEqual(try KeychainManager.retrieve(for: .xTokenExpiry), "8200.0")

        // A response without a refresh token keeps the previous one.
        let noRefresh = XOAuthToken(accessToken: "A3", expiresIn: 60, refreshToken: nil, scope: nil, tokenType: "bearer")
        try XCredentialStore.saveTokens(noRefresh, previousRefresh: "R2")
        XCTAssertEqual(try KeychainManager.retrieve(for: .xRefreshToken), "R2")
    }

    // MARK: - dm_events decoding -> canonical

    private let me = ExternalSourceAccount(externalID: "100", displayName: "@me", email: nil)

    private func event(
        _ id: String, conv: String, sender: String, text: String?, created: String,
        type: String = "MessageCreate", participants: [String]? = nil
    ) -> XDMEvent {
        XDMEvent(
            id: id, eventType: type, text: text, createdAt: created,
            senderId: sender, dmConversationId: conv, participantIds: participants
        )
    }

    func testDMEventsPageDecoding() throws {
        let json = """
        {"data":[
          {"id":"3","event_type":"MessageCreate","text":"hi","created_at":"2026-11-20T10:00:00.000Z","sender_id":"200","dm_conversation_id":"100-200"},
          {"id":"2","event_type":"ParticipantsJoin","created_at":"2026-11-19T10:00:00.000Z","dm_conversation_id":"555","participant_ids":["100","200","300"]}
        ],
         "includes":{"users":[{"id":"200","name":"Ada","username":"ada","profile_image_url":"https://x/a.jpg"}]},
         "meta":{"result_count":2,"next_token":"tok"}}
        """
        let page = try JSONDecoder().decode(XDMEventsPage.self, from: Data(json.utf8))
        XCTAssertEqual(page.data?.count, 2)
        XCTAssertEqual(page.meta?.nextToken, "tok")
        XCTAssertEqual(page.includes?.users?.first?.label, "Ada")
        XCTAssertTrue(page.data![0].isMessageCreate)
        XCTAssertFalse(page.data![1].isMessageCreate)
        XCTAssertNotNil(page.data![0].createdDate)
        XCTAssertEqual(page.data![1].participantIds, ["100", "200", "300"])
    }

    func testGroupingBuildsDirectAndGroupConversations() {
        let users = [
            "200": XUser(id: "200", name: "Ada", username: "ada", profileImageUrl: "https://x/a.jpg"),
            "300": XUser(id: "300", name: nil, username: "bob", profileImageUrl: nil),
            "400": XUser(id: "400", name: "Cy", username: "cy", profileImageUrl: nil)
        ]
        let events = [
            // newest first, as X returns them
            event("6", conv: "999", sender: "400", text: "group msg 2", created: "2026-11-20T12:00:00.000Z", participants: ["100", "300", "400"]),
            event("5", conv: "100-200", sender: "100", text: "my reply", created: "2026-11-20T11:00:00.000Z"),
            event("4", conv: "100-200", sender: "200", text: "ping", created: "2026-11-20T10:00:00.000Z"),
            event("3", conv: "999", sender: "300", text: "group msg 1", created: "2026-11-20T09:00:00.000Z"),
            event("2", conv: "100-200", sender: "200", text: "joined", created: "2026-11-20T08:00:00.000Z", type: "ParticipantsJoin"),
            event("1", conv: "100-200", sender: "200", text: nil, created: "2026-11-20T07:00:00.000Z")
        ]
        let grouped = XSourceAdapter.group(events: events, users: users, me: me)
        XCTAssertEqual(grouped.count, 2)

        let direct = grouped.first { $0.conversation.externalID == "100-200" }!
        XCTAssertEqual(direct.conversation.kind, .direct)
        XCTAssertEqual(direct.conversation.title, "Ada")
        XCTAssertEqual(direct.conversation.avatarURL, "https://x/a.jpg")
        XCTAssertEqual(direct.messages.map(\.externalID), ["4", "5"], "chronological, MessageCreate with text only")
        XCTAssertEqual(direct.messages.map(\.isOutgoing), [false, true])
        XCTAssertEqual(direct.messages[0].senderName, "Ada")
        XCTAssertEqual(direct.messages[1].senderName, "@me")
        XCTAssertEqual(direct.conversation.source, .x)

        let group = grouped.first { $0.conversation.externalID == "999" }!
        XCTAssertEqual(group.conversation.kind, .group)
        XCTAssertEqual(group.conversation.title, "@bob, Cy")
        XCTAssertEqual(group.messages.count, 2)
        XCTAssertTrue(group.messages.allSatisfy { !$0.isOutgoing })
        XCTAssertEqual(
            group.conversation.accountID,
            CanonicalID.account(source: .x, externalID: "100")
        )
    }

    func testConversationKindHeuristics() {
        XCTAssertEqual(XSourceAdapter.conversationKind(conversationId: "1-2", participantIds: ["1", "2"]), .direct)
        XCTAssertEqual(XSourceAdapter.conversationKind(conversationId: "77", participantIds: ["1", "2", "3"]), .group)
        XCTAssertEqual(XSourceAdapter.conversationKind(conversationId: "77", participantIds: ["1"]), .group)
    }

    func testDMEventsURLShape() throws {
        let url = XSourceAdapter.dmEventsURL(paginationToken: "tok", maxResults: 500)
        let q = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!
            .queryItems!.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(url.host, "api.x.com")
        XCTAssertEqual(url.path, "/2/dm_events")
        XCTAssertEqual(q["dm_event.fields"], "id,text,event_type,created_at,sender_id,dm_conversation_id,participant_ids")
        XCTAssertEqual(q["expansions"], "sender_id,participant_ids")
        XCTAssertEqual(q["user.fields"], "name,username,profile_image_url")
        XCTAssertEqual(q["max_results"], "100")
        XCTAssertEqual(q["pagination_token"], "tok")
    }

    // MARK: - Cap + stop-at-seen

    private func pages(
        total: Int,
        pageSize: Int = 100,
        idFor: @escaping (Int) -> String,
        createdFor: @escaping (Int) -> String
    ) -> @Sendable (String?, Int) async throws -> XDMEventsPage {
        let counter = Counter()
        return { token, maxResults in
            let start = Int(token ?? "0")!
            await counter.record(maxResults)
            let end = min(total, start + maxResults)
            let events = (start..<end).map { i in
                XDMEvent(
                    id: idFor(i), eventType: "MessageCreate", text: "m\(i)",
                    createdAt: createdFor(i), senderId: "200", dmConversationId: "100-200", participantIds: nil
                )
            }
            return XDMEventsPage(data: events, includes: nil, meta: .init(nextToken: end < total ? String(end) : nil, resultCount: events.count))
        }
    }

    private actor Counter {
        private(set) var requests: [Int] = []
        func record(_ n: Int) { requests.append(n) }
    }

    private static let iso = ISO8601DateFormatter()

    func testFirstSyncStopsAtThirtyDayWindow() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // Event i is i days old; 0..29 within window, 30+ outside.
        let fetch = pages(
            total: 80,
            idFor: { String(1_000 - $0) },
            createdFor: { Self.iso.string(from: now.addingTimeInterval(-Double($0) * 86_400 - 3_600)) }
        )
        let result = try await XDMCollector.collect(cursor: nil, now: now, fetchPage: fetch)
        XCTAssertEqual(result.events.count, 30)
        XCTAssertEqual(result.newestEventId, "1000")
        XCTAssertFalse(result.reachedCap)
    }

    func testFirstSyncCapsAtOneThousandEvents() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recent = Self.iso.string(from: now.addingTimeInterval(-3_600))
        let fetch = pages(total: 5_000, idFor: { String(10_000 - $0) }, createdFor: { _ in recent })
        let result = try await XDMCollector.collect(cursor: nil, now: now, fetchPage: fetch)
        XCTAssertEqual(result.events.count, 1_000)
        XCTAssertEqual(result.eventsRead, 1_000)
        XCTAssertTrue(result.reachedCap)
    }

    func testCapShrinksFinalPageRequest() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recent = Self.iso.string(from: now.addingTimeInterval(-3_600))
        let counter = Counter()
        let base = pages(total: 5_000, idFor: { String(10_000 - $0) }, createdFor: { _ in recent })
        _ = try await XDMCollector.collect(cursor: nil, now: now, maxEvents: 250) { token, n in
            await counter.record(n)
            return try await base(token, n)
        }
        let requests = await counter.requests
        XCTAssertEqual(requests, [100, 100, 50])
    }

    func testIncrementalStopsAtSeenEventAndKeepsOnlyNewer() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recent = Self.iso.string(from: now.addingTimeInterval(-3_600))
        // ids 1000...901 newest-first; cursor has seen 990.
        let counter = Counter()
        let base = pages(total: 100, idFor: { String(1_000 - $0) }, createdFor: { _ in recent })
        let cursor = XSyncCursor(newestEventId: "990", newestCreatedAt: nil)
        let result = try await XDMCollector.collect(cursor: cursor, now: now) { token, n in
            await counter.record(n)
            return try await base(token, n)
        }
        XCTAssertEqual(result.events.map(\.id), (991...1_000).reversed().map(String.init))
        XCTAssertEqual(result.newestEventId, "1000")
        let requests = await counter.requests
        XCTAssertEqual(requests, [XDMPolicy.incrementalPageSize], "one small page, no further pagination")
        XCTAssertEqual(result.eventsRead, 25)
    }

    func testIncrementalWithNothingNewKeepsCursor() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recent = Self.iso.string(from: now.addingTimeInterval(-3_600))
        let fetch = pages(total: 10, idFor: { String(1_000 - $0) }, createdFor: { _ in recent })
        let cursor = XSyncCursor(newestEventId: "1000", newestCreatedAt: nil)
        let result = try await XDMCollector.collect(cursor: cursor, now: now, fetchPage: fetch)
        XCTAssertTrue(result.events.isEmpty)
        XCTAssertNil(result.newestEventId)
    }

    func testEventIDComparisonIsNumeric() {
        XCTAssertTrue(XSyncCursor.isNewer("1000", than: "999"))
        XCTAssertFalse(XSyncCursor.isNewer("999", than: "1000"))
        XCTAssertFalse(XSyncCursor.isNewer("5", than: "5"))
    }

    func testSyncCursorRoundTripsThroughSyncCursor() {
        let original = XSyncCursor(newestEventId: "42", newestCreatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(XSyncCursor(original.syncCursor), original)
        XCTAssertNil(XSyncCursor(SyncCursor(rawValue: "garbage")))
        XCTAssertNil(XSyncCursor(nil))
    }

    // MARK: - Rate limit + HTTP (URLProtocol stub)

    func testBackoffDelayFromResetHeader() {
        let now = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(XAPIClient.backoffDelay(resetHeader: "1030", now: now), 31)
        XCTAssertEqual(XAPIClient.backoffDelay(resetHeader: "900", now: now), 1)
        XCTAssertEqual(XAPIClient.backoffDelay(resetHeader: nil, now: now), 60)
        XCTAssertEqual(XAPIClient.backoffDelay(resetHeader: "soon", now: now), 60)
    }

    func testClientRetriesAfter429ThenSucceeds() async throws {
        let sleeps = SleepRecorder()
        XStubProtocol.handler = { request, attempt in
            if attempt == 0 {
                return (429, ["x-rate-limit-reset": "1030"], Data())
            }
            return (200, [:], Data(#"{"data":{"id":"100","username":"me"}}"#.utf8))
        }
        let adapter = try XSourceAdapter(
            accessToken: "tok",
            session: Self.stubSession(),
            sleep: { await sleeps.record($0) }
        )
        let account = try await adapter.currentAccount()
        XCTAssertEqual(account.externalID, "100")
        XCTAssertEqual(account.displayName, "@me")
        let recorded = await sleeps.values
        XCTAssertEqual(recorded.count, 1)
        XCTAssertGreaterThan(recorded[0], 0)
    }

    func testClientGivesUpOnExcessiveBackoffAndMapsAuthErrors() async throws {
        let far = String(Int(Date().timeIntervalSince1970) + 3 * 3_600)
        XStubProtocol.handler = { _, _ in (429, ["x-rate-limit-reset": far], Data()) }
        let adapter = try XSourceAdapter(accessToken: "tok", session: Self.stubSession(), sleep: { _ in })
        do {
            _ = try await adapter.currentAccount()
            XCTFail("expected rate-limit error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Rate limited"))
        }

        XStubProtocol.handler = { _, _ in
            (403, [:], Data(#"{"title":"Forbidden","detail":"Your account has no credits."}"#.utf8))
        }
        let forbidden = try XSourceAdapter(accessToken: "tok", session: Self.stubSession(), sleep: { _ in })
        do {
            _ = try await forbidden.currentAccount()
            XCTFail("expected api error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no credits"))
        }
    }

    func testAdapterEndToEndWithStubbedAPI() async throws {
        let now = Date()
        let stamp = XConnectorTests.iso.string(from: now.addingTimeInterval(-3_600))
        XStubProtocol.handler = { request, _ in
            let path = request.url!.path
            if path == "/2/users/me" {
                return (200, [:], Data(#"{"data":{"id":"100","name":"Me","username":"me"}}"#.utf8))
            }
            let token = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "pagination_token" }?.value
            if token == nil {
                return (200, [:], Data("""
                {"data":[{"id":"12","event_type":"MessageCreate","text":"second","created_at":"\(stamp)","sender_id":"100","dm_conversation_id":"100-200"}],
                 "includes":{"users":[{"id":"200","name":"Ada","username":"ada"}]},
                 "meta":{"next_token":"p2","result_count":1}}
                """.utf8))
            }
            return (200, [:], Data("""
            {"data":[{"id":"11","event_type":"MessageCreate","text":"first","created_at":"\(stamp)","sender_id":"200","dm_conversation_id":"100-200"}],
             "meta":{"result_count":1}}
            """.utf8))
        }
        let adapter = try XSourceAdapter(accessToken: "tok", session: Self.stubSession(), now: now)
        let page = try await adapter.listConversations(cursor: nil, limit: 100)
        XCTAssertEqual(page.conversations.count, 1)
        XCTAssertNil(page.nextCursor)
        let conversation = page.conversations[0]
        XCTAssertEqual(conversation.kind, .direct)
        let messages = try await adapter.fetchMessages(conversation: conversation, cursor: nil, limit: 100).messages
        XCTAssertEqual(messages.map(\.text), ["first", "second"])
        XCTAssertEqual(adapter.cursorToCommit?.newestEventId, "12")
        XCTAssertEqual(adapter.eventsRead, 2)
    }

    private static func stubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XStubProtocol.self]
        XStubProtocol.reset()
        return URLSession(configuration: configuration)
    }
}

private actor SleepRecorder {
    private(set) var values: [TimeInterval] = []
    func record(_ value: TimeInterval) { values.append(value) }
}

private final class XStubProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest, Int) -> (Int, [String: String], Data)
    nonisolated(unsafe) static var handler: Handler?
    nonisolated(unsafe) private static var attempts = 0
    private static let lock = NSLock()

    static func reset() {
        lock.lock(); attempts = 0; lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let attempt = Self.attempts
        Self.attempts += 1
        Self.lock.unlock()
        let (status, headers, data) = Self.handler!(request, attempt)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
