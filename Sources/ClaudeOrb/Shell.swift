import Foundation

// MARK: - Shelling out

private let loginEnvironment: [String: String] = {
    let fallback = ProcessInfo.processInfo.environment
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-lc", "env -0"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return fallback }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    var env: [String: String] = [:]
    for entry in String(decoding: data, as: UTF8.self).split(separator: "\0") {
        guard let equals = entry.firstIndex(of: "=") else { continue }
        env[String(entry[..<equals])] = String(entry[entry.index(after: equals)...])
    }
    return env.isEmpty ? fallback : env
}()

func shell(_ command: String) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", command]
    p.environment = loginEnvironment
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

func liveSessions() -> [Session] {
    let directory = claudeRoot + "/sessions"
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
    return names
        .filter { $0.hasSuffix(".json") }
        .compactMap { name -> Session? in
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: directory + "/" + name)),
                  let session = try? JSONDecoder().decode(Session.self, from: data),
                  alive(session) else { return nil }
            return session
        }
        .sorted { ($0.startedAt ?? 0, $0.pid) < ($1.startedAt ?? 0, $1.pid) }
}

func alive(_ session: Session) -> Bool {
    guard let socket = session.messagingSocketPath,
          FileManager.default.fileExists(atPath: socket) else { return false }
    return kill(pid_t(session.pid), 0) == 0 || errno == EPERM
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

struct Window {
    let bytes: Data
    let lines: [Range<Int>]

    init(_ data: Data) {
        bytes = data
        var breaks = [-1]
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var from = 0
            while from < raw.count, let hit = memchr(base + from, 0x0A, raw.count - from) {
                let at = UnsafeRawPointer(hit) - base
                breaks.append(at)
                from = at + 1
            }
        }
        breaks.append(data.count)
        lines = (0 ..< breaks.count - 1).reversed().map { (breaks[$0] + 1) ..< breaks[$0 + 1] }
    }

    func line(_ range: Range<Int>) -> Data { bytes[range] }

    func contains(_ range: Range<Int>, _ needle: [UInt8]) -> Bool {
        guard range.count >= needle.count else { return false }
        return bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            return memmem(base + range.lowerBound, range.count, needle, needle.count) != nil
        }
    }
}

private let syntheticModel = "<synthetic>"
private let toolUse = Array("\"tool_use\"".utf8)
private let toolResult = Array("\"tool_result\"".utf8)

struct Transcript {
    var message: String?
    var effort: Effort?
    var model = Model.unknown
    var running: [String] = []
}

private let scanned = Cache()

private final class Cache {
    private struct Entry { let size: UInt64; let modified: TimeInterval; let value: Transcript }
    private var entries: [String: Entry] = [:]
    private let gate = NSLock()

    func value(_ key: String, size: UInt64, modified: TimeInterval,
               build: () -> Transcript) -> Transcript {
        gate.lock()
        let hit = entries[key]
        gate.unlock()
        if let hit, hit.size == size, hit.modified == modified { return hit.value }
        let fresh = build()
        gate.lock()
        entries[key] = Entry(size: size, modified: modified, value: fresh)
        if entries.count > 64 {
            entries = entries.filter { FileManager.default.fileExists(atPath: $0.key) }
        }
        gate.unlock()
        return fresh
    }
}

func snapshot(_ session: Session) -> Snapshot {
    let url = projectDirectory(session).appendingPathComponent("\(session.sessionId).jsonl")
    guard let stat = try? FileManager.default.attributesOfItem(atPath: url.path),
          let size = (stat[.size] as? NSNumber)?.uint64Value,
          let modified = (stat[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate
    else { return Snapshot() }

    let scan = scanned.value(url.path, size: size, modified: modified) {
        readTranscript(url, size: size)
    }

    var snap = Snapshot(message: scan.message, effort: scan.effort, model: scan.model)
    if !scan.running.isEmpty {
        let spawned = spawnedAgents(session)
        snap.agents = scan.running.map { spawned[$0] ?? .unknown }
    }
    snap.agents += workflowAgents(session)
    return snap
}

func readTranscript(_ url: URL, size: UInt64) -> Transcript {
    guard let fh = try? FileHandle(forReadingFrom: url) else { return Transcript() }
    defer { try? fh.close() }
    try? fh.seek(toOffset: size > tailBytes ? size - tailBytes : 0)
    guard let data = try? fh.readToEnd() else { return Transcript() }
    let window = Window(data)

    var snap = Transcript()
    var sawAssistant = false
    var finished = Set<String>()   // tool_use ids that already have a result
    var running: [String] = []     // descriptions of the calls that do not

    // Reverse order; the first (possibly half-) line fails to parse and is
    // skipped. Results are seen before their call, which is what lets one pass
    // decide whether a call is still open.
    for range in window.lines {
        // Parsing every line of the window would mean parsing megabytes of tool
        // output for the handful of fields wanted from it.
        let interesting = snap.message == nil || !sawAssistant
            || window.contains(range, toolUse) || window.contains(range, toolResult)
        guard interesting,
              let obj = try? JSONSerialization.jsonObject(with: window.line(range)) as? [String: Any],
              obj["isSidechain"] as? Bool != true,
              let message = obj["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]] else { continue }

        let assistant = obj["type"] as? String == "assistant"
        if assistant, !sawAssistant, let id = message["model"] as? String, id != syntheticModel {
            sawAssistant = true
            snap.effort = (obj["effort"] as? String).flatMap(Effort.init(rawValue:))
            snap.model = Model(id: id)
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

    snap.running = running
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

private func gitRoot(_ cwd: String) -> (root: URL, git: URL)? {
    var dir = URL(fileURLWithPath: cwd).resolvingSymlinksInPath()
    while true {
        let marker = dir.appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: marker.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue { return (dir, marker) }
            guard let pointer = try? String(contentsOf: marker, encoding: .utf8),
                  let path = pointer.split(separator: "\n").first?
                      .split(separator: " ", maxSplits: 1).last?
                      .trimmingCharacters(in: .whitespaces),
                  !path.isEmpty
            else { return nil }
            return (dir, URL(fileURLWithPath: path))
        }
        let parent = dir.deletingLastPathComponent()
        if parent.path == dir.path { return nil }
        dir = parent
    }
}

/// The repository and branch for the session's working directory, nil outside a
func gitContext(_ cwd: String) -> GitContext? {
    guard let (root, git) = gitRoot(cwd),
          let head = try? String(contentsOf: git.appendingPathComponent("HEAD"), encoding: .utf8)
    else { return nil }
    let first = head.split(separator: "\n").first?.trimmingCharacters(in: .whitespaces) ?? ""
    let reference = "ref: refs/heads/"
    let branch = first.hasPrefix(reference) ? String(first.dropFirst(reference.count)) : "HEAD"
    let repo = root.lastPathComponent
    guard !branch.isEmpty, !repo.isEmpty else { return nil }
    return GitContext(repo: repo, branch: branch)
}

struct Row {
    let session: Session
    let snapshot: Snapshot
    let git: GitContext?
    /// The cmux tab this session runs in, nil outside cmux.
    var tabName: String?

    var message: String? { snapshot.message }
}
