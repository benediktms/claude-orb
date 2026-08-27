import AppKit
import MetalKit

/// Asserts plus a real shader compile. Exits the process either way.
func runSelfTest() {
    func s(_ status: String) -> Session {
        Session(pid: 1, cwd: "/tmp", sessionId: "x", name: "n", status: status, waitingFor: nil)
    }
    precondition(present([]).isEmpty)
    precondition(present([s("idle"), s("busy")]) == [.busy, .idle])          // severity order
    precondition(present([s("busy"), s("busy")]) == [.busy])                 // deduped
    precondition(present([s("wat")]) == [.idle])                             // unknown -> idle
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

    precondition(NSWorkspace.shared.urlForApplication(withBundleIdentifier: cmuxBundleID) != nil,
                 "cmux not installed under the expected bundle id")

    // A silent mismatch here corrupts every uniform after the count.
    precondition(MemoryLayout<Uniforms>.stride == 40)
    precondition(MemoryLayout<Uniforms>.offset(of: \.backdropOrigin) == 24)

    // Compiles the shader without opening a window — catches Metal syntax errors.
    let device = MTLCreateSystemDefaultDevice()!
    _ = OrbView.makePipeline(device)

    let live = liveSessions()
    precondition(!live.isEmpty, "expected at least this session")
    precondition(live.contains { latestMessage($0) != nil }, "expected one readable transcript")
    print("ok")
    exit(0)
}
