import Foundation
import Testing
@testable import CodeStatusCore

@Suite("Sessions that were open before the app was")
struct OpenSessionsTests {
    private let t0 = Date(timeIntervalSince1970: 1_770_000_000)

    @Test("Reads Claude Code's list, and skips what is not an open session")
    func parse() {
        let open = OpenSession.parse(Data("""
            [{"sessionId":"a","pid":1,"status":"idle","name":"Fix it","cwd":"/p","kind":"interactive"},
             {"sessionId":"b","pid":2,"status":"busy"},
             {"sessionId":"c","pid":3,"status":"waiting","waitingFor":"permission prompt"},
             {"sessionId":"d","pid":4,"status":"waiting","waitingFor":"input needed"},
             {"sessionId":"e","state":"done"},{"sessionId":"f","pid":6,"status":"something new"},{"pid":7}]
            """.utf8))
        #expect(open.map(\.status) == [.idle, .busy, .needsApproval, .needsAnswer])
        #expect(open[0].name == "Fix it" && open[0].folder == "/p" && open[0].pid == 1)
        #expect(OpenSession.parse(Data("not json".utf8)).isEmpty)
    }

    private func row(_ type: String, _ content: String, extra: String = "") -> String {
        #"{"type":"\#(type)","timestamp":"2026-02-02T02:40:00.000Z"\#(extra),"message":{"content":\#(content)}}"#
    }
    private func last(_ rows: String...) -> LastTurn? {
        LastTurn.last(in: Data(rows.joined(separator: "\n").utf8))
    }

    @Test("Finds the closing words behind bookkeeping, side work and thinking")
    func closingWords() {
        let turn = last(
            row("user", #""Do it""#),
            row("assistant", #"[{"type":"text","text":"Done. Merge it?"}]"#),
            row("assistant", #"[{"type":"thinking","thinking":"x"}]"#),
            row("assistant", #"[{"type":"text","text":"from a subagent"}]"#, extra: #","isSidechain":true"#),
            #"{"type":"api-request-blob","message":{"content":[{"type":"text","text":"copy"}]}}"#,
            #"{"type":"mode"}"#
        )
        #expect(turn?.text == "Done. Merge it?")
        #expect(turn?.at == t0)
    }

    @Test("Finds the transcript, also when the folder is a link, and says when there is none")
    func onDisk() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("cs-open-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root.appendingPathComponent("real/p"), withIntermediateDirectories: true)
        try files.createDirectory(at: root.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: root.appendingPathComponent(".claude/projects"),
                                     withDestinationURL: root.appendingPathComponent("real"))
        // One record larger than the first window, behind the words we want.
        let big = "{\"type\":\"blob\",\"message\":\"\(String(repeating: "x", count: 700_000))\"}"
        try Data([row("assistant", #"[{"type":"text","text":"All set."}]"#), big].joined(separator: "\n").utf8)
            .write(to: root.appendingPathComponent("real/p/s.jsonl"))
        #expect(LastTurn.read(sessionID: "s", home: root)?.text == "All set.")
        #expect(LastTurn.read(sessionID: "other", home: root) == nil)
    }

    @Test("An unanswered prompt or an interrupted tool has no closing words")
    func unfinished() {
        let said = row("assistant", #"[{"type":"text","text":"Old answer"}]"#)
        #expect(last(said, row("user", #""Next""#)) == LastTurn(at: t0))
        #expect(last(said, row("assistant", #"[{"type":"tool_use","name":"Bash"}]"#)) == LastTurn(at: t0))
        #expect(last(#"{"type":"mode"}"#) == nil)
    }

    @Test("Tells a background command from an MCP server")
    func background() {
        func process(_ pid: pid_t, _ parent: pid_t, _ name: String) -> ProcessSnapshot {
            ProcessSnapshot(pid: pid, parentPID: parent, startTime: 1, name: name)
        }
        let all = [process(2, 1, "zsh"), process(3, 1, "sh"), process(4, 1, "uv"), process(5, 2, "zsh"), process(6, 9, "bash")]
        #expect(ProcessInspector.backgroundCommands(of: 1, in: all) == 1)
        #expect(ProcessInspector.backgroundCommands(of: 7, in: all) == 0)
    }

    private func open(_ status: OpenSession.Status) -> OpenSession {
        OpenSession(id: "s", pid: 9, status: status, name: "Name", folder: "/p")
    }

    @Test("Appears in the list with its state and its real age, without an alert")
    func appears() throws {
        var registry = SessionRegistry()
        let results = registry.fillIn(open(.idle), outcome: .needsYou, since: t0)
        #expect(results == [.sessionAdded(.provider(.claudeCode, "s"))])
        let session = try #require(registry.visible.first)
        #expect(session.state == .waitingForInput && session.stateChangedAt == t0)
        #expect(session.primaryLabel == "Name")
        #expect(registry.counts()[.needsYou] == 1)
    }

    @Test("What the hooks said wins over the list; after a wake the list helps out")
    func precedence() {
        var registry = SessionRegistry()
        _ = registry.ingest(AgentEvent(id: EventID("1"), provider: .claudeCode, kind: .userPromptSubmit,
                                       source: .hook, timestamp: t0, providerSessionID: "s"))
        #expect(registry.fillIn(open(.idle), outcome: .finished, since: t0).isEmpty)
        #expect(registry.all[0].state == .busy)
        registry.markAllReconnecting(now: t0)
        _ = registry.fillIn(open(.idle), outcome: .finished, since: t0)
        #expect(registry.all.count == 1 && registry.all[0].state == .free)
    }

    @Test("A filled-in session follows its hooks from then on")
    func continues() {
        var registry = SessionRegistry()
        _ = registry.fillIn(open(.idle), outcome: .needsYou, since: t0)
        _ = registry.ingest(AgentEvent(id: EventID("1"), provider: .claudeCode, kind: .userPromptSubmit,
                                       source: .hook, timestamp: Date(), providerSessionID: "s", providerTurnID: "p"))
        #expect(registry.all.count == 1 && registry.all[0].state == .busy && registry.all[0].turnOutcome == nil)
    }
}
