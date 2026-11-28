import Foundation

/// Thin authenticated GET client for the X API v2. Unlike `HTTPSourceClient`
/// it (a) keeps X's own error `detail` for 402/403 (credit/tier problems are
/// common and must be actionable) and (b) honours 429 + `x-rate-limit-reset`.
struct XAPIClient: Sendable {
    static let maxRateLimitRetries = 2
    /// Never park a sync longer than this on a single 429.
    static let maxBackoff: TimeInterval = 15 * 60

    let bearerToken: String
    let session: URLSession
    let sleep: @Sendable (TimeInterval) async throws -> Void
    let now: @Sendable () -> Date

    init(
        bearerToken: String,
        session: URLSession = .shared,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        }
    ) throws {
        let token = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw SourceAdapterError.invalidCredential }
        self.bearerToken = token
        self.session = session
        self.now = now
        self.sleep = sleep
    }

    func data(url: URL) async throws -> Data {
        var attempt = 0
        while true {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 30
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw SourceAdapterError.invalidResponse }

            if (200..<300).contains(http.statusCode) { return data }

            if http.statusCode == 429 {
                let reset = http.value(forHTTPHeaderField: "x-rate-limit-reset")
                let wait = Self.backoffDelay(resetHeader: reset, now: now())
                if attempt < Self.maxRateLimitRetries, wait <= Self.maxBackoff {
                    attempt += 1
                    try await sleep(wait)
                    continue
                }
                throw SourceAdapterError.api(
                    source: .x,
                    message: "Rate limited by X. Pidgy will try again on the next sync."
                )
            }
            if http.statusCode == 401 { throw SourceAdapterError.invalidCredential }
            let message = Self.errorMessage(in: data) ?? "Request failed (HTTP \(http.statusCode))."
            throw SourceAdapterError.api(source: .x, message: message)
        }
    }

    /// Seconds to wait given X's `x-rate-limit-reset` (epoch seconds). Falls
    /// back to 60s when the header is absent or unparseable; adds 1s of slack.
    static func backoffDelay(resetHeader: String?, now: Date) -> TimeInterval {
        guard let resetHeader, let epoch = TimeInterval(resetHeader.trimmingCharacters(in: .whitespaces)) else {
            return 60
        }
        return max(1, epoch - now.timeIntervalSince1970 + 1)
    }

    static func errorMessage(in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let detail = object["detail"] as? String, !detail.isEmpty { return detail }
        if let errors = object["errors"] as? [[String: Any]],
           let message = errors.first?["message"] as? String { return message }
        if let title = object["title"] as? String, !title.isEmpty { return title }
        return object["error"] as? String
    }
}
