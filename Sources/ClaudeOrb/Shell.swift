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

/// Latest assistant text for a session, read from its transcript.
///
/// The transcript is only ever used for message *text* — status comes from
/// `claude agents --json`. Anthropic documents the entry format as internal
/// and liable to change, so every step here fails soft to nil.
/// Known gap: cwd paths over 200 chars are stored truncated + hashed, which
/// this does not reproduce, so those sessions show no message.
func latestMessage(_ session: Session) -> String? {
    let root = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
        ?? NSHomeDirectory() + "/.claude"
    let encoded = String(session.cwd.map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : "-" })
    let url = URL(fileURLWithPath: "\(root)/projects/\(encoded)/\(session.sessionId).jsonl")

    guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? fh.close() }
    let end = (try? fh.seekToEnd()) ?? 0
    try? fh.seek(toOffset: end > 65_536 ? end - 65_536 : 0)
    guard let data = try? fh.readToEnd() else { return nil }

    // Reverse order; the first (possibly half-) line fails to parse and is skipped.
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              obj["isSidechain"] as? Bool != true,
              obj["type"] as? String == "assistant",
              let message = obj["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]] else { continue }
        let text = blocks
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined(separator: " ")
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
    }
    return nil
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
    let message: String?
    let git: GitContext?
}
