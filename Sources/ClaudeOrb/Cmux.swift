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
        return CmuxSurface(id: id, paneID: pane, sessionID: session)
    }
}

/// Focuses the exact cmux tab running this session.
///
/// `surface.focus` selects the tab and switches to its workspace; it leaves
/// keyboard focus on whichever pane already had it, so `pane.focus` follows.
/// Resolved on click rather than on every poll — fresher, and free when unused.
/// Sessions running outside cmux match nothing and the click is a no-op.
func focusInCmux(sessionID: String) {
    DispatchQueue.global(qos: .userInitiated).async {
        guard let tree = shell("cmux rpc system.tree")?.data(using: .utf8) else { return }
        for workspace in cmuxWorkspaces(tree: tree) {
            guard let list = shell("cmux rpc surface.list '{\"workspace_id\":\"\(workspace)\"}'")?
                    .data(using: .utf8),
                  let hit = cmuxSurfaces(list: list).first(where: { $0.sessionID == sessionID })
            else { continue }
            _ = shell("cmux rpc surface.focus '{\"surface_id\":\"\(hit.id)\"}'"
                      + " && cmux rpc pane.focus '{\"pane_id\":\"\(hit.paneID)\"}'")
            activateCmux()
            return
        }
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
