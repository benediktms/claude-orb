import Foundation

// MARK: - Shelling out

/// A login shell so PATH matches the user's terminal, whether the overlay was
/// launched from a shell or from Finder.
func shell(_ command: String) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-lc", command]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

func liveSessions() -> [Session] {
    guard let json = shell("claude agents --json") else { return [] }
    return (try? JSONDecoder().decode([Session].self, from: Data(json.utf8))) ?? []
}

/// What the orb reads out of a session's transcript: the latest assistant
/// text, the effort and model that turn ran at, and the subagents still in
/// flight. One reversed pass over the tail covers all four.
///
/// Anthropic documents the entry format as internal and liable to change, so
/// every step here fails soft. Known gap: cwd paths over 200 chars are stored
/// truncated + hashed, which this does not reproduce, so those sessions show
/// nothing.
struct Snapshot {
    var message: String?
    var effort: Effort?
    var model = Model.unknown
    var agents: [Model] = []
}

/// Entries carry whole tool results, so a transcript runs to megabytes and a
/// single line to a megabyte on its own — 256K of tail was fifteen lines, and
/// an agent spawned a minute ago had already scrolled out of it. The text,
/// effort and model wanted here are all in the last few lines; only the spawn
/// calls need the reach, and those lines are picked out by substring before
/// anything is parsed, so the window costs a read rather than a parse.
private let tailBytes: UInt64 = 8_388_608

/// Tools that put another agent on the machine. `Workflow` is not among them:
/// it is one call over a whole fleet, and its journal reports that fleet
/// directly, so it needs nothing from the transcript.
private let spawningTools: Set<String> = ["Agent", "Task"]

private var claudeRoot: String {
    ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? NSHomeDirectory() + "/.claude"
}

/// `~/.claude/projects/<encoded cwd>/<sessionId>.jsonl`, with the session's own
/// directory of subagent transcripts sitting beside it under the bare id.
private func projectDirectory(_ session: Session) -> URL {
    let encoded = String(session.cwd.map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : "-" })
    return URL(fileURLWithPath: "\(claudeRoot)/projects/\(encoded)")
}

func snapshot(_ session: Session) -> Snapshot {
    let url = projectDirectory(session).appendingPathComponent("\(session.sessionId).jsonl")
    guard let fh = try? FileHandle(forReadingFrom: url) else { return Snapshot() }
    defer { try? fh.close() }
    let end = (try? fh.seekToEnd()) ?? 0
    try? fh.seek(toOffset: end > tailBytes ? end - tailBytes : 0)
    guard let data = try? fh.readToEnd() else { return Snapshot() }

    var snap = Snapshot()
    var sawAssistant = false
    var finished = Set<String>()   // tool_use ids that already have a result
    var running: [String] = []     // descriptions of the calls that do not

    // Reverse order; the first (possibly half-) line fails to parse and is
    // skipped. Results are seen before their call, which is what lets one pass
    // decide whether a call is still open.
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
        // Parsing every line of the window would mean parsing megabytes of tool
        // output for the handful of fields wanted from it.
        let interesting = snap.message == nil || !sawAssistant
            || line.contains("\"tool_use\"") || line.contains("\"tool_result\"")
        guard interesting,
              let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              obj["isSidechain"] as? Bool != true,
              let message = obj["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]] else { continue }

        let assistant = obj["type"] as? String == "assistant"
        if assistant, !sawAssistant {
            sawAssistant = true
            snap.effort = (obj["effort"] as? String).flatMap(Effort.init(rawValue:))
            snap.model = Model(id: message["model"] as? String)
        }

        for block in blocks {
            switch block["type"] as? String {
            case "tool_result":
                if let id = block["tool_use_id"] as? String { finished.insert(id) }
            case "tool_use":
                guard spawningTools.contains(block["name"] as? String ?? ""),
                      let id = block["id"] as? String, !finished.contains(id) else { continue }
                running.append((block["input"] as? [String: Any])?["description"] as? String ?? "")
            default:
                continue
            }
        }

        if assistant, snap.message == nil {
            let text = blocks
                .filter { $0["type"] as? String == "text" }
                .compactMap { $0["text"] as? String }
                .joined(separator: " ")
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { snap.message = text }
        }
    }

    if !running.isEmpty {
        let spawned = spawnedAgents(session)
        snap.agents = running.map { spawned[$0] ?? .unknown }
    }
    snap.agents += workflowAgents(session)
    return snap
}

/// The agents a running `Workflow` still has in flight. Its journal writes a
/// `started` line per agent and a `result` line when that agent returns, so the
/// difference is the fleet alive right now. Every run under the session is
/// scanned rather than just the open one: a finished run has a result for each
/// of its agents and so contributes nothing anyway.
private func workflowAgents(_ session: Session) -> [Model] {
    let root = projectDirectory(session)
        .appendingPathComponent(session.sessionId)
        .appendingPathComponent("subagents/workflows")
    guard let runs = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }

    var alive: [Model] = []
    for run in runs {
        let dir = root.appendingPathComponent(run)
        guard let journal = try? String(contentsOf: dir.appendingPathComponent("journal.jsonl"),
                                        encoding: .utf8) else { continue }
        var started: [String] = []
        var done = Set<String>()
        for line in journal.split(separator: "\n") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let id = obj["agentId"] as? String else { continue }
            if obj["type"] as? String == "started" { started.append(id) } else { done.insert(id) }
        }
        // The workflow's own meta file records no model, so it comes from the
        // agent's transcript like a session's does.
        alive += started.filter { !done.contains($0) }
            .map { dir.appendingPathComponent("agent-\($0).jsonl") }
            .filter(isLive)
            .map(transcriptModel)
    }
    return alive
}

/// A retried or killed agent keeps its `started` line in the journal and never
/// gets a `result`, so liveness also needs the transcript to be moving: a
/// running agent writes an entry per turn. The window covers a slow tool call.
private let agentStaleAfter: TimeInterval = 120

private func isLive(_ transcript: URL) -> Bool {
    guard let modified = try? transcript.resourceValues(forKeys: [.contentModificationDateKey])
        .contentModificationDate else { return false }
    return Date().timeIntervalSince(modified) < agentStaleAfter
}

/// The model of the last assistant turn in any transcript. A short tail: this
/// runs once per live agent per poll, and the model is on every entry.
private func transcriptModel(_ url: URL) -> Model {
    guard let fh = try? FileHandle(forReadingFrom: url) else { return .unknown }
    defer { try? fh.close() }
    let end = (try? fh.seekToEnd()) ?? 0
    try? fh.seek(toOffset: end > 32_768 ? end - 32_768 : 0)
    guard let data = try? fh.readToEnd() else { return .unknown }
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              obj["type"] as? String == "assistant",
              let message = obj["message"] as? [String: Any],
              let model = message["model"] as? String else { continue }
        return Model(id: model)
    }
    return .unknown
}

/// The model of every subagent this session has ever spawned, keyed by the
/// description the call gave it — the one field the meta file and the tool call
/// have in common. Written at spawn time, so it is there while the agent runs.
private func spawnedAgents(_ session: Session) -> [String: Model] {
    let dir = projectDirectory(session)
        .appendingPathComponent(session.sessionId)
        .appendingPathComponent("subagents")
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [:] }
    var models: [String: Model] = [:]
    for name in names where name.hasSuffix(".meta.json") {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let description = obj["description"] as? String else { continue }
        models[description] = Model(id: obj["model"] as? String)
    }
    return models
}

struct GitContext {
    let repo: String
    let branch: String
}

/// The repository and branch for the session's working directory, nil outside a
/// repo. One `rev-parse` yields both; a detached HEAD reports "HEAD".
func gitContext(_ cwd: String) -> GitContext? {
    let escaped = cwd.replacingOccurrences(of: "'", with: "'\\''")
    guard let out = shell("git -C '\(escaped)' rev-parse --show-toplevel --abbrev-ref HEAD 2>/dev/null") else { return nil }
    let lines = out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    guard lines.count == 2, let repo = lines[0].split(separator: "/").last, !lines[1].isEmpty else { return nil }
    return GitContext(repo: String(repo), branch: lines[1])
}

struct Row {
    let session: Session
    let snapshot: Snapshot
    let git: GitContext?
    /// The cmux tab this session runs in, nil outside cmux.
    var tabName: String?

    var message: String? { snapshot.message }
}
