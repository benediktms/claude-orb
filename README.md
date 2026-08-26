# claude-orb

A floating macOS overlay showing the live status of every Claude Code session
on the machine, plus a Metal-rendered orb. One Swift file, no dependencies, no
build system.

```sh
ccorb                      # start it (no-op if already running)
swift orb.swift            # run in the foreground
swift orb.swift --selftest # asserts + shader compile, no window
```

`ccorb` is a wrapper in this repo; symlink it onto your PATH:

```sh
ln -s "$PWD/ccorb" ~/.local/bin/ccorb
```

It compiles on every launch, which costs a few seconds. Precompile with
`swiftc -O orb.swift -o orb` if that ever grates.

Drag the orb to move it, the chevron collapses the stack to a count badge,
right-click quits.

## Where the data comes from

- **Status and roster:** `claude agents --json`, polled every 2s. Covers every
  live session for the current user with no registration — `status` is
  `idle` / `busy` / `waiting`, and `waitingFor` names the blocker.
- **Repo and branch:** one `git rev-parse --show-toplevel --abbrev-ref HEAD`
  against the session's cwd. Sessions outside a repo omit the line.
- **Latest message per session:** the tail of that session's transcript at
  `~/.claude/projects/<encoded-cwd>/<sessionId>.jsonl`. Text only; the entry
  format is internal to Claude Code, so every step fails soft.
- **Click to jump:** cmux records the session id it resumed a tab into, as that
  tab's resume-binding checkpoint id. Matching it against `sessionId` is an
  identity, so `cmux rpc surface.focus` lands on the exact tab, and
  `pane.focus` moves keyboard focus to it. A session outside cmux is a no-op.

## Tuning the orb

The shader is a string in `orb.swift`. The numbers worth turning:

| Value | Effect |
| --- | --- |
| `claudeOrange` | The orb's colour. Status is carried by the card icons, not the orb. |
| `swirlSpeed(busy:)` | Interior swirl velocity. Idle is slow but never still. |
| `lobeSpread(busy:)` | How far the four lobes drift from centre — the amount of deformation. |
| `lobeRate(busy:)` | How fast the lobes orbit. Below roughly 1.0 the silhouette stops reading as moving. |
| `0.80 - 0.05 * f` | Lobe radii. Raising the base grows the orb; a larger decrement makes the lobes less equal. |
| `tight` | Lobe falloff. Higher separates the lobes, lower fuses them into one ball. |
| `0.16 + 0.78 * (1.0 - diff)` | Tint everywhere, then how much more collects on the unlit side. |
| `0.55 * fres` | How much tint collects at the rim. |
| `n * 0.30` | Noise strength. |
| `warp(dom * 0.55, …)` | Noise feature size — lower is larger and softer. |

## Known limits

- Sessions with a cwd over 200 characters show no message: those transcript
  paths are stored truncated and hashed, which this does not reproduce.
- Status is only as fresh as the 2s poll. Claude Code's `Notification` hook
  (`permission_prompt`) would cut that to sub-second if it ever matters.
