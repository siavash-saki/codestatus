import CodeStatusCore
import Darwin
import Foundation
import os

/// Asks Claude which kind of ending a finished turn was.
///
/// Uses the `claude` already on this Mac, signed in as the user, so there is no
/// key to store and the text goes only where it came from. The call is stripped
/// down to one question: no settings, no tools, no MCP servers, no saved session.
actor TurnReader {

    private let workingDirectory: URL
    private let logger = Logger(subsystem: "co.codestatus", category: "turns")
    private var executable: String?

    /// At most two at once. Each call is a whole `claude` process, and several
    /// agents finishing together must not be what makes the Mac slow.
    private var available = 2
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private static let timeout: TimeInterval = 25

    init(paths: RuntimePaths, program: String? = nil) {
        executable = program
        // Its own empty folder, so no project's instructions are picked up.
        workingDirectory = paths.base.appendingPathComponent("turns", isDirectory: true)
    }

    /// - Parameter fallback: the program the session itself runs, used when no
    ///   `claude` is installed on its own, as with only the editor extension.
    func read(tail: String, pendingWork: Int, fallback: String?) async -> TurnVerdict {
        guard let program = locate(fallback: fallback) else {
            logger.error("no claude program found; turns cannot be sorted")
            return .unread
        }
        await acquire()
        defer { release() }

        let question = TurnVerdict.question(tail: tail, pendingWork: pendingWork)
        let reply = await launch(program, [
            "-p", "--model", "haiku",
            "--no-session-persistence",
            "--setting-sources", "",
            "--tools", "",
            "--strict-mcp-config",
            "--system-prompt", TurnVerdict.instructions,
        ], input: question).map { String(decoding: $0, as: UTF8.self) }
        guard let reply, let verdict = TurnVerdict(reply: reply) else {
            logger.notice("a turn could not be sorted")
            return .unread
        }
        return verdict
    }

    /// What Claude Code itself says is open right now, without our own calls, or
    /// those of another copy of this app.
    func openSessions(fallback: String?) async -> [OpenSession] {
        guard let program = locate(fallback: fallback),
              let data = await launch(program, ["agents", "--json"], input: "") else { return [] }
        return OpenSession.parse(data).filter { $0.folder?.hasSuffix("/CodeStatus/turns") != true }
    }

    private func launch(_ program: String, _ arguments: [String], input: String) async -> Data? {
        try? FileManager.default.createDirectory(
            at: workingDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let directory = workingDirectory
        return await withCheckedContinuation { (done: CheckedContinuation<Data?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                done.resume(returning: Self.run(program, arguments, input: input, in: directory))
            }
        }
    }

    private func locate(fallback: String?) -> String? {
        let files = FileManager.default
        if let executable, files.isExecutableFile(atPath: executable) { return executable }
        executable = AgentDiscovery().evidence(for: .claudeCode).executable ?? fallback
        return executable
    }

    private func acquire() async {
        if available > 0 { available -= 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { available += 1 } else { waiting.removeFirst().resume() }
    }

    private static func run(
        _ program: String, _ arguments: [String], input text: String, in directory: URL
    ) -> Data? {
        let inherited = ProcessInfo.processInfo.environment
        var environment = [
            "HOME": inherited["HOME"] ?? NSHomeDirectory(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            // Our own hook stays silent when it sees this; see its main.swift.
            "CODESTATUS_CLASSIFIER": "1",
            "DISABLE_AUTOUPDATER": "1",
        ]
        for key in ["USER", "LOGNAME", "TMPDIR", "CLAUDE_CONFIG_DIR"] {
            environment[key] = inherited[key]
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A `claude` that quits before reading would otherwise take us with it.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        guard (try? process.run()) != nil else { return nil }

        let pid = process.processIdentifier
        let watchdog = DispatchWorkItem { kill(pid, SIGTERM) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        // Far smaller than a pipe's buffer, so this cannot block.
        try? input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try? input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return data
    }
}
