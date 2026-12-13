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
