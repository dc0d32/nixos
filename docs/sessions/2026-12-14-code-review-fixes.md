# 2026-12-14: repo review and fixes (agent-status, tmux, AdGuard deploy, docs)

A holistic code review (agent `code-review`, read-only, about 18 minutes) found three high-severity bugs in the agent-status daemon and a
list of medium and low issues across the repo. All of them were fixed; each fix was exercised on a throwaway tmux server. No secrets
were committed anywhere (scan of both repos) and nothing impure had crept into CI.

## High
1. **`classify()` regexes backtracked exponentially.** The two "waiting for input" patterns (a port of herdr's Rust rule) took 2.6 s at 22
   comma-separated items on a line, over 100 s at 28, so a long list on a Copilot screen froze the single-threaded daemon (bar,
   notifications, snapshots), and a restarted daemon hit the same screen. Fix: unambiguous segments (a segment starts with a non-space),
   only the last 60 lines are scanned and each is capped at 300 characters. 18 real-UI and adversarial cases, the worst now under a
   millisecond (`n=400` list, 1000 spaces, 100 long lines).
2. **A daemon start could kill a live Copilot session.** `auto_restore` took "one session, named with digits, one pane" for a fresh
   server. A daemon restart after a script change (the 02:00 auto-update changes the store path, `reloadTmux` sources the config, a new
   daemon starts with `first=True`) replaced the running session with an old snapshot. Now `fresh_server()` requires: the session was
   created within 30 s (600 s on psmux, whose servers can be pre-started), the pane's process is an idle shell with no child
   process, no agent record exists for it, and the restore was not already done for that session (`restored_<server>.json`).
3. **Manual `prefix Ctrl-r` duplicated windows.** Session names were split on whitespace, so `my work` looked absent; the restore then
   added the saved windows to the live session and sent `--resume` into them. Now one name per line, and when the first window of a
   workspace cannot be created the whole workspace is skipped.

## Medium
- `apply-adguard.sh --capture`: BSD sed does not know `\s`, so on macOS the bcrypt hash stayed in the template and was written before
  the check. Now `[[:space:]]`, checked and written atomically. Also: the vault is read as `p@` with `sudo -n` (root login is not allowed
  on NixOS hosts; needs a `homelab-sudo andromeda` window), the diff goes to a private `mktemp` file with the hash line masked, and
  `--deploy` no longer chains `A && B && C || true; mv`: it checks the rendered file, the uploaded byte count and AdGuard's own
  `--check-config` before the `mv`, and keeps the five newest backups. Exercised against a fake router (truncated upload, rejected
  config: live file unchanged and no stray `.new`; good deploy: replaced, backups pruned); not run against the real router.
- macOS notifications never fired (the text went through `json.dumps`, which writes `\u2717`, and AppleScript has no `\u`). The text is
  now an `osascript` argument (also safe for quotes); notification text reaches `display-message` with `#` doubled (`#(cmd)` in a
  name is no longer expanded).
- Windows: subprocess output and hook stdin decoded as the ANSI code page. Now UTF-8 with replacement everywhere, `write_json`
  retries `os.replace` on `PermissionError`, `daemon.log` is closed and capped. (Not run on Windows.)
- Records of agent panes were deleted by any caller that saw an empty or failed pane listing (`status`, `next`, the menu, or one failed
  workspace on psmux), and the hook only runs once per session, so they never came back. `agents()` is read-only; only the daemon prunes,
  and only after a complete listing (a workspace that stays but does not answer makes the whole listing incomplete).
- `sessionEnd` of another Copilot run in the same pane (`copilot -p ...`) removed the main agent's record; it now removes only its own.

## Low
- The bar daemon blindly re-sent `status on` every 5 s, undoing a hand-set `status off`. It now compares what is set with what it owns,
  and leaves `status` alone in single-workspace mode (rows left behind by an earlier daemon are still cleaned up).
- Workspace names with `"`, `$`, backticks or `'` broke (or could inject into) the shell command in the key bindings. tmux bindings now pass
  `#{pane_id}` and the script looks the name up. `$TMUX_PANE` was tried first and does NOT work: in a `run-shell` from a key binding it
  names the server's current pane, not the pane of the client that pressed the key (found by test). Five awkward names (`it's`,
  `a"b$c\`d`, `back\slash`, `semi;colon`, `plain one`) now work through `prefix (`, `)` and the switcher. psmux still passes names:
  keep psmux workspace names to letters, digits, space, `.`, `_`, `-`. `prefix N` still puts the typed name in single quotes in a tmux
  template (a name with `'` fails to parse; `;` stays inside the quotes). tmux's `%%%` escaping and the one-occurrence rule make a safe
  version not worth the complexity.
- Restored typed lines kept words as typed (`"$M"`, `~/x`) instead of re-quoting them literally.
- Typed-line captures (they can hold secrets) live in a 0700 directory, are not written for blank lines, and are pruned after a week;
  other servers' state and old records are pruned too; the state directory is 0700.
- `reloadTmux` now sources the config only into the default tmux server, not into every `-L` server.
- Docs: README's Windows Terminal paragraph (it still said RecMono and "tmux omitted"), AGENTS.md (alacritty references), and
  `terminal-help.md` (workspace and agent keys; the `tools` command renders it on every platform).
- `scripts/install.sh` wiped the disk before building anything: it now shows what the target says it is and asks for the IP
  (`INSTALL_YES=1` skips it).
- `scripts/azure-blob-settings.py`: a failed container listing exits with the error instead of crashing in the caller.

## Left alone on purpose
- The `enableAlacritty = false` branches and `flake-modules/alacritty.nix`: gated, documented, to be deleted once every Windows machine has
  run `hm_win --setup` (retirement condition in the file header).
- `windows.nix` installs Scoop with `Invoke-RestMethod https://get.scoop.sh | Invoke-Expression`: that is Scoop's documented installer
  and it has no pinned URL.

## Testing notes
- The Nix daemon on the Mac was not running (launchd service gone, `/nix/var/nix/daemon-socket` empty) from this session, so nothing
  could be built; every changed Nix file still evaluates for `p@pb-mb`, `p@pb-x1`, `pb-x1`, `pb-t480`, `m-pc` and the Windows package,
  using a private store (`NIX_REMOTE=local?root=/private/tmp/nixroot`, which cannot run builds on macOS), and `nixpkgs-fmt` is clean.
  Restart it with `sudo launchctl bootstrap system /Library/LaunchDaemons/org.nixos.nix-daemon.plist`.
- Throwaway-server tests: restore scenarios (live pane, old server, fresh server, manual restore with `my work`, once per server, agent
  record present), record handling (hook ownership, failed listing, psmux partial listing, pruning), the bar (single-mode `status off` kept,
  hand edit put back, leftover rows cleaned), awkward workspace names through the key bindings and the switcher, typed-line restore.
