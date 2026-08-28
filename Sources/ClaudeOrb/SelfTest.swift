import AppKit
import MetalKit

/// Asserts plus a real shader compile. Exits the process either way.
func runSelfTest() {
    func s(_ status: String) -> Session {
        Session(pid: 1, cwd: "/tmp", sessionId: "x", name: "n", status: status, waitingFor: nil,
                startedAt: nil, messagingSocketPath: nil)
    }
    precondition(present([]).isEmpty)
    precondition(present([s("idle"), s("busy")]) == [.busy, .idle])          // severity order
    precondition(present([s("busy"), s("busy")]) == [.busy])                 // deduped
    precondition(present([s("wat")]) == [.idle])                             // unknown -> idle

    // A roster entry with no status at all must not fail the whole decode.
    let roster = Data("""
    [{"pid":1,"cwd":"/tmp","sessionId":"a","name":"n","status":"busy"},
     {"pid":2,"cwd":"/tmp","sessionId":"b","name":"m"}]
    """.utf8)
    let decoded = try! JSONDecoder().decode([Session].self, from: roster)
    precondition(decoded.count == 2)
    precondition(decoded[1].orb == .idle)
    let window = Window(Data("{\"a\":1}\n{\"b\":2}\nhalf".utf8))
    precondition(window.lines.count == 3)
    precondition(String(decoding: window.line(window.lines[0]), as: UTF8.self) == "half")
    precondition(String(decoding: window.line(window.lines[2]), as: UTF8.self) == "{\"a\":1}")
    precondition(window.contains(window.lines[2], Array("\"a\"".utf8)))
    precondition(!window.contains(window.lines[2], Array("\"b\"".utf8)))
    precondition(Window(Data("x\n".utf8)).lines.count == 2)
    precondition(Window(Data()).lines.count == 1)
    precondition((try? JSONSerialization.jsonObject(with: window.line(window.lines[1]))) != nil)

    let here = FileManager.default.currentDirectoryPath
    if let expected = shell("git -C '\(here)' rev-parse --show-toplevel --abbrev-ref HEAD 2>/dev/null"),
       expected.split(separator: "\n").count == 2 {
        let want = expected.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let mine = gitContext(here)
        precondition(mine?.repo == want[0].split(separator: "/").last.map(String.init))
        precondition(mine?.branch == want[1])
    }
    precondition(gitContext("/") == nil)

    func entry(pid: Int, socket: String?) -> Session {
        Session(pid: pid, cwd: "/tmp", sessionId: "x", name: "n", status: "idle",
                waitingFor: nil, startedAt: 0, messagingSocketPath: socket)
    }
    precondition(alive(entry(pid: Int(getpid()), socket: "/tmp")))
    precondition(!alive(entry(pid: Int(getpid()), socket: "/tmp/orb-no-such-socket")))
    precondition(!alive(entry(pid: Int(getpid()), socket: nil)))
    precondition(!alive(entry(pid: 0x7FF_FFFF, socket: "/tmp")))

    precondition("a  b\nc".truncated(10) == "a b c")
    precondition("abcdefghij".truncated(5) == "abcde…")
    precondition(s("waiting").label == "Waiting")
    precondition(lobeSpread(busy: 0) > 0)
    precondition(lobeSpread(busy: 3) > lobeSpread(busy: 1))
    precondition(lobeSpread(busy: 99) == lobeSpread(busy: 5))
    precondition(lobeRate(busy: 0) > 0)
    precondition(lobeRate(busy: 99) == lobeRate(busy: 5))
    precondition(excitement(hover: false, dragging: false) == (0, 0))
    precondition(excitement(hover: true, dragging: false).glow > 0)
    precondition(excitement(hover: true, dragging: false).spin == 0)
    precondition(excitement(hover: false, dragging: true).glow
                 > excitement(hover: true, dragging: false).glow)
    precondition(excitement(hover: false, dragging: true).spin == 1)
    precondition(Orb.waiting.severity < Orb.busy.severity)
    precondition(Orb.busy.severity < Orb.idle.severity)
    precondition(Orb.busy.vector.z > Orb.busy.vector.y)

    precondition(Model(id: "claude-opus-5") == .opus)
    precondition(Model(id: "claude-haiku-4-5-20251001") == .haiku)   // dated id still matches
    precondition(Model(id: "sonnet") == .sonnet)                     // subagent meta alias
    precondition(Model(id: nil) == .unknown)
    precondition(Model(id: "gpt-9") == .unknown)
    precondition(Model.opus.scale > Model.sonnet.scale)
    precondition(Model.sonnet.scale > Model.haiku.scale)
    precondition(Effort.medium.intensity == 0)
    precondition(Effort.max.intensity > Effort.xhigh.intensity)
    precondition(Effort.high.intensity == 0)
    precondition(Effort.xhigh.intensity > 0)
    precondition(Effort(rawValue: "xhigh") == .xhigh)
    precondition(Effort.max.symbol != Effort.high.symbol)

    precondition(Ball(orb: .busy, model: .opus).radius > Ball(orb: .busy, model: .haiku).radius)
    precondition(Ball(orb: .busy, model: .opus, child: true).radius
                 < Ball(orb: .busy, model: .haiku).radius)          // a helper never outgrows a session
    precondition(Ball(orb: .waiting, model: .opus).vector.w == Model.opus.scale)
    precondition(Ball(orb: .busy, model: .opus, effort: .max).arc == 1)
    precondition(Ball(orb: .idle, model: .opus, effort: .max).arc == 0)   // idle never arcs
    precondition(Ball(orb: .waiting, model: .opus, effort: .max).arc == 0)

    func row(_ status: String, _ snap: Snapshot) -> Row {
        Row(session: s(status), snapshot: snap, git: nil)
    }
    let heavy = row("busy", Snapshot(effort: .xhigh, model: .opus, agents: [.haiku, .sonnet]))
    let calm  = row("idle", Snapshot(effort: .low, model: .sonnet))
    let shown = balls([calm, heavy])
    precondition(shown.count == 4)                                   // 2 sessions + 2 helpers
    precondition(shown[0].orb == .busy && shown[0].model == .opus)   // severity first
    precondition(shown.suffix(2).allSatisfy(\.child))                 // helpers trail the roster
    precondition(shown[0].arc > 0 && shown[1].arc == 0)              // per ball, not per orb
    precondition(shown.suffix(2).allSatisfy { $0.arc == 0 })         // too small to carry a bolt
    precondition(shown.suffix(2).allSatisfy { $0.vector.x == 1 && $0.vector.z == 1 })  // helpers are white
    precondition(matched([1, 2] as [Float], to: [9, 9, 9]) == [1, 2, 9])
    precondition(balls(Array(repeating: heavy, count: 9)).count == maxOrbLobes)

    let showing = [Orb.busy.vector, Orb.idle.vector]
    precondition(matched(showing, to: [Orb.waiting.vector]) == [Orb.busy.vector])   // eases
    precondition(matched(showing, to: showing + [Orb.none.vector]).last == Orb.none.vector)

    var spring = Spring(value: 0, target: 1, delay: 0.1)
    spring.step(1.0 / 60)
    precondition(spring.value == 0)
    var peak: CGFloat = 0
    for _ in 0..<600 { spring.step(1.0 / 60); peak = max(peak, spring.value) }
    precondition(peak > 1.05)
    precondition(spring.settled && abs(spring.value - 1) < 0.001)

    precondition(gitContext("/Users") == nil)
    precondition(gitContext(FileManager.default.currentDirectoryPath)?.repo == "claude-orb")
    precondition(gitContext(FileManager.default.currentDirectoryPath)?.branch.isEmpty == false)

    let tree = Data("""
    {"windows": [{"id": "W1", "workspaces": [{"id": "WS1"}, {"id": "WS2"}]}]}
    """.utf8)
    precondition(cmuxWorkspaces(tree: tree) == ["WS1", "WS2"])
    precondition(cmuxWorkspaces(tree: Data("{}".utf8)).isEmpty)

    let list = Data("""
    {"surfaces": [
      {"id": "S1", "pane_id": "P1", "resume_binding": {"checkpoint_id": "sess-a"}},
      {"id": "S2", "pane_id": "P2", "resume_binding": null},
      {"id": "S3", "pane_id": "P3"}
    ]}
    """.utf8)
    precondition(cmuxSurfaces(list: list).count == 1)
    precondition(cmuxSurfaces(list: list).first?.sessionID == "sess-a")
    precondition(cmuxSurfaces(list: list).first?.paneID == "P1")
    precondition(cmuxSurfaces(list: list).first?.tabName == "")   // no title, no name

    let titled = Data("""
    {"surfaces": [
      {"id": "S1", "pane_id": "P1", "title": "\u{25D0} orb",
       "resume_binding": {"checkpoint_id": "sess-a"}},
      {"id": "S2", "pane_id": "P2", "title": "two words",
       "resume_binding": {"checkpoint_id": "sess-b"}}
    ]}
    """.utf8)
    let named = cmuxSurfaces(list: titled)
    precondition(named.first?.tabName == "orb")          // cmux's status glyph is dropped
    precondition(named.last?.tabName == "two words")     // a real name is left alone
    precondition(cmuxTabNames(surfaces: named) == ["sess-a": "orb", "sess-b": "two words"])

    precondition(NSWorkspace.shared.urlForApplication(withBundleIdentifier: cmuxBundleID) != nil,
                 "cmux not installed under the expected bundle id")

    // A silent mismatch here corrupts every uniform after the count.
    precondition(MemoryLayout<Uniforms>.stride == 40)
    precondition(MemoryLayout<Uniforms>.offset(of: \.backdropOrigin) == 24)

    precondition(MemoryLayout<GlassUniforms>.stride == 40)
    precondition(MemoryLayout<GlassUniforms>.offset(of: \.radius) == 24)

    // Compiles both shaders without opening a window — catches Metal syntax errors.
    let device = MTLCreateSystemDefaultDevice()!
    _ = OrbView.makePipeline(device)
    _ = GlassPane.makePipeline(device)

    let jsonl = URL(fileURLWithPath: NSTemporaryDirectory() + "orb-selftest.jsonl")
    try! """
    {"type":"assistant","effort":"high","message":{"model":"claude-opus-5","content":[{"type":"text","text":"real"}]}}
    {"type":"assistant","message":{"model":"<synthetic>","content":[{"type":"text","text":"Request interrupted"}]}}

    """.write(to: jsonl, atomically: true, encoding: .utf8)
    let size = (try! FileManager.default.attributesOfItem(atPath: jsonl.path)[.size] as! NSNumber).uint64Value
    let pastSyntheticTail = readTranscript(jsonl, size: size)
    precondition(pastSyntheticTail.model == .opus)
    precondition(pastSyntheticTail.effort == .high)
    try? FileManager.default.removeItem(at: jsonl)

    let live = liveSessions()
    precondition(!live.isEmpty, "expected at least this session")
    let read = live.map(snapshot)
    precondition(read.contains { $0.message != nil }, "expected one readable transcript")
    precondition(read.contains { $0.model != .unknown }, "expected one readable model")
    print("ok")
    exit(0)
}
