import Foundation
import Testing
@testable import CodeStatusCore
@testable import HookCore

private let t0 = Date(timeIntervalSince1970: 1_770_000_000)

/// Drives a registry the way the daemon does, one numbered event at a time.
private struct Session {
    var registry = SessionRegistry()
    private var count = 0
    var current: AgentSession { registry.all[0] }

    init() { send(.sessionStart); send(.userPromptSubmit) }

    @discardableResult
    mutating func send(
        _ kind: HookEventKind, turn: String = "p1", tool: String? = nil,
        notification: NotificationType? = nil, tail: String? = nil, pending: Int = 0,
        verdict: TurnVerdict? = nil, for stop: EventID? = nil
    ) -> (id: EventID, results: [RegistryEvent]) {
        count += 1
        let id = EventID("e\(count)")
        let results = registry.ingest(AgentEvent(
            id: id, provider: .claudeCode, kind: kind,
            source: kind == .turnVerdict ? .reconciliation : .hook,
            timestamp: t0.addingTimeInterval(Double(count)),
            providerSessionID: "s", providerTurnID: kind == .turnVerdict ? nil : turn,
            notificationType: notification, toolName: tool, toolUseID: tool.map { _ in "u\(count)" },
            turnTail: tail, pendingWork: pending, verdict: verdict, verdictFor: stop
        ))
        return (id, results)
    }

    mutating func finish(_ verdict: TurnVerdict, pending: Int = 0) {
        let stop = send(.stop, tail: "…", pending: pending).id
        send(.turnVerdict, pending: pending, verdict: verdict, for: stop)
    }
}

@Suite("A finished turn is sorted by what the agent said")
struct TurnVerdictTests {

    @Test("Each ending lands in the right place", arguments: [
        (TurnVerdict.needsYou, 0, TurnOutcome.needsYou, AgentState.waitingForInput),
        (.needsYou, 2, .needsYou, .waitingForInput),
        (.optional, 0, .suggestion, .free),
        (.done, 0, .finished, .free),
        // A dev server left running does not make a finished job unfinished.
        (.done, 1, .finished, .free),
        (.working, 1, .background, .busy),
        // It says it carries on, and nothing is running that could wake it.
        (.working, 0, .stalled, .waitingForInput),
        (.unread, 0, .unread, .waitingForInput),
        (.unread, 1, .background, .busy),
    ])
    func outcomes(verdict: TurnVerdict, pending: Int, outcome: TurnOutcome, state: AgentState) {
        var session = Session()
        session.finish(verdict, pending: pending)
        #expect(session.current.turnOutcome == outcome)
        #expect(session.current.state == state)
    }

    @Test("Nothing is announced until the turn has been read")
    func noEarlyAnnouncement() {
        var session = Session()
        let stop = session.send(.stop, tail: "…")
        #expect(session.current.state == .busy)
        #expect(!stop.results.contains { if case .sessionChanged = $0 { true } else { false } })
        let verdict = session.send(.turnVerdict, verdict: .needsYou, for: stop.id)
        #expect(verdict.results.contains { if case .sessionChanged = $0 { true } else { false } })
    }

    @Test("A late verdict cannot touch the next turn")
    func lateVerdict() {
        var session = Session()
        let old = session.send(.stop, tail: "…").id
        session.send(.userPromptSubmit, turn: "p2")
        session.send(.turnVerdict, verdict: .needsYou, for: old)
        #expect(session.current.state == .busy)
        #expect(session.current.turnOutcome == nil)

        let new = session.send(.stop, turn: "p2", tail: "…").id
        session.send(.turnVerdict, verdict: .needsYou, for: old)
        #expect(session.current.pendingVerdict == new)
        session.send(.turnVerdict, verdict: .done, for: new)
        #expect(session.current.turnOutcome == .finished)
    }

    @Test("Answering, or background work resuming, clears the last outcome")
    func movesOn() {
        var session = Session()
        session.finish(.needsYou)
        session.send(.userPromptSubmit, turn: "p2")
        #expect(session.current.state == .busy)
        #expect(session.current.turnOutcome == nil)

        session = Session()
        session.finish(.working, pending: 1)
        session.send(.preToolUse, tool: "Bash")
        #expect(session.current.turnOutcome == nil)
        session.finish(.needsYou)
        #expect(session.current.state == .waitingForInput)
    }

    @Test("An idle reminder changes none of the settled outcomes",
          arguments: [(TurnVerdict.done, 0), (.optional, 0), (.working, 1), (.needsYou, 0)])
    func idleReminder(verdict: TurnVerdict, pending: Int) {
        var session = Session()
        session.finish(verdict, pending: pending)
        let before = session.current
        session.send(.notification, notification: .idlePrompt)
        #expect(session.current.state == before.state)
        #expect(session.current.turnOutcome == before.turnOutcome)
    }

    @Test("Waking the Mac keeps who is waiting, and doubts who was working")
    func wake() {
        var session = Session()
        session.finish(.needsYou)
        session.registry.markAllReconnecting(now: t0)
        #expect(session.current.state == .waitingForInput)

        session = Session()
        session.finish(.working, pending: 1)
        session.registry.markAllReconnecting(now: t0)
        #expect(session.current.state == .reconnecting)
    }

    @Test("Without the end of the turn, a stop means what it always did")
    func switchedOff() {
        var session = Session()
        session.send(.stop)
        #expect(session.current.state == .free)
        #expect(session.current.turnOutcome == nil)
    }

    @Test("The outcome survives a restart; the text never reaches the file")
    func persistence() throws {
        var session = Session()
        let stop = session.send(.stop, tail: "CONTENT_TAIL").id
        #expect(!String(decoding: try JSONEncoder().encode(session.current), as: UTF8.self).contains("CONTENT"))
        session.send(.turnVerdict, verdict: .needsYou, for: stop)
        let restored = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(session.current))
        #expect(restored.turnOutcome == .needsYou)
    }

    @Test("Only one clear label counts as an answer")
    func replies() {
        #expect(TurnVerdict(reply: "NEEDS_YOU\n") == .needsYou)
        #expect(TurnVerdict(reply: "**done**.") == .done)
        #expect(TurnVerdict(reply: "NEEDS_YOU or DONE") == nil)
        #expect(TurnVerdict(reply: "UNREAD") == nil)
        #expect(TurnVerdict(reply: "I can't help with that") == nil)
        #expect(TurnVerdict(reply: "") == nil)
    }
}

@Suite("Reading the end of a turn in the hook")
struct TurnEndScannerTests {
    private func end(_ json: String) -> TurnEnd { JSONScanner.turnEnd(in: Array(json.utf8)) }

    @Test("Takes the last message and counts what is still running, nothing else")
    func reads() {
        let end = end("""
            {"hook_event_name":"Stop","last_assistant_message":"All \\"good\\".\\nShall I?",\
            "background_tasks":[{"id":"a","command":"CONTENT ] }"},{"id":"b"}],"session_crons":[{"prompt":"x"}],\
            "transcript_path":"CONTENT"}
            """)
        #expect(String(decoding: end.tail, as: UTF8.self) == "All \"good\".\nShall I?")
        #expect(end.pendingWork == 3)
    }

    @Test("Keeps the end of a long message and never splits a character")
    func cuts() {
        let end = end("{\"last_assistant_message\":\"\(String(repeating: "ä€", count: 3000))END\"}")
        #expect(end.tail.count <= TurnEnd.maxTailBytes)
        let text = String(decoding: end.tail, as: UTF8.self)
        #expect(text.hasSuffix("END") && !text.contains("\u{FFFD}"))
    }

    @Test("Broken input ends the scan instead of hanging it", arguments: [
        "", "{", "{\"background_tasks\":[", "{\"background_tasks\":[}", "{\"background_tasks\":[{\"a\":",
        "{\"last_assistant_message\":", "{\"last_assistant_message\":12,\"background_tasks\":null}", "[]",
    ])
    func broken(json: String) { #expect(end(json).tail.isEmpty) }

    @Test("Crosses the socket and back; absent when it is not asked for")
    func roundTrip() throws {
        let envelope = EventEnvelope(provider: "claudeCode", eventID: Array("1".utf8),
                                     timestampSeconds: 1, timestampMicroseconds: 0, parentPID: 2)
        let payload = Array("""
            {"session_id":"s","hook_event_name":"Stop","last_assistant_message":"Grüße \\\\ \\"ok\\"?","background_tasks":[{}]}
            """.utf8)
        var scanner = JSONScanner(payload)
        let fields = scanner.scan()
        let asked = try EventWireDecoder.decode(line: Data(buildEventLine(
            envelope: envelope, fields: fields, turnEnd: JSONScanner.turnEnd(in: payload))))
        #expect(asked.turnTail == "Grüße \\ \"ok\"?")
        #expect(asked.pendingWork == 1)
        let plain = buildEventLine(envelope: envelope, fields: fields)
        #expect(!String(decoding: plain, as: UTF8.self).contains("Gr"))
        #expect(try EventWireDecoder.decode(line: Data(plain)).turnTail == nil)
    }
}
