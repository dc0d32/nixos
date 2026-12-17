# 2026-12-17 — GitHub Copilot desktop app on every machine

Goal: install the agentic GitHub Copilot desktop app (`github/app`) on all
machines. It is the GUI companion to the Copilot CLI: parallel sessions in
git worktrees, pull-request and review tracking, automations.

## What the app is

- Tauri app (identifier `com.github.githubapp`), unfree prebuilt binaries,
  releases about every five days (1.8.0 on 2026-12-15).
- Linux `.deb`/`.rpm`/AppImage, macOS `.dmg`/`.zip`, Windows `.msi`/setup exe.
- winget id `GitHub.CopilotApp`. nixos-26.05 has no `github-copilot-app`;
  nixpkgs master has 1.1.32.
- Linux build links a Secret Service client (D-Bus), so sign-in needs one.

## Decisions

- **Linux and macOS: an overlay**, `overlays/github-copilot-app.nix`, the
  nixpkgs recipe moved to 1.8.0 (hashes from the release digests; the
  x64 `.deb` was also checked against a download). The app's own updater
  cannot write into the Nix store, so updates are file bumps. Retires when
  the followed nixpkgs (26.11+) packages a current version.
- **Windows: winget**, in `wingetSystem` and `wingetKeepCurrent` so
  `hm_win --setup` installs and then upgrades it. This matches the repo's
  rule that signed system apps come from winget.
- **Who gets it:** the desktop HM bundle (pb-x1, pb-t480, m-pc) and pb-mb.
  Not the WSL hosts (headless; the Windows copy serves the same repos).
  Kids' accounts use another bundle and are untouched.
- **`flake-modules/keyring.nix`** (NixOS, in the workstation bundle):
  gnome-keyring plus `security.pam.services.ly.enableGnomeKeyring`, since
  the niri sessions had no Secret Service. A fingerprint-only unlock cannot
  open the keyring; the first password login after boot does.
- **Impermanence:** `.config/com.github.githubapp` and
  `.local/share/com.github.githubapp` added to the persisted user dirs.
  The exact directories were inferred from the app identifier and not
  observed at runtime: check after the first run.

## Windows: layered Copilot settings

Copilot CLI and the app share `~/.copilot/settings.json` (JSONC) and rewrite
it themselves; herdr's installer also writes a `hooks` block into it. Copilot
has only user, repo, personal-repo and org layers, no per-machine one, so
`hm_win` runs `flake-modules/copilot-settings/copilot-settings.py`:

- `settings.json` = flake defaults (`flake.lib.copilotSettings.defaults`) +
  a machine overlay `~/.config/nixwin/copilot-settings.overlay.json` that no
  deploy overwrites.
- Before merging, anything in `settings.json` that differs from what the
  script wrote last time is folded into the overlay, so edits made in the
  app, with `/settings` or by herdr persist. On the first run, whatever
  differs from the defaults becomes the overlay.
- Objects merge key by key; lists and scalars from the overlay replace the
  default. A deleted key returns from the defaults.
- Unparseable JSON aborts without touching anything. A backup is kept on
  change (5 most recent). Comments in the file are not preserved.
- Not covered: the app's own settings under `com.github.githubapp`.
- Tested: the script's `selftest` and a run against a copy of the Mac
  `settings.json`; the Windows bundle and `hm_win` build. Not run on Windows.

## Verified

- All four HM configs and the three NixOS configs evaluate.
- `p@pb-mb` builds; the `.app` passes `codesign --verify --deep --strict`.
- The Linux x64 package builds on Andromeda with no unresolved libraries
  (libpulse and a `libonnxruntime.so.1` symlink had to be added).

## Not verified yet

- First run on Linux (Wayland/niri rendering, sign-in through the keyring).
- Windows winget install (`hm_win --setup`) and the settings merge on a real Windows profile.
- State directories on first run.

## Deploy

- NixOS hosts (keyring, impermanence dirs): `sudo nixos-rebuild switch`.
- Home-manager: `home-manager switch --flake .#'p@<host>'`.
- Windows: `hm_win --setup`.
