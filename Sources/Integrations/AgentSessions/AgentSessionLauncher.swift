import AppKit
import Foundation

/// "Open session": resumes a coding-agent session in Terminal.
enum AgentSessionLauncher {
    /// `cd '<cwd>' && claude --resume <id>`. The id is restricted to the
    /// characters real session ids use, and cwd is single-quoted, so neither
    /// can inject shell syntax into the generated script.
    static func shellCommand(agent: AgentSessionKind, sessionID: String, cwd: String?) -> String? {
        guard !sessionID.isEmpty,
              sessionID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        let resume = agent.resumeCommand(sessionID: sessionID)
        guard let cwd, !cwd.isEmpty else { return resume }
        return "cd \(singleQuoted(cwd)) && \(resume)"
    }

    static func singleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Finds the working directory a session ran in by reading its file.
    static func locateCwd(
        agent: AgentSessionKind,
        sessionID: String,
        locations: AgentSessionLocations = .current()
    ) -> String? {
        let fm = FileManager.default
        switch agent {
        case .claudeCode:
            guard let projects = try? fm.contentsOfDirectory(
                at: locations.claudeProjectsDir, includingPropertiesForKeys: nil
            ) else { return nil }
            for dir in projects {
                let file = dir.appendingPathComponent("\(sessionID).jsonl")
                if fm.fileExists(atPath: file.path), let cwd = firstCwd(in: file) { return cwd }
            }
            return nil
        case .codex:
            guard let walker = fm.enumerator(at: locations.codexSessionsDir, includingPropertiesForKeys: nil) else { return nil }
            for case let url as URL in walker where url.pathExtension == "jsonl" {
                guard url.lastPathComponent.hasSuffix("\(sessionID).jsonl") else { continue }
                if let cwd = firstCwd(in: url) { return cwd }
            }
            return nil
        }
    }

    /// Reads only the head of the file: cwd is on the first records.
    private static func firstCwd(in url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
        for record in AgentJSONL.records(from: head) {
            if let cwd = record["cwd"] as? String, !cwd.isEmpty { return cwd }
            if let payload = record["payload"] as? [String: Any],
               let cwd = payload["cwd"] as? String, !cwd.isEmpty { return cwd }
        }
        return nil
    }

    /// Opens Terminal on a temp `.command` file (works without Automation
    /// permission, unlike driving Terminal through AppleScript).
    @MainActor @discardableResult
    static func open(agent: AgentSessionKind, sessionID: String) -> Bool {
        let cwd = locateCwd(agent: agent, sessionID: sessionID)
        guard let command = shellCommand(agent: agent, sessionID: sessionID, cwd: cwd) else { return false }
        let script = "#!/bin/zsh -l\n\(command)\n"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pidgy-open-\(sessionID).command")
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        } catch {
            return false
        }
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            return NSWorkspace.shared.open(url)
        }
        NSWorkspace.shared.open([url], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
        return true
    }
}
