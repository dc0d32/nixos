# 2026-12-12: agent-status (workspaces and Copilot agent state in tmux and psmux)

## What was asked

A herdr-like view on tmux (psmux on Windows): workspaces (one per project, named by hand, not folder based),
full-screen windows inside them, a status marker per agent (working, waiting on me, waiting on background tasks,
done, idle), a glanceable two-row bar that only appears with two or more workspaces, and a layout that comes back
after a reboot with each Copilot pane relaunched the way it was started.

## How herdr marks "waiting for input"

It reads the screen. Copilot has a `notification` hook (`permission_prompt`, `elicitation_dialog`) and a
`permissionRequest` hook, but neither has a matching "prompt closed" event, so the state could stick. Herdr
instead matches the bottom of the pane against a manifest (`distribution/agent-detection/github-copilot.toml`,
Apache-2.0, version 2026.12.05.2): a footer with `enter to select` and `esc to cancel` is blocked, `Waiting for
background agents` is a wait on background work, `esc cancel` / `ctrl+c interrupt` is working, anything else is
idle. Herdr's only hook for Copilot is `sessionStart`, used to learn the session id for resume.

We copied those rules into `agent-status.py` (attribution in its header) and checked them against the real
Copilot CLI 1.0.61 in a throwaway tmux: the trust prompt and the shell-permission prompt read as waiting,
`◉ Working esc cancel` as working, the empty prompt as idle.

## Design (one Python file for every platform)

`flake-modules/agent-status/agent-status.py`, wired by `flake-modules/agent-status.nix`.

- **Hook** (`sessionStart`, `sessionEnd`): records pane, session id, and the launch command. Copilot fires
  `sessionStart` on the first prompt, not at startup; the payload carries `sessionId` and `cwd`. The pane comes from
  `$TMUX_PANE`, which Copilot passes on to hooks.
- **Daemon** (started from the multiplexer config with `run-shell -b`, one per server, pidfile lock): every second
  reads each recorded pane with `capture-pane`, classifies it, and writes the bar. A finished agent becomes `done`
  until its pane is on screen in an attached client, then `idle`. Working/waiting to idle needs two quiet polls, to
  ride out gaps between tool calls.
- **Bar**: everything is composed into multiplexer formats and options, so one implementation serves tmux and psmux
  (psmux keeps user options in one global map, so nothing is stored per session or window). With two or more
  sessions: `status 2`, row 0 workspaces and a summary, row 1 the windows of the current workspace. With one: the
  normal bar, window markers and `#{@agent_summary}` in `status-right`. Only single attributes per `#[...]`,
  because a comma inside a `#{?...}` branch splits it. Unsetting one `status-format[N]` element leaves a blank row,
  so single mode unsets the whole array (found by the first single-workspace test).
- **Look**: the current workspace and current window are the only bright accent pills (colour39, the existing
  "you are here" rule). Waiting is a red pill, loud. Working amber `●`, background wait purple `◐`, done green
  `✓`, idle grey `○`, shown on the chips and window tabs.
- **Keys**: `prefix w` workspace switcher (a `display-menu` styled like the bar), `prefix a` jump to the next
  waiting (else done) agent, `prefix (` / `prefix )` previous / next workspace in the top row's order (tmux's own
  versions go by name, not creation order; the binding passes only the client because a `$N` session id would be
  expanded by the shell running it), `prefix N` new workspace, `prefix M` move this window to another workspace,
  `prefix Ctrl-s` / `Ctrl-r` save / restore.
- **Restore**: only after the multiplexer died, never after you closed things on purpose.
  - The daemon keeps the snapshot equal to what is open now: any change (workspace, window, pane, layout, folder,
    agent) is written once it has held for two polls (about 1-2 s) and at least 3 s after the last write. So
    closing a workspace or window is saved too, and the last snapshot is what was open just before a crash.
    The previous snapshot is kept as `.prev`.
  - Closing the last workspace, or `kill-server`, runs the `session-closed` hook (tmux runs it even for the last
    session, and a synchronous `run-shell` finishes before the server exits). `agent-status closed` then marks
    the snapshot `clean`, and the next fresh server does not restore it. A crash (SIGKILL) and a reboot (SIGTERM)
    never run that hook, checked on tmux 3.7b, so those restore. On Linux the marker is also skipped while
    systemd reports `stopping`, in case panes die before the server during a shutdown. SIGHUP to everything ran
    the hook in 5 of 20 trials, so a plain SIGHUP shutdown could skip one restore; `prefix Ctrl-r` restores by hand.
  - A snapshot that is empty or a single bare shell is never restored (it is still saved, so it replaces an
    older bigger one).
  - On a fresh server with one default-named session the daemon restores, switches the client over and removes
    the placeholder. Writes are held for 45 s after a restore so a crash before the agents have registered again
    cannot drop them.
  - Each Copilot pane gets its launch command typed into the new shell with every `--resume` / `--resume=<id>` /
    `--continue` removed and `--resume=<session id>` added. Panes are created by splitting the newest pane so the
    order, and with it the layout cells, match the saved order.
  - A daemon that outlives a crashed server (tmux kills its jobs on a graceful exit, but not on SIGKILL) notices
    the new server's pid and hands over, so the new server's daemon does the restore.
- **Launch command**: the process the pane's shell started (wrapper included) is recorded. A wrapper that `exec`s
  copilot would leave `node /nix/store/.../index.js ...`, a path that disappears after garbage collection, so on
  zsh a `preexec` hook also saves the line as typed (`mywrapper cp --k1 --key2`) and restore prefers it. It is
  used only when it was saved within 30 s before the process started and has no `&&`, `|` or `;`.
  The name the wrapper uses for copilot does not matter.

## Files

- New: `flake-modules/agent-status.nix`, `flake-modules/agent-status/agent-status.py`.
- `flake-modules/tmux.nix`: `#{@agent_summary}` at the start of `status-right`.
- `flake-modules/bundles/home-base.nix`: imports `agent-status` (needs tmux).
- `flake-modules/impermanence.nix`: persist `~/.local/state/agent-status` (layout snapshots) and `~/.copilot`
  (resume needs the sessions; it was not persisted before).
- `flake-modules/windows/windows.nix`: deploys the script to `%USERPROFILE%\.agent-status`, the hook to
  `%USERPROFILE%\.copilot\hooks\agent-status.json`, the config block to `psmux.conf`, and warms uv's environment.
  It runs the script through `uv run --script` (psutil comes from the script's own header).

## Tested (throwaway tmux 3.7b servers, Nix-built package)

- Rules against synthetic screens and the real Copilot UI (above).
- Hook records the full launch command; `sessionEnd` removes the record.
- States and transitions: waiting, working, background wait, done, seen; `✗ homelab:bash finished` message.
- Two-row bar, one-row bar with summary, window markers, switcher menu, jump to next waiting.
- Restore scenarios (throwaway servers): close one of three workspaces then SIGKILL the server restores the two
  that were open; closing the last workspace or `kill-server` marks the snapshot clean and a fresh tmux is not
  restored; SIGTERM restores; closing down to one bare shell restores nothing.
- Reboot simulation: kill the server, start a new one, workspaces, windows, three-pane layout with the right
  folders, custom window name and both Copilot panes come back with `--resume=<id>`.
- Config reload (`source-file`): the markers vanish and return within 5 s.

## Not tested

- psmux on Windows: the script, `uv run`, `capture-pane`, `status-format[N]`, `set-window-option -g`,
  `#{socket_path}` (falls back to `$TMUX`), `display-menu` styling, and the hook's `powershell` command. If
  anything fails, `agent-status status` and `%LOCALAPPDATA%\agent-status\daemon.log` are the places to look.
- The zsh `preexec` hook was checked by sourcing the generated snippet, not through a real `home-manager switch`.
- Desktop notifications (`osascript` / `notify-send`); the in-multiplexer message was seen.

## Known limits

- Panes only count once Copilot's first prompt has fired `sessionStart`, so Copilot's startup trust prompt is not
  tracked.
- A screen rule is only as good as Copilot's footer text; when Copilot changes it, copy herdr's newer manifest.
- A shutdown that hangs up every pane before the server stops could be taken for "closed on purpose" and skip one
  restore (see Restore); `prefix Ctrl-r` restores the last snapshot by hand.
- On Windows a launched command line is the process command line only (no typed-line capture).
- tmux substitutes only the first `%%` in a `command-prompt` template, so "new workspace" first created the session
  and then failed with `can't find ...: %%`. The templates use `%1` for every occurrence.
- A command run from a menu or `run-shell` does not reliably act on the window you were looking at (moving the
  window once took the only window of another workspace and closed it). `prefix M` and the switcher's "Move this
  window to…" now pass the window id and use `move-window -s <id>`.

## psmux: one server per workspace

psmux runs a separate server for every session. That breaks four assumptions made for tmux, and the script now
handles them (`PER_SESSION`, on for Windows and forced on tmux with `AGENT_STATUS_PERSESSION=1` for testing):

- Session ids (`$0`) and pane ids (`%0`) repeat from server to server. Everything is keyed by workspace name
  (pane key `name|%N`; the hook gets the name from `PSMUX_SESSION`, which psmux exports into every pane), and
  commands on a pane or window use `name:window.pane` targets built from a fresh listing, never a bare `%N`/`@N`.
- `list-panes -a` and `set -g` reach one server only. Panes are listed per workspace (`list-sessions`, then
  `list-panes -s -t name`), and the window formats, summary and status rows are set on each workspace's own server
  with `set-option -g -t name ...`, one invocation per command (window ids differ per server, so each server gets a
  window format built from its own windows).
- Every server runs the config's `run-shell -b ... daemon` line. `#{socket_path}` is the same for all servers of a
  namespace, so one lock serves them; a second daemon exits at once, unless the holder has lost its multiplexer
  (flag `ok: false`), in which case it takes over.
- `switch-client` has no `-c` in psmux and `display-menu` runs from the key binding's own client, so `-c` is not
  passed. The window-move entries are not offered (no cross-server window move); `prefix M` says so.

Tested with a stand-in `psmux` (a script routing every command to a per-workspace tmux server by its `-t` target,
refusing bare `%N`/`@N`/`$N` targets and `list-panes -a`): three workspaces whose windows all had id `@0`, pane
`%0` and session `$0`, an agent in each; each server showed only its own window's marker, the summary and both
status rows were on every server, one daemon ran when two were started, closing a workspace updated the others
and dropped back to one row at one workspace, the switcher menu, `next` and `prefix (` / `)` issued the right
named commands, and after killing every server the three workspaces, their layouts, folders and resumed agents
came back. It found one real bug (the snapshot keyed workspaces by `$N`, so identical ids merged them). tmux mode
was re-run after the changes (bar, `(`, `)`, `a`, switcher, crash restore).

Not tested against real psmux: whether its `set-option -g -t name window-status-format` really lands in that server's
window options as its docs describe, `switch-client` across servers, the `session-closed` hook (so closing the
last workspace may not mark the snapshot clean there), and the config's `new-session` chaining for `prefix N`.

## Mouse

In a custom `status-format` line only `#[range=...]` markers are clickable (tmux's own default line carries them,
which is why the normal bar is clickable and the two-row bar was not). Row 0 now wraps each workspace chip in
`range=session|<session id>` and row 1 wraps each window tab in `range=window|#{window_index}`; the default
`MouseDown1Status` binding then switches there. Tested with synthetic SGR mouse clicks on a throwaway tmux: each
chip and each window tab switched correctly. On psmux the window tabs are clickable the same way; the workspace chips
are not (the session id repeats from server to server, so no session range is written there).

## Config reload

tmux (and psmux) read their config only when a server starts, so `home-manager switch` / `hm_win` never reached a
running multiplexer; `prefix r` was the only way. Two layers now:

- `home.activation.reloadTmux` (tmux.nix, Linux/macOS): right after home-manager writes the files, `source-file`
  the config into every running tmux server of the user (sockets under `$TMUX_TMPDIR` or `/tmp/tmux-<uid>`); a
  server from an older tmux than the package refuses and is skipped. This is also what upgrades a running
  daemon that predates the watcher.
- The daemon watches the config files (`#{config_files}`, else `~/.config/tmux/tmux.conf` / `~/.tmux.conf`, or
  `~/.psmux.conf` on Windows; override with `AGENT_STATUS_CONF`): path (Nix re-points the symlink), mtime and size.
  A change seen on two polls in a row (so a half-copied file is not sourced) is sourced; on psmux that is done for
  each workspace's server. The bar it owns is re-applied on the next poll.
- A daemon records the hash of its own script; a daemon started from different code (the reloaded config points at
  the new store path) takes over from the old one, which exits when it sees the lock change.
- The Linux/macOS config is now safe to re-source: `terminal-overrides` and `terminal-features` are reset before
  being appended to. Three reloads of the generated config left option, binding and hook counts unchanged.

Tested on throwaway servers: edits to the loaded config were picked up within seconds and the two-row bar
survived the reload; the activation snippet (extracted from the built `activate`) reloaded a server; two starts of
one daemon version kept one process, and a start of a changed version replaced the old one.
Not tested: psmux (`source-file -t <workspace>` is assumed to target that workspace's server).
