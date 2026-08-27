import AppKit

// MARK: - Jumping to a session in cmux

let cmuxBundleID = "com.cmuxterm.app"

/// One cmux tab. `sessionID` is the Claude session cmux resumed into it, which
/// cmux calls the resume binding's checkpoint id — it equals the session id
/// `claude agents --json` reports, so the match is an identity, not a heuristic.
struct CmuxSurface {
    let id: String
    let paneID: String
    let sessionID: String
    /// The tab title as cmux draws it, status glyph and all.
    let title: String

    /// cmux prefixes the title with its own status glyph — "\u{25D0} orb". The card
    /// shows the status itself, so the glyph is dropped and the name kept.
    var tabName: String {
        let parts = title.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let glyph = parts[0].first, parts[0].count == 1,
              !glyph.isLetter, !glyph.isNumber else { return title }
        return String(parts[1])
    }
}

/// Decodes the workspace UUIDs out of `cmux rpc system.tree`.
func cmuxWorkspaces(tree: Data) -> [String] {
    guard let root = try? JSONSerialization.jsonObject(with: tree) as? [String: Any],
          let windows = root["windows"] as? [[String: Any]] else { return [] }
    return windows.flatMap { ($0["workspaces"] as? [[String: Any]] ?? []) }
                  .compactMap { $0["id"] as? String }
}

/// Decodes `cmux rpc surface.list`, keeping only surfaces bound to a session.
func cmuxSurfaces(list: Data) -> [CmuxSurface] {
    guard let root = try? JSONSerialization.jsonObject(with: list) as? [String: Any],
          let surfaces = root["surfaces"] as? [[String: Any]] else { return [] }
    return surfaces.compactMap { surface in
        guard let id = surface["id"] as? String,
              let pane = surface["pane_id"] as? String,
              let binding = surface["resume_binding"] as? [String: Any],
              let session = binding["checkpoint_id"] as? String else { return nil }
        return CmuxSurface(id: id, paneID: pane, sessionID: session,
                           title: surface["title"] as? String ?? "")
    }
}

/// Separates the per-workspace replies inside one batched call.
private let recordSeparator = "\u{01}"

/// Every cmux tab that is bound to a Claude session. Two round trips: the tree
/// names the workspaces, then one batched call lists the surfaces in all of
/// them, because `surface.list` takes a single workspace at a time.
func cmuxBoundSurfaces() -> [CmuxSurface] {
    guard let tree = shell("cmux rpc system.tree")?.data(using: .utf8) else { return [] }
    let workspaces = cmuxWorkspaces(tree: tree)
    guard !workspaces.isEmpty else { return [] }
    let batched = workspaces
        .map { "cmux rpc surface.list '{\"workspace_id\":\"\($0)\"}'" }
        .joined(separator: "; echo '\(recordSeparator)'; ")
    guard let out = shell(batched) else { return [] }
    return out.components(separatedBy: recordSeparator)
        .flatMap { cmuxSurfaces(list: Data($0.utf8)) }
}

/// The name of the cmux tab each session is running in, keyed by session id.
/// Read every poll: a tab can be renamed while the session runs. Two tabs
/// resumed into one session is cmux's business, not the orb's — the first wins.
func cmuxTabNames(surfaces: [CmuxSurface]) -> [String: String] {
    Dictionary(surfaces.filter { !$0.tabName.isEmpty }.map { ($0.sessionID, $0.tabName) },
               uniquingKeysWith: { first, _ in first })
}

/// Focuses the exact cmux tab running this session.
///
/// `surface.focus` selects the tab and switches to its workspace; it leaves
/// keyboard focus on whichever pane already had it, so `pane.focus` follows.
/// Resolved on click rather than reused from the poll — fresher, and a tab
/// moved between workspaces since then still resolves.
/// Sessions running outside cmux match nothing and the click is a no-op.
func focusInCmux(sessionID: String) {
    DispatchQueue.global(qos: .userInitiated).async {
        guard let hit = cmuxBoundSurfaces().first(where: { $0.sessionID == sessionID })
        else { return }
        _ = shell("cmux rpc surface.focus '{\"surface_id\":\"\(hit.id)\"}'"
                  + " && cmux rpc pane.focus '{\"pane_id\":\"\(hit.paneID)\"}'")
        activateCmux()
    }
}

/// cmux's own focus commands move focus *within* cmux; they do not make it the
/// frontmost application. This overlay is a non-activating panel and never
/// becomes active itself, so nothing raises cmux unless we ask for it.
func activateCmux() {
    let workspace = NSWorkspace.shared
    guard let url = workspace.urlForApplication(withBundleIdentifier: cmuxBundleID) else { return }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    workspace.openApplication(at: url, configuration: configuration)
}
