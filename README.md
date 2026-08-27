# claude-orb

A floating macOS overlay showing the live status of every Claude Code session
on the machine, plus a Metal-rendered orb. A SwiftPM executable with no
dependencies.

```sh
ccorb                      # build if needed, start it (no-op if already running)
swift run orb              # run in the foreground
swift run orb --selftest   # asserts + shader compile, no window
```

`ccorb` is a wrapper in this repo; symlink it onto your PATH:

```sh
ln -s "$PWD/ccorb" ~/.local/bin/ccorb
```

It builds `-c release` and launches the binary, so only the first start after
a change pays for a compile.

Drag the orb to move it, the chevron collapses the stack to a count badge,
right-click quits.

## What a ball means

Each session is one ball inside the shell, and each subagent it currently has in
flight is a smaller one alongside. Colour is status — waiting, busy, idle — size
is the model, so an opus session outweighs a haiku one and a helper is a pebble
next to its parent. A ball that is *working* at `xhigh` effort or above has
lightning crawling over it, heavier at `max`, so one
ball can be crackling while the next sits calm. A session at the prompt never
arcs, whatever effort it will use when it resumes.

The card repeats the same two facts in words — `repo  branch  ● high  opus` —
using Claude Code's own effort glyphs and its `suggestion` blue. Under them it
names the cmux tab the session runs in, then what the session last said.

Status comes from `claude agents --json`; model, effort and the live subagents
are read out of the session transcript, whose format Anthropic documents as
internal, so all three fail soft to nothing.

## Layout

| File | What's in it |
| --- | --- |
| `Sources/ClaudeOrb/Session.swift` | The `Orb` statuses, the `Session` model, and the lobe geometry the shader is driven with. |
| `Sources/ClaudeOrb/Shell.swift` | Everything that shells out for data: the roster, transcripts, git. |
| `Sources/ClaudeOrb/Cmux.swift` | Resolving a session to a cmux tab and focusing it. |
| `Sources/ClaudeOrb/Shaders/Orb.metal` | The orb itself. Compiled at launch, not at build time. |
| `Sources/ClaudeOrb/OrbView.swift` | The `MTKView` that loads that shader and feeds it uniforms. |
| `Sources/ClaudeOrb/Cards.swift` | The session cards and the spring that places them. |
| `Sources/ClaudeOrb/App.swift` | The panel, the poll loop, the layout. |
| `Sources/ClaudeOrb/SelfTest.swift` | `--selftest`. |

SwiftPM has no Metal build step, so `Orb.metal` ships as a bundled resource and
is compiled by `makeLibrary(source:)` at launch. A syntax error in it therefore
surfaces at startup — or in `--selftest`, which builds the pipeline.

## Where the data comes from

- **Status and roster:** `claude agents --json`, polled every 2s. Covers every
  live session for the current user with no registration — `status` is
  `idle` / `busy` / `waiting`, and `waitingFor` names the blocker.
- **Repo and branch:** one `git rev-parse --show-toplevel --abbrev-ref HEAD`
  against the session's cwd. Sessions outside a repo omit the line.
- **Latest message per session:** the tail of that session's transcript at
  `~/.claude/projects/<encoded-cwd>/<sessionId>.jsonl`. Text only; the entry
  format is internal to Claude Code, so every step fails soft.
- **Tab name:** cmux records the session id it resumed a tab into (see below),
  so the tab's own title — minus the status glyph cmux prefixes it with —
  labels the card. A session outside cmux falls back to the roster's name.
- **Click to jump:** cmux records the session id it resumed a tab into, as that
  tab's resume-binding checkpoint id. Matching it against `sessionId` is an
  identity, so `cmux rpc surface.focus` lands on the exact tab, and
  `pane.focus` moves keyboard focus to it. A session outside cmux is a no-op.

## Tuning the orb

The numbers worth turning, in `Orb.metal` unless noted:

| Value | Effect |
| --- | --- |
| `orbSize` (App.swift) | The panel's orb square, in points. |
| `sheen` | The shell and halo colour. Session status is carried by the balls inside, not the shell. |
| `camera` | Eye distance. Smaller exaggerates the perspective, so depth changes a ball's size more. |
| `lobeSpread(busy:)` (Session.swift) | How far the balls drift from centre — the amount the silhouette deforms. |
| `lobeRate(busy:)` (Session.swift) | How fast the balls orbit. Below roughly 1.0 the silhouette stops reading as moving. |
| `coreRadius` | The central mass that fuses the balls into one body. Lower it and the shell reads as separate blobs. |
| `tight` | Falloff of each ball's contribution to the shell. Higher separates them, lower fuses them. |
| `gapWanted` / its `0.10` gain | Minimum separation the balls repel to, and how hard they push. A high gain visibly snaps. |
| `0.05 + 0.95 * pow(fres, 2.1)` | Shell opacity: the constant is how solid it looks face-on, the rest how much collects at the rim. Near-zero face-on is what makes it read as a soap film rather than frosted glass. |
| `bulk` / `core` / `skin` gains | The three shells of a ball: its body, its white-hot centre, its own lit limb. A core narrower than one march step flickers. |
| `s.w * 0.62` | Ball size relative to its lobe. |

## Auto-hide

Off by default. With `--auto-hide`, the overlay fades out while cmux is the
frontmost application and fades back in as soon as focus moves elsewhere —
useful because cmux already shows those sessions. `setHidden` in `App` drives it,
off `NSWorkspace.didActivateApplicationNotification`; the Metal view is paused
once the fade completes.

## Known limits

- Sessions with a cwd over 200 characters show no message: those transcript
  paths are stored truncated and hashed, which this does not reproduce.
- Status is only as fresh as the 2s poll. Claude Code's `Notification` hook
  (`permission_prompt`) would cut that to sub-second if it ever matters.
