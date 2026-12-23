import Foundation
import Testing
@testable import CodeStatusCore

@Suite("Codex chats, read from the files Codex keeps")
struct CodexChatsTests {
    private let start = "2026-02-02T02:40:00.000Z"
    private let t0 = Date(timeIntervalSince1970: 1_770_000_000)

    private func row(_ type: String, _ payload: String) -> String {
        #"{"timestamp":"\#(start)","type":"\#(type)","payload":{\#(payload)}}"#
    }
    private func started(_ turn: String) -> String { row("event_msg", #""type":"task_started","turn_id":"\#(turn)""#) }
    private func ended(_ turn: String, _ words: String) -> String {
        row("event_msg", #""type":"task_complete","turn_id":"\#(turn)","last_agent_message":\#(words)"#)
    }
    private func call(_ name: String, _ id: String) -> String {
        row("response_item", #""type":"function_call","id":"x","name":"\#(name)","call_id":"\#(id)""#)
    }
    private func output(_ id: String) -> String {
        row("response_item", #""type":"function_call_output","call_id":"\#(id)","output":"x""#)
    }
    private func phase(_ rows: String...) -> CodexChat.Phase? {
        CodexChatReader.last(in: Data(rows.joined(separator: "\n").utf8))?.phase
    }

    @Test("Tells a running turn from a finished and a stopped one")
    func phases() {
        #expect(phase(started("a")) == .working)
        #expect(phase(started("a"), ended("a", #""Merge it?""#), row("world_state", "")) == .ended("Merge it?"))
        #expect(phase(started("a"), ended("a", "null")) == .ended(nil))
        #expect(phase(started("a"), row("event_msg", #""type":"turn_aborted","turn_id":"a","reason":"interrupted""#)) == .interrupted)
        #expect(phase(started("a"), ended("a", #""Done""#), started("b")) == .working)
        // A message that talks about a marker is not one.
        #expect(phase(started("a"), row("response_item", #""type":"message","role":"assistant","content":"\"task_complete\"""#)) == .working)
        #expect(phase(row("world_state", "")) == nil)
    }

    @Test("A turn that began further back than we read is still a turn")
    func longTurn() {
        let last = CodexChatReader.last(in: Data([
            "cut off here", row("token_usage_record", #""turn_id":"b""#), row("event_msg", #""type":"token_count""#),
        ].joined(separator: "\n").utf8), startsMidRecord: true)
        #expect(last?.phase == .working && last?.turn == "b")
    }

    @Test("A question is open until the user answers it")
    func questions() {
        let ask = call("request_user_input_async", "q")
        // Returns at once, so its output is not the answer.
        #expect(phase(started("a"), ask, output("q")) == .asking(call: "q"))
        #expect(phase(started("a"), ask, output("q"), row("event_msg", #""type":"user_message","message":"yes""#)) == .working)
        #expect(phase(started("a"), ask, row("event_msg", #""type":"item_completed","turn_id":"a","item":{"type":"UserMessage"}"#)) == .working)
        #expect(phase(started("a"), ask, output("q"), ended("a", #""Done""#)) == .ended("Done"))
        #expect(phase(started("a"), call("request_user_input", "q")) == .asking(call: "q"))
        #expect(phase(started("a"), call("request_user_input", "q"), output("q")) == .working)
    }

    private func meta(_ extra: String, id: String = "c") -> String {
        row("session_meta", #""id":"\#(id)","cwd":"/p","# + extra)
    }

    @Test("Only chats the user is in, not scripts or subagents")
    func origin() {
        func origin(_ extra: String) -> CodexChatReader.Origin? { CodexChatReader.origin(in: Data(meta(extra).utf8)) }
        #expect(origin(#""source":"vscode","originator":"codex_vscode","thread_source":"user""#)?.host == .vsCode)
        #expect(origin(#""source":"vscode","originator":"Codex Desktop""#)?.host == .unknown)
        #expect(origin(#""source":"cli""#)?.isTerminal == true)
        #expect(origin(#""source":"exec""#) == nil)
        #expect(origin(#""source":{"subagent":"review"}"#) == nil)
        #expect(origin(#""source":"vscode","thread_source":"subagent""#) == nil)
    }

    @Test("Lists what is open or recent, and follows a file as it grows")
    func onDisk() async throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("cs-codex-\(UUID().uuidString)")
        defer { try? files.removeItem(at: home) }
        let day = home.appendingPathComponent(".codex/sessions/2026/02/02")
        try files.createDirectory(at: day, withIntermediateDirectories: true)
        func write(_ name: String, _ rows: String..., changed: Date) throws {
            let url = day.appendingPathComponent(name)
            try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: url)
            try files.setAttributes([.modificationDate: changed], ofItemAtPath: url.path)
        }
        let editor = #""source":"vscode","originator":"codex_vscode""#
        try write("one.jsonl", meta(editor, id: "one"), started("a"), changed: t0)
        try write("old.jsonl", meta(editor, id: "old"), started("a"), ended("a", #""Old""#), changed: t0.addingTimeInterval(-90_000))
        try write("term.jsonl", meta(#""source":"cli""#, id: "term"), started("a"), ended("a", #""Hi""#), changed: t0)
        try write("script.jsonl", meta(#""source":"exec""#, id: "script"), started("a"), changed: t0)

        let reader = CodexChatReader(home: home)
        let now = t0.addingTimeInterval(5)
        #expect(await reader.chats(holders: nil, now: now).isEmpty)
        // The path the kernel reports may be spelled differently.
        let held = await reader.chats(holders: ["/private/x/one.jsonl": 7], now: now)
        #expect(held.map(\.id) == ["one"] && held[0].phase == .working && held[0].pid == 7)
        // Nobody holds it: first benefit of the doubt, then the truth.
        #expect(await reader.chats(holders: [:], now: now).isEmpty)
        #expect(await reader.chats(holders: [:], now: t0.addingTimeInterval(60)).map(\.phase) == [.cut])

        try write("one.jsonl", meta(editor, id: "one"), started("a"), ended("a", #""Shall I?""#), changed: t0)
        #expect(await reader.chats(holders: [:], now: now).map(\.phase) == [.ended("Shall I?")])
        #expect(await reader.chats(holders: [:], now: t0.addingTimeInterval(90_000)).isEmpty)
        #expect(await reader.chats(holders: ["/x/one.jsonl": 7, "/x/term.jsonl": 8, "/x/old.jsonl": 7], now: now).count == 3)
    }

    private func chat(_ turn: String, _ phase: CodexChat.Phase, _ seconds: Double = 0) -> CodexChat {
        CodexChat(id: "c", folder: "/p", host: .vsCode, turn: turn, phase: phase, at: t0.addingTimeInterval(seconds), pid: 7)
    }

    @Test("A whole conversation moves through the same states as any session")
    func conversation() throws {
        var registry = SessionRegistry()
        _ = registry.fillIn(chat("a", .working).asOpenSession, outcome: nil, since: t0)
        let id = chat("a", .working).sessionID
        #expect(registry[id]?.state == .busy && registry[id]?.hostApplication == .vsCode)

        var before = chat("a", .working)
        func move(_ next: CodexChat, sorting: Bool = true) throws -> AgentEvent {
            let event = try #require(next.event(since: before, sorting: sorting))
            _ = registry.ingest(event)
            before = next
            return event
        }
        #expect(before.event(since: before, sorting: true) == nil)
        _ = try move(chat("a", .asking(call: "q"), 1))
        #expect(registry[id]?.state == .waitingForInput)
        _ = try move(chat("a", .working, 2))
        #expect(registry[id]?.state == .busy)
        _ = try move(chat("a", .asking(call: "r"), 3))
        #expect(registry[id]?.state == .waitingForInput)

        let stop = try move(chat("a", .ended("Shall I merge?"), 4))
        #expect(stop.turnTail == "Shall I merge?" && registry[id]?.pendingVerdict == stop.id)
        _ = registry.ingest(AgentEvent(id: EventID("v"), provider: .codex, kind: .turnVerdict, source: .reconciliation,
                                       timestamp: t0.addingTimeInterval(5), providerSessionID: "c", verdict: .needsYou, verdictFor: stop.id))
        #expect(registry[id]?.turnOutcome == .needsYou && registry[id]?.state == .waitingForInput)

        // The next turn, whose beginning we never saw, and with sorting off.
        #expect(try move(chat("b", .ended("Done"), 9), sorting: false).turnTail == nil)
        #expect(registry[id]?.state == .free && registry.all.count == 1)
        _ = try move(chat("c", .working, 10))
        #expect(registry[id]?.state == .busy)
        _ = try move(chat("c", .interrupted, 11))
        #expect(registry[id]?.state == .free)
    }
}
