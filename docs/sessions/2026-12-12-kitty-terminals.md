# 2026-12-12 Terminals: tmux extended keys, kitty on Linux and macOS, Windows research

## Ask
A friend said the kitty protocols and alacritty were not being used to the full. Owner decisions: fix tmux first; replace alacritty with kitty on Linux; add kitty
on macOS and remove other terminals there; do the keyboard improvements for alacritty on Windows; then look into kitty builds for Windows. (A self-built WezTerm
pipeline had been flaky and was removed on 2026-12-04; not coming back.)

## Done
- **tmux** (`flake-modules/tmux.nix`, Linux and macOS only, not the portable block that psmux reads): `extended-keys on`, `extended-keys-format csi-u`, `extkeys` terminal
  features for `xterm*` and `alacritty*` (so `xterm-kitty` matches), plus a truecolor override for `xterm-kitty`. tmux 3.8 parsed the set (checked in a scratch server). Without
  this tmux folded Ctrl+I into Tab, Ctrl+M into Enter and dropped Ctrl+Shift/Ctrl+Enter/Shift+Enter before apps saw them.
- **kitty module** (`flake-modules/kitty.nix`, Home Manager): same font (FantasqueSansM Nerd Font Mono 12), 8 px padding, beam cursor, 100k scrollback, no decorations on Linux;
  plain PageUp/PageDown map to `scroll_page_up/down`, which kitty applies on the main screen only and passes through on the alternate screen (same as the old alacritty
  bindings); `allow_remote_control no`; macOS adds `macos_option_as_alt left`. Shell integration is `no-rc` (Home Manager sources it).
- **Linux swap**: bundles `home-desktop` and `home-kid` import `kitty` instead of `alacritty`; niri `Mod+T` spawns `kitty`; the translucency rule matches app-id `^kitty$`;
  waybar's nmtui button, fuzzel's `terminal`, the maths launcher and the guide's re-exec use kitty (kitty takes the program as plain arguments, no `-e`).
  `flake-modules/alacritty.nix` now only publishes `flake.lib.alacrittySettings` for the Windows generator (its Home Manager module is gone).
- **ssh**: inside kitty `ssh` is aliased to `kitten ssh` (zsh.nix) so remote hosts get the `xterm-kitty` terminfo entry; plain ssh elsewhere is untouched.
- **macOS**: `pb-mb` imports `kitty`. Terminal.app stays (macOS cannot remove it). Inventory of this Mac: no other terminal app or config (no iTerm, Ghostty, WezTerm,
  Alacritty, Warp, Tabby in /Applications, ~/Applications, Homebrew or the Nix profile), so there was nothing to remove.
- Checked: all five NixOS hosts, all ten Home Manager configs (including `p@pb-mb`, which also builds on this Mac) and the `windows-dotfiles` package evaluate; the
  edited files pass nixpkgs-fmt. NOT done: switching any host, and an interactive key test.

## Windows
- **Alacritty keyboard improvements: nothing to configure.** Alacritty implements the kitty keyboard protocol on every platform, and it is opt-in by the application, so there is no
  alacritty.toml setting to add. On Windows what matters is ConPTY, which sits between alacritty and the shell, and what the program inside sends (psmux has no `extended-keys`).
  I could not test this without a Windows box and did not invent bindings (a binding that always sent CSI u for Shift+Enter would print garbage in shells that do not
  expect it). Test on Windows: in the shell run `cat -v`, press Ctrl+I vs Tab and Shift+Enter; if they are identical ConPTY or the app is the limit.
- **Windows Terminal** added built-in support for the kitty keyboard protocol in 1.25 Preview (March 2026): the practical native-Windows route to those keys.
- **kitty on Windows**: upstream has no Windows build. `ecstra/win-kitty` is an unofficial native port (not WSL, ConPTY plus a Cygwin pty for MSYS2 shells; images via `kitten icat`,
  kittens, tabs and splits, ligatures, acrylic, session restore). Release 0.51.1-win.1 (2026-12-01) tracks upstream 0.51.1, the same version as nixpkgs. Risks: one maintainer, 18
  stars, created 2026-07-19, GPL-3.0, releases are NOT code-signed (SmartScreen warning), bugs go to the fork not upstream, 35 MB installer. It can be built from source with MSYS2
  (documented). Not wired into hm_win; if adopted, hm_win could deploy the same kitty.conf to `%USERPROFILE%\.config\kitty`.

## After the hosts update
`kitty` appears with the next NixOS/home-manager update (the kids' laptop too); on the Mac run `nh home switch -c 'p@pb-mb'`. Check in kitty plus tmux: `cat -v`, press Tab, Ctrl+I,
Ctrl+Enter, Shift+Enter, Ctrl+Shift+A; and `kitten icat <image>` for the graphics protocol.

## Follow-up: Windows (owner decision, 2026-12-12 17:33)
Remove alacritty on Windows and stay on Windows Terminal, looking like kitty. DIY win-kitty build was assessed (the port is +25.6k/-1.4k lines over kitty 0.51.1: ~13.5k C/h, 5.4k Go,
3.7k Python; GitHub shows the repo 17,942 commits "ahead" of upstream's v0.51.1 commit, so use the tree diff, not the history, for lineage; its CI pulls the Nerd Font from "latest" and
the MSYS2 set unpinned) and shelved.
- `windows.nix`: `enableAlacritty = false` (setup.ps1 uninstalls the Scoop copy via `scoopRetired`, the winget copy is in the retired winget list, the RDP Mesa step is skipped; the gated code
  is kept until every Windows machine has run `hm_win --setup`). No `alacritty.toml` is generated or deployed any more.
- `kitty.nix` publishes `flake.lib.kittyLook` (padding 8 and kitty's built-in palette, checked against kitty 0.51.1) and writes the colours into kitty.conf explicitly, so Linux/macOS look unchanged.
- Windows Terminal profile from the same data: scheme `kitty` (merged by name into `schemes` so a user's own schemes stay), `adjustIndistinguishableColors = never` (kitty never recolours),
  beam cursor, padding 8, 85% acrylic (what niri does to kitty), the existing Fantasque Nerd Font Mono chain at 13 (DirectWrite metrics, the same visual size as 12 elsewhere).
  Built `windows-dotfiles` on Andromeda and checked: the JSON, the jq merge against a sample settings.json (existing scheme kept, stale `kitty` scheme replaced, works with no `schemes` key,
  keybindings untouched) and that setup.ps1 no longer installs alacritty, uninstalls it, and skips the Mesa step. NOT tested on a Windows machine.
- Not copied: cursor blink off (Windows Terminal has no per-profile switch), kitty's PageUp/PageDown scroll mapping (Windows Terminal already pages the scrollback with Shift+PageUp), history is capped at 32,767 lines.
- psmux still has no `extended-keys` option, so tmux-style extended keys do not work inside psmux even though Windows Terminal 1.25 passes them.

## Follow-up: psmux and agent tooling (owner 17:50)
- Correction to what I said earlier: psmux is not limited as I claimed. 3.4.0 (2026-10-13, signed binaries) has `extended-keys` / `extended-keys-format`, 30 event hooks (`set-hook`), `display-popup` and
  `display-menu`, user `@options`, `run-shell`/`if-shell`, `allow-passthrough`, a tpm-style plugin manager (ppm, with resurrect and continuum ports), floating panes, synchronized output, and OSC 7501
  program status (`set -g program-status on`; formats `#{window_ps_state}` etc.). Real tmux still has no native Windows build (WSL, or MSYS2/Cygwin with redraw problems); Zellij 0.44 (March 2026) is native on Windows.
- Done: `psmux.conf` (windows.nix) now sets `extended-keys on` and `extended-keys-format csi-u`; new `wingetKeepCurrent = [ "marlocarlo.psmux" ]` makes setup.ps1 run `winget upgrade` for it when already
  installed (Step 1 only installed missing packages, so existing machines stayed on 3.3.8). The mouse-off workaround is kept and marked as not retested on 3.4.0 (how to retest is in the comment).
  Built `windows-dotfiles` on Andromeda and checked the psmux.conf lines and the generated upgrade loop. NOT run on Windows.
- Agent plugins researched: no existing tmux plugin covers Copilot CLI on all three platforms. `samleeney/tmux-agent-status` (294 stars, Claude Code/Codex/Devin via hooks, Copilot CLI only through "status files"),
  `gs/tmux-agent-status` (27, Claude/Codex/opencode/pi), `JanSuthacheeva/` and `jesse-merhi/` variants: all bash (tmux >= 3.0-3.2, bash >= 4.2, so Homebrew bash on macOS), Linux first, none target psmux/Windows.
  psmux's own plugins are PowerShell ports (themes, resurrect, continuum, sidebar...), none for agents.
- OSC 7501 (Program Status Protocol, spec 0.4) is the cross-tool route: emitted by Claude Code, Codex CLI, opencode 2 (Gemini CLI in progress); consumed by herdr, psmux, zellij, iTerm2 (kitty partial; tmux, Windows Terminal,
  Alacritty, WezTerm do not; Copilot CLI is not on the list). Copilot CLI hooks (`~/.copilot/hooks/*.json`: sessionStart/End, userPromptSubmitted, preToolUse/postToolUse, errorOccurred, agentStop; `bash` and `powershell`
  command keys) can emit it themselves.
- Design if built (owner said "not now" to building the tmux agent layer): one Copilot hook file with bash and PowerShell commands that (a) sets a pane `@agent_state` user option when running under tmux or psmux and (b) emits
  OSC 7501 for terminals/multiplexers that read it; status-bar markers from `#{@agent_state}` (and `#{window_ps_state}` on psmux); a popup list of agent panes; desktop notifications on stop/error. No "waiting for approval" hook exists.

- Mouse (owner, 18:03): `set -g mouse on` in psmux.conf again, matching Linux tmux. It had been off since psmux 3.3.8 forwarded mouse reports as literal keystrokes after window switches (issues #597/#604);
  3.4.0 lists mouse fixes but this is NOT retested. If `<35;col;rowM` appears at the prompt after btop and a window switch, set it back to `off` (comment in windows.nix).

- Transparency (owner, 18:07): kitty had none on macOS. `kitty.nix` now sets `background_opacity 0.85` and `background_blur 20` on macOS only, from `flake.lib.kittyLook.opacityPercent` (85), which Windows Terminal reads too
  (its generated profile is unchanged). On Linux kitty stays opaque on purpose: niri applies 85% opacity with blur to the `kitty` app-id (window-rules.nix), and setting it in kitty as well would stack the two.

- Font (owner, 18:08: kitty on the Mac was not Fantasque). Cause: `overlays/fantasque-terminal.nix` regenerates the face with FontForge, which writes `post.isFixedPitch = 0` because the filled two-cell glyphs make
  the advances unequal. macOS Core Text then does not call the font monospaced, and kitty only offers monospaced families on macOS, so `font_family FantasqueSansM Nerd Font Mono` logged "was not found, falling back to
  Menlo" (checked with `kitty +runpy` and `get_font_files`; the same file renamed with the flag set resolved). Fix: the overlay now sets `post.isFixedPitch = 1` on all eight generated TTFs (Linux/macOS names and the Windows
  "Terminal" copy) with fontTools after the FontForge step; the rebuilt files were checked. Linux and Windows are unaffected apart from the rebuilt font. Needs `nh home switch -c 'p@pb-mb'`, then restart kitty.
  Version note: the flake's nixpkgs pin (nixos-26.05) provides kitty 0.49.1 on every host, Mac included.

  Follow-up (macOS): after the switch kitty still fell back to Menlo although the files had `isFixedPitch=1`. Core Text kept its cached record of the old files: home-manager copies fonts with a 1969 mtime, so a same-path font with new contents looks unchanged. `touch`ing the four FantasqueSansM files made it re-read them (`all_fonts_map` then listed the family). Only needed once, when a font changes in place.

  Font size: 14 on every platform, one value (`kittyLook.fontSize`) read by kitty and the Windows Terminal profile (previously 12 on Linux/macOS and 13 on Windows).
