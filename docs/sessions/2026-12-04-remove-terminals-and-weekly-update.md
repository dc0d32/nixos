# Removing WezTerm, Ghostty and Tabby; a plain weekly flake update (2026-12-04)

The owner uses Alacritty only ("we don't use it" about WezTerm, then Ghostty, then Tabby).

## Removed
- WezTerm: the source-built package overlays (`overlays/wezterm*.nix`), the `wezterm-src` flake input, its lock node, the Windows
  installer/config/manifest (`wezterm-install.ps1` and the bundle step in `windows.nix`), the Copilot paste-marker function in the
  PowerShell profile, the release pipeline (`scripts/wezterm_pipeline.py`, `wezterm-request.py`, `promote-wezterm.py`,
  `wezterm-bootstrap.txt`), its tests (`tests/test_wezterm_*.py`), the `promote-wezterm` workflow and `.github/wezterm-request.json`.
- Ghostty and Tabby: the whole `flake-modules/terminals.nix` module (also dropped from the `kid` and `desktop` bundles and from the
  `pb-mb` host), and the Windows Tabby config deploy and winget install.
- Not touched: the external `dc0d32/wezterm-builds` repository, and the older session notes (past notes are not edited).

## Windows leftovers
Nothing is uninstalled by merely deploying. `hm_win` now removes `%LOCALAPPDATA%\nixwin\wezterm` and the WezTerm and Tabby Start-menu
shortcuts when they are ours; `hm_win --setup` uninstalls Tabby through `wingetRetired`. Tabby's user-data folder `%APPDATA%\tabby` is
left in place on purpose (delete by hand).

## Weekly flake update replaced
`.github/workflows/update-flake-lock.yml` used to be a hardened WezTerm release pipeline. It is now a plain job: every Saturday
`nix flake update`, `./scripts/sync-maths-lock.sh` (the kids' maths flake onto the same nixpkgs), `nix flake check` on that exact tree,
and only then one pull request (force-pushed branch `automation/update-flake-lock`). Nothing is merged automatically. The check job
and the nix-installer actions keep their pinned SHAs. Not yet exercised on GitHub: trigger it once with `workflow_dispatch`.
`maths/flake.lock` was also moved onto the fleet nixpkgs `5b31ff9` by hand.

## Verified
`nix flake check --no-build` passes on Andromeda (x86_64-linux; aarch64-linux is skipped by the check), the `windows-dotfiles` bundle
builds, the `p@wsl` home-manager generation builds (hm_win goes through shellcheck), and the `p@pb-mb` (macOS) and `p@pb-x1`
generations evaluate. The Mac cannot evaluate Linux NixOS hosts itself (they need a Linux builder), so run the full check on Andromeda.
