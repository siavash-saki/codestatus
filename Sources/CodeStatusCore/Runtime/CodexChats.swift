import Foundation

/// A chat in Codex, as the file Codex keeps of it says it stands.
///
/// Codex runs our hooks only once the user has approved them inside Codex, and
/// the ChatGPT extension gives a chat no process of its own to notice. The file
/// needs neither: it records when each turn starts and ends, and the last message.
public struct CodexChat: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case working
        /// Codex put a question to the user and has no answer yet. It may go on
        /// with whatever does not depend on the answer.
        case asking(call: String)
        /// The turn ran to its end; these are the closing words, when recorded.
        case ended(String?)
        /// The user stopped the turn.
        case interrupted
        /// Codex went away in the middle of the turn.
        case cut
    }

    public let id: String
    public let folder: String?
    public let host: HostApplication
    /// Codex's own id for the latest turn.
    public let turn: String
    public let phase: Phase
    /// When the turn got to this phase.
    public let at: Date
    /// The Codex process that has the chat open. Many chats share one.
    public var pid: pid_t?
}

public extension CodexChat {
    var sessionID: SessionID { .provider(.codex, id) }

    /// The chat as an entry for the list, for when we first come across it.
    var asOpenSession: OpenSession {
        let status: OpenSession.Status = switch phase {
        case .working: .busy
        case .asking: .needsAnswer
        case .ended, .interrupted, .cut: .idle
        }
        return OpenSession(id: id, provider: .codex, pid: pid, status: status,
                           name: nil, folder: folder, host: host)
    }

    /// What happened since we last looked, in the words hooks use, so that a chat
    /// goes through the same rules as every other session. Nil when nothing did.
    ///
    /// - Parameter sorting: whether the closing words may be read to tell a
    ///   finished turn from one that needs the user.
    func event(since before: CodexChat, sorting: Bool) -> AgentEvent? {
        guard before.turn != turn || before.phase != phase else { return nil }
        let kind: HookEventKind
        var question: String?
        var tail: String?
        switch phase {
        case .working:
            if case .asking(let call) = before.phase, before.turn == turn {
                (kind, question) = (.postToolUse, call)
            } else {
                kind = .userPromptSubmit
            }
        case .asking(let call):
            (kind, question) = (.preToolUse, call)
        case .ended(let words):
            kind = .stop
            tail = sorting ? String((words ?? "").suffix(TurnVerdict.maxTailCharacters)) : nil
        case .interrupted:
            kind = .stop
        case .cut:
            kind = .stopFailure
        }
        return AgentEvent(
            id: EventID("codex-\(id)-\(turn)-\(at.timeIntervalSince1970)-\(kind.rawValue)"),
            provider: .codex, kind: kind, source: .reconciliation, timestamp: at,
            providerSessionID: id, providerTurnID: turn.isEmpty ? nil : turn,
            toolName: question == nil ? nil : codexQuestionTool, toolUseID: question,
            cwd: folder, pid: pid, turnTail: tail
        )
    }
}

/// Follows the chats the user has in Codex. Reads files only, never writes one,
/// and rereads a file only when it has changed.
public actor CodexChatReader {

    /// Codex has no "closed" for a chat in an editor or the ChatGPT app: it lets
    /// go of a quiet one by itself. So a chat stays listed for a day.
    static let recent: TimeInterval = 24 * 3600
    /// A turn nobody holds may just be starting up; after this it is over.
    static let grace: TimeInterval = 30

    private struct Known { var size: UInt64; var origin: Origin?; var last: Last? }
    private var known: [String: Known] = [:]
    private let folder: URL

    public init(home: URL) {
        folder = home.appendingPathComponent(".codex/sessions", isDirectory: true).resolvingSymlinksInPath()
    }

    /// - Parameter holders: which process has which chat file open, or nil when
    ///   Codex is not running at all, which leaves nothing to follow.
    public func chats(holders: [String: pid_t]?, now: Date = Date()) -> [CodexChat] {
        guard let open = holders else { known = [:]; return [] }
        // By name, since the two sides may spell a linked folder differently.
        let holders = Dictionary(
            open.map { (($0.key as NSString).lastPathComponent, $0.value) }, uniquingKeysWith: { a, _ in a }
        )
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys)
        else { return [] }

        var seen: [String: Known] = [:]
        var chats: [CodexChat] = []
        // Quiet chats are compressed to `.jsonl.zst`, which this skips.
        for case let url as URL in files where url.pathExtension == "jsonl" {
            let name = url.lastPathComponent
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  let changed = values.contentModificationDate, let size = values.fileSize.map(UInt64.init),
                  holders[name] != nil || now.timeIntervalSince(changed) < Self.recent
            else { continue }

            var entry = known[name] ?? Known(size: 0, origin: Self.origin(of: url), last: nil)
            if entry.origin != nil, entry.size != size {
                entry.last = Self.last(of: url) ?? entry.last
                entry.size = size
            }
            seen[name] = entry
            guard let origin = entry.origin, let last = entry.last else { continue }

            let pid = holders[name]
            // A chat in a terminal is over when its terminal lets go of it.
            if pid == nil, origin.isTerminal || now.timeIntervalSince(last.at) >= Self.recent { continue }
            var phase = last.phase
            if pid == nil, phase.isOpen {
                guard now.timeIntervalSince(changed) >= Self.grace else { continue }
                phase = .cut
            }
            chats.append(CodexChat(
                id: origin.id, folder: origin.folder, host: origin.host,
                turn: last.turn, phase: phase, at: phase == .cut ? changed : last.at, pid: pid
            ))
        }
        known = seen
        return chats
    }

    // MARK: - Reading one file

    struct Origin: Equatable {
        var id: String
        var folder: String?
        var host: HostApplication
        var isTerminal: Bool
    }

    struct Last: Equatable {
        var turn: String
        var phase: CodexChat.Phase
        var at: Date
    }

    /// The first record, or nil when this is not a chat the user is in: a script
    /// running `codex exec`, a subagent, or Codex's own upkeep.
    private static func origin(of url: URL) -> Origin? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // Holds Codex's own instructions, so tens of kilobytes is normal.
        guard let data = try? handle.read(upToCount: 1024 * 1024),
              let line = data.split(separator: UInt8(ascii: "\n"), maxSplits: 1).first
        else { return nil }
        return origin(in: Data(line))
    }

    static func origin(in line: Data) -> Origin? {
        guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              row["type"] as? String == "session_meta", let meta = row["payload"] as? [String: Any],
              let id = meta["id"] as? String, !id.isEmpty,
              // A subagent's source is an object, and a script's is "exec".
              let source = meta["source"] as? String, source == "vscode" || source == "cli",
              meta["thread_source"] as? String ?? "user" == "user"
        else { return nil }
        let folder = meta["cwd"] as? String
        if let folder, CodexMemoryWorkspace.contains(folder) { return nil }
        // The ChatGPT app calls itself "vscode" too; only the originator differs.
        let isEditor = meta["originator"] as? String == "codex_vscode"
        return Origin(id: id, folder: folder, host: isEditor ? .vsCode : .unknown, isTerminal: source == "cli")
    }

    private static func last(of url: URL) -> Last? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        // Next to nothing follows the end of a turn, so a stretch this long
        // without one means the turn is still going.
        let window: UInt64 = 512 * 1024
        let offset = size > window ? size - window : 0
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd() else { return nil }
        return last(in: data, startsMidRecord: offset > 0)
    }

    private static let telling = [
        "\"task_started\"", "\"task_complete\"", "\"turn_aborted\"", "\"request_user_input",
        "\"function_call_output\"", "\"user_message\"", "\"UserMessage\"", "\"turn_context\"",
        "\"token_usage_record\"",
    ].map { Data($0.utf8) }

    static func last(in data: Data, startsMidRecord: Bool = false) -> Last? {
        var lines = data.split(separator: UInt8(ascii: "\n"))
        if startsMidRecord, !lines.isEmpty { lines.removeFirst() }
        var answered: Set<String> = []
        var userSpoke = false
        var question: (call: String, at: Date)?
        // The turn we are in, when its beginning is further back than `data`.
        var inside: Last?

        for line in lines.reversed() {
            // The kind of a record is at its start; its text may say anything.
            let head = line.prefix(300)
            guard telling.contains(where: { head.range(of: $0) != nil }),
                  let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let payload = row["payload"] as? [String: Any],
                  let at = (row["timestamp"] as? String).flatMap({
                      try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                  })
            else { continue }
            let turn = payload["turn_id"] as? String

            switch (row["type"] as? String, payload["type"] as? String) {
            case ("event_msg", "task_complete"):
                return Last(turn: turn ?? "", phase: .ended(payload["last_agent_message"] as? String), at: at)
            case ("event_msg", "turn_aborted"):
                return Last(turn: turn ?? "", phase: .interrupted, at: at)
            case ("event_msg", "task_started"):
                return open(Last(turn: turn ?? "", phase: .working, at: at), question)
            case ("event_msg", "user_message"):
                userSpoke = true
            case ("event_msg", "item_completed"):
                if (payload["item"] as? [String: Any])?["type"] as? String == "UserMessage" { userSpoke = true }
            case ("response_item", "function_call_output"):
                if let call = payload["call_id"] as? String { answered.insert(call) }
            case ("response_item", "function_call"):
                guard question == nil, let call = payload["call_id"] as? String else { continue }
                switch payload["name"] as? String {
                // Returns at once; the answer arrives as the user's next message.
                case "request_user_input_async": if !userSpoke { question = (call, at) }
                // Older Codex: returns with the answer.
                case "request_user_input": if !answered.contains(call) { question = (call, at) }
                default: continue
                }
            case ("turn_context", _), ("token_usage_record", _):
                if let turn, inside == nil { inside = Last(turn: turn, phase: .working, at: at) }
            default:
                continue
            }
        }
        return inside.map { open($0, question) }
    }

    private static func open(_ turn: Last, _ question: (call: String, at: Date)?) -> Last {
        question.map { Last(turn: turn.turn, phase: .asking(call: $0.call), at: $0.at) } ?? turn
    }
}

private extension CodexChat.Phase {
    var isOpen: Bool {
        switch self {
        case .working, .asking: true
        case .ended, .interrupted, .cut: false
        }
    }
}
