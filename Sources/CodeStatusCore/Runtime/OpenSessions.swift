import Foundation

/// A session its agent says is open. For Claude Code that is `claude agents --json`,
/// the listing it documents for reading session state from outside; for Codex, a
/// ``CodexChat``.
///
/// Hooks only speak when something happens. A session that finished before this
/// app started will say nothing until somebody types in it, and it is exactly the
/// one worth pointing at.
public struct OpenSession: Sendable, Equatable {
    public enum Status: Sendable, Equatable { case busy, idle, needsApproval, needsAnswer }

    public let id: String
    public var provider: AgentProvider = .claudeCode
    public let pid: pid_t?
    public let status: Status
    public let name: String?
    public let folder: String?
    public var host: HostApplication = .unknown

    public static func parse(_ data: Data) -> [OpenSession] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            // No pid means no process: finished background work, not an open session.
            guard let id = row["sessionId"] as? String, !id.isEmpty, let pid = row["pid"] as? Int
            else { return nil }
            let status: Status
            switch row["status"] as? String {
            case "busy": status = .busy
            case "waiting":
                status = row["waitingFor"] as? String == "permission prompt" ? .needsApproval : .needsAnswer
            case "idle": status = .idle
            default: return nil
            }
            return OpenSession(id: id, pid: pid_t(pid), status: status,
                               name: row["name"] as? String, folder: row["cwd"] as? String)
        }
    }
}

/// The last thing said in a transcript.
public struct LastTurn: Sendable, Equatable {
    /// The agent's closing words, or nil when the turn never got that far, as
    /// when the user interrupted it.
    public var text: String?
    public var at: Date?

    /// Nil when the session has no transcript: an empty chat nobody typed in.
    public static func read(
        sessionID: String,
        home: URL = URL(fileURLWithPath: NSHomeDirectory())
    ) -> LastTurn? {
        let projects = home.appendingPathComponent(".claude/projects", isDirectory: true)
            // Listing a folder does not follow a link, and dotfiles are often linked.
            .resolvingSymlinksInPath()
        let files = FileManager.default
        guard let folders = try? files.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil),
              let url = folders.map({ $0.appendingPathComponent("\(sessionID).jsonl") })
                .first(where: { files.fileExists(atPath: $0.path) }),
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }

        // Transcripts reach hundreds of megabytes; the end is all that matters.
        // A single huge record can fill the first window, hence the second.
        let size = (try? handle.seekToEnd()) ?? 0
        for window: UInt64 in [512 * 1024, 8 * 1024 * 1024] {
            let offset = size > window ? size - window : 0
            guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd()
            else { return nil }
            if let turn = last(in: data, startsMidRecord: offset > 0) { return turn }
            if offset == 0 { break }
        }
        return nil
    }

    static func last(in data: Data, startsMidRecord: Bool = false) -> LastTurn? {
        var lines = data.split(separator: UInt8(ascii: "\n"))
        if startsMidRecord, !lines.isEmpty { lines.removeFirst() }
        for line in lines.reversed() {
            guard line.range(of: Data("\"message\"".utf8)) != nil,
                  let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = row["type"] as? String, type == "assistant" || type == "user",
                  row["isSidechain"] as? Bool != true, row["isMeta"] as? Bool != true,
                  let message = row["message"] as? [String: Any]
            else { continue }

            let at = (row["timestamp"] as? String).flatMap {
                try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            }
            let parts = message["content"] as? [[String: Any]] ?? []
            if type == "assistant" {
                let text = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                    .joined(separator: "\n")
                if !text.isEmpty { return LastTurn(text: text, at: at) }
                // Thinking is written as its own record; keep looking behind it.
                if parts.contains(where: { $0["type"] as? String == "tool_use" }) { return LastTurn(at: at) }
                continue
            }
            // Anything from the user's side with no answer after it.
            return LastTurn(at: at)
        }
        return nil
    }
}
