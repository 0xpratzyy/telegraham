import Foundation
import AppKit

/// The coding agents Pidgy can run its AI through. Pidgy never holds an AI
/// credential: it runs the CLI the user already signed in to (`claude auth
/// login` / `codex login`) so every call rides the user's own Claude or
/// ChatGPT subscription.
enum LocalAgentKind: String, CaseIterable, Identifiable, Sendable, Codable {
    case claudeCode
    case codex

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        }
    }

    var binaryName: String {
        switch self {
        case .claudeCode: return "claude"
        case .codex: return "codex"
        }
    }

    var loginCommand: String {
        switch self {
        case .claudeCode: return "claude auth login"
        case .codex: return "codex login"
        }
    }

    var installURL: URL {
        switch self {
        case .claudeCode: return URL(string: "https://docs.claude.com/en/docs/claude-code/setup")!
        case .codex: return URL(string: "https://developers.openai.com/codex/cli")!
        }
    }

    var providerType: AIProviderConfig.ProviderType {
        switch self {
        case .claudeCode: return .claudeCode
        case .codex: return .codex
        }
    }

    var usageProvider: AIUsageProvider {
        switch self {
        case .claudeCode: return .claudeCode
        case .codex: return .codex
        }
    }

    /// The small, fast model of each plan. Pidgy runs everything on it by
    /// default so it barely touches the limits the user codes with.
    var defaultModel: String {
        switch self {
        case .claudeCode: return "haiku"
        case .codex: return "gpt-6-luna"
        }
    }

    /// Model used for background work (extraction, folds, classification).
    var defaultFastModel: String? { defaultModel }

    /// Model used for interactive answers (Ask Pidgy, summaries). Same small
    /// model; a user can raise it in Preferences › AI.
    var defaultSmartModel: String? { defaultModel }
}

/// What Pidgy found on this Mac for one agent.
struct LocalAgentStatus: Equatable, Sendable {
    let kind: LocalAgentKind
    let binaryPath: String?
    let isSignedIn: Bool
    /// e.g. "you@example.com · max" or "Logged in using ChatGPT".
    let accountLabel: String?
    /// Why it isn't usable yet, phrased for the user.
    let problem: String?

    var isInstalled: Bool { binaryPath != nil }
    var isReady: Bool { isInstalled && isSignedIn }

    static func missing(_ kind: LocalAgentKind) -> LocalAgentStatus {
        LocalAgentStatus(
            kind: kind,
            binaryPath: nil,
            isSignedIn: false,
            accountLabel: nil,
            problem: "\(kind.displayName) isn't installed on this Mac."
        )
    }
}

// MARK: - Settings

enum LocalAgentSettings {
    private static let engineKey = "pidgy.ai.engine"

    static var selectedEngine: LocalAgentKind? {
        get { UserDefaults.standard.string(forKey: engineKey).flatMap(LocalAgentKind.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: engineKey) }
    }

    /// True once the user explicitly turned AI off (vs never chosen).
    static var isDisabled: Bool {
        get { UserDefaults.standard.string(forKey: engineKey) == "off" }
        set {
            if newValue { UserDefaults.standard.set("off", forKey: engineKey) }
            else if isDisabled { UserDefaults.standard.removeObject(forKey: engineKey) }
        }
    }

    static func binaryOverride(for kind: LocalAgentKind) -> String? {
        nonEmpty(UserDefaults.standard.string(forKey: "pidgy.localAgent.\(kind.rawValue).path"))
    }

    static func setBinaryOverride(_ path: String?, for kind: LocalAgentKind) {
        UserDefaults.standard.set(nonEmpty(path), forKey: "pidgy.localAgent.\(kind.rawValue).path")
    }

    /// Last path found through the login shell — lets launch resolve the
    /// binary synchronously next time.
    static func cachedBinary(for kind: LocalAgentKind) -> String? {
        nonEmpty(UserDefaults.standard.string(forKey: "pidgy.localAgent.\(kind.rawValue).cachedPath"))
    }

    static func setCachedBinary(_ path: String?, for kind: LocalAgentKind) {
        UserDefaults.standard.set(nonEmpty(path), forKey: "pidgy.localAgent.\(kind.rawValue).cachedPath")
    }

    static func fastModel(for kind: LocalAgentKind) -> String? {
        nonEmpty(UserDefaults.standard.string(forKey: "pidgy.localAgent.\(kind.rawValue).fastModel")) ?? kind.defaultFastModel
    }

    static func smartModel(for kind: LocalAgentKind) -> String? {
        nonEmpty(UserDefaults.standard.string(forKey: "pidgy.localAgent.\(kind.rawValue).smartModel")) ?? kind.defaultSmartModel
    }

    static func setModels(fast: String?, smart: String?, for kind: LocalAgentKind) {
        UserDefaults.standard.set(nonEmpty(fast), forKey: "pidgy.localAgent.\(kind.rawValue).fastModel")
        UserDefaults.standard.set(nonEmpty(smart), forKey: "pidgy.localAgent.\(kind.rawValue).smartModel")
    }

    static func storedModelOverride(fast: Bool, for kind: LocalAgentKind) -> String {
        UserDefaults.standard.string(forKey: "pidgy.localAgent.\(kind.rawValue).\(fast ? "fastModel" : "smartModel")") ?? ""
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

// MARK: - Locating the CLIs

/// GUI apps don't inherit the user's shell PATH, so look in the places the
/// installers use, then ask a login shell.
enum LocalAgentLocator {
    static func candidateDirectories() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "\(home)/.local/bin",
            "\(home)/.claude/local",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.bun/bin",
            "\(home)/.volta/bin",
            "\(home)/Library/pnpm",
            "/Applications/Codex.app/Contents/Resources",
        ]
    }

    /// Fast, synchronous: override → cached → well-known directories.
    static func locateQuickly(_ kind: LocalAgentKind) -> URL? {
        let fm = FileManager.default
        if let override = LocalAgentSettings.binaryOverride(for: kind) {
            return fm.isExecutableFile(atPath: override) ? URL(fileURLWithPath: override) : nil
        }
        if let cached = LocalAgentSettings.cachedBinary(for: kind), fm.isExecutableFile(atPath: cached) {
            return URL(fileURLWithPath: cached)
        }
        for dir in candidateDirectories() {
            let path = "\(dir)/\(kind.binaryName)"
            if fm.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    /// Full lookup, including the user's login shell.
    static func locate(_ kind: LocalAgentKind) async -> URL? {
        if let quick = locateQuickly(kind) { return quick }
        guard LocalAgentSettings.binaryOverride(for: kind) == nil else { return nil }
        guard let result = try? await LocalAgentProcess.run(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-lc", "command -v \(kind.binaryName)"],
            stdin: nil,
            environment: ProcessInfo.processInfo.environment,
            timeout: 8
        ), result.status == 0 else { return nil }
        let path = String(decoding: result.stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline).last.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        LocalAgentSettings.setCachedBinary(path, for: kind)
        return URL(fileURLWithPath: path)
    }

    /// Environment for every agent process. Strips API keys so the CLI uses
    /// the subscription login, strips the parent agent's session variables
    /// (Pidgy may itself be launched from a Claude Code terminal), and tags
    /// the calls as Pidgy's so the agent-session reader can skip them.
    static func environment(for binary: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in [
            "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY",
            "CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_SSE_PORT", "CLAUDE_PID",
            "CLAUDE_CODE_ENTRYPOINT", "ELECTRON_RUN_AS_NODE", "CODEX_THREAD_ID", "CODEX_SANDBOX",
        ] {
            env.removeValue(forKey: key)
        }
        let existing = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        var path: [String] = [binary.deletingLastPathComponent().path]
        for dir in candidateDirectories() + existing where !path.contains(dir) { path.append(dir) }
        env["PATH"] = path.joined(separator: ":")
        env["CLAUDE_CODE_ENTRYPOINT"] = "pidgy"
        env["CODEX_INTERNAL_ORIGINATOR_OVERRIDE"] = "pidgy"
        env["DISABLE_AUTOUPDATER"] = "1"
        return env
    }

    /// A private, empty working directory so no project CLAUDE.md / AGENTS.md
    /// or repository is ever in the agent's context.
    static let workingDirectory: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pidgy-agent", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
}

// MARK: - Sign-in status

enum LocalAgentStatusProbe {
    static func status(of kind: LocalAgentKind) async -> LocalAgentStatus {
        guard let binary = await LocalAgentLocator.locate(kind) else { return .missing(kind) }
        let env = LocalAgentLocator.environment(for: binary)
        switch kind {
        case .claudeCode:
            guard let result = try? await LocalAgentProcess.run(
                executable: binary, arguments: ["auth", "status"], stdin: nil,
                environment: env, workingDirectory: LocalAgentLocator.workingDirectory, timeout: 20
            ) else {
                return LocalAgentStatus(kind: kind, binaryPath: binary.path, isSignedIn: false, accountLabel: nil,
                                        problem: "Pidgy couldn't run Claude Code.")
            }
            return parseClaudeStatus(result.stdout, binary: binary.path)
        case .codex:
            guard let result = try? await LocalAgentProcess.run(
                executable: binary, arguments: ["login", "status"], stdin: nil,
                environment: env, workingDirectory: LocalAgentLocator.workingDirectory, timeout: 20
            ) else {
                return LocalAgentStatus(kind: kind, binaryPath: binary.path, isSignedIn: false, accountLabel: nil,
                                        problem: "Pidgy couldn't run Codex.")
            }
            let text = (String(decoding: result.stdout, as: UTF8.self) + "\n" + String(decoding: result.stderr, as: UTF8.self))
            return parseCodexStatus(text, exitCode: result.status, binary: binary.path)
        }
    }

    static func parseClaudeStatus(_ data: Data, binary: String) -> LocalAgentStatus {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return LocalAgentStatus(kind: .claudeCode, binaryPath: binary, isSignedIn: false, accountLabel: nil,
                                    problem: "Run `claude auth login` in Terminal, then check again.")
        }
        let loggedIn = json["loggedIn"] as? Bool ?? false
        guard loggedIn else {
            return LocalAgentStatus(kind: .claudeCode, binaryPath: binary, isSignedIn: false, accountLabel: nil,
                                    problem: "Run `claude auth login` in Terminal, then check again.")
        }
        let label = [json["email"] as? String, json["subscriptionType"] as? String]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return LocalAgentStatus(kind: .claudeCode, binaryPath: binary, isSignedIn: true,
                                accountLabel: label.isEmpty ? nil : label, problem: nil)
    }

    static func parseCodexStatus(_ text: String, exitCode: Int32, binary: String) -> LocalAgentStatus {
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.lowercased().hasPrefix("logged in") }
        guard exitCode == 0, let line else {
            return LocalAgentStatus(kind: .codex, binaryPath: binary, isSignedIn: false, accountLabel: nil,
                                    problem: "Run `codex login` in Terminal, then check again.")
        }
        return LocalAgentStatus(kind: .codex, binaryPath: binary, isSignedIn: true, accountLabel: line, problem: nil)
    }
}

// MARK: - Process runner

struct LocalAgentProcessResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data
}

enum LocalAgentProcessError: LocalizedError {
    case timedOut(TimeInterval)

    var errorDescription: String? {
        switch self {
        case .timedOut(let seconds): return "The AI engine didn't answer within \(Int(seconds)) seconds."
        }
    }
}

enum LocalAgentProcess {
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var process: Process?
        var timedOut = false
        var out = Data()
        var err = Data()
    }

    static func run(
        executable: URL,
        arguments: [String],
        stdin: Data?,
        environment: [String: String],
        workingDirectory: URL? = nil,
        timeout: TimeInterval
    ) async throws -> LocalAgentProcessResult {
        let box = Box()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<LocalAgentProcessResult, Error>) in
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                process.environment = environment
                if let workingDirectory { process.currentDirectoryURL = workingDirectory }
                let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                process.standardInput = inPipe
                box.lock.lock(); box.process = process; box.lock.unlock()

                do { try process.run() } catch {
                    continuation.resume(throwing: error)
                    return
                }

                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                    box.lock.lock(); box.out = data; box.lock.unlock()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                    box.lock.lock(); box.err = data; box.lock.unlock()
                    group.leave()
                }
                DispatchQueue.global(qos: .utility).async {
                    if let stdin, !stdin.isEmpty { try? inPipe.fileHandleForWriting.write(contentsOf: stdin) }
                    try? inPipe.fileHandleForWriting.close()
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                    box.lock.lock(); defer { box.lock.unlock() }
                    if let p = box.process, p.isRunning { box.timedOut = true; p.terminate() }
                }
                DispatchQueue.global(qos: .utility).async {
                    process.waitUntilExit()
                    group.wait()
                    box.lock.lock()
                    let timedOut = box.timedOut, out = box.out, err = box.err
                    box.process = nil
                    box.lock.unlock()
                    if timedOut {
                        continuation.resume(throwing: LocalAgentProcessError.timedOut(timeout))
                    } else if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(returning: LocalAgentProcessResult(
                            status: process.terminationStatus, stdout: out, stderr: err
                        ))
                    }
                }
            }
        } onCancel: {
            box.lock.lock(); defer { box.lock.unlock() }
            if let p = box.process, p.isRunning { p.terminate() }
        }
    }
}

// MARK: - Shared throttle

/// One gate for every agent call. Background work runs at most `limit` at a
/// time so Pidgy never floods the user's subscription; when the CLI reports
/// a usage limit, everything pauses until the reset instead of hammering it.
/// Interactive calls (Ask Pidgy) skip the queue but respect the pause.
actor LocalAgentGate {
    static let shared = LocalAgentGate(limit: 2)

    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var pausedUntil: Date?

    init(limit: Int) { self.limit = limit }

    func run<T: Sendable>(interactive: Bool, _ operation: @Sendable () async throws -> T) async throws -> T {
        if let pausedUntil, pausedUntil > Date() {
            throw AIError.rateLimited(retryAfter: pausedUntil.timeIntervalSinceNow)
        }
        if !interactive { await acquire() }
        defer { if !interactive { release() } }
        do {
            return try await operation()
        } catch AIError.rateLimited(let retryAfter) {
            let until = Date().addingTimeInterval(max(60, retryAfter ?? 30 * 60))
            if pausedUntil == nil || until > (pausedUntil ?? .distantPast) { pausedUntil = until }
            throw AIError.rateLimited(retryAfter: retryAfter)
        }
    }

    func clearPause() { pausedUntil = nil }

    private func acquire() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { running = max(0, running - 1) }
        else { waiters.removeFirst().resume() }
    }
}

// MARK: - Terminal handoff

/// Opens Terminal on a command (sign-in, resuming a session). Uses a
/// throwaway `.command` file so no Apple Events permission is needed.
enum LocalAgentTerminal {
    static func run(_ command: String, in directory: String? = nil) {
        var script = "#!/bin/zsh -l\n"
        if let directory { script += "cd \(shellQuoted(directory)) || exit 1\n" }
        script += command + "\n"
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("pidgy-\(UUID().uuidString.prefix(8)).command")
        do {
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        } catch { return }
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
