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
| `orbSize` | The panel's orb square, in points. |
| `sheen` | The shell and halo colour. Session status is carried by the balls inside, not the shell. |
| `camera` | Eye distance. Smaller exaggerates the perspective, so depth changes a ball's size more. |
| `lobeSpread(busy:)` | How far the balls drift from centre — the amount the silhouette deforms. |
| `lobeRate(busy:)` | How fast the balls orbit. Below roughly 1.0 the silhouette stops reading as moving. |
| `coreRadius` | The central mass that fuses the balls into one body. Lower it and the shell reads as separate blobs. |
| `tight` | Falloff of each ball's contribution to the shell. Higher separates them, lower fuses them. |
| `gapWanted` / its `0.10` gain | Minimum separation the balls repel to, and how hard they push. A high gain visibly snaps. |
| `0.05 + 0.95 * pow(fres, 2.1)` | Shell opacity: the constant is how solid it looks face-on, the rest how much collects at the rim. Near-zero face-on is what makes it read as a soap film rather than frosted glass. |
| `bulk` / `core` / `skin` gains | The three shells of a ball: its body, its white-hot centre, its own lit limb. A core narrower than one march step flickers. |
| `s.w * 0.62` | Ball size relative to its lobe. |

## Auto-hide

While cmux is the frontmost application the overlay fades out, and it fades
back in as soon as focus moves elsewhere. `--always-on` skips this, which is
the only way to see the orb while working on the orb. `setHidden` in `AppState` drives it,
off `NSWorkspace.didActivateApplicationNotification`; the Metal view is paused
once the fade completes.

## Known limits

- Sessions with a cwd over 200 characters show no message: those transcript
  paths are stored truncated and hashed, which this does not reproduce.
- Status is only as fresh as the 2s poll. Claude Code's `Notification` hook
  (`permission_prompt`) would cut that to sub-second if it ever matters.
