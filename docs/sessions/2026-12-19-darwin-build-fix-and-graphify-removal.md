# 2026-12-19 — Mac compiled Python tools for 45 minutes; graphify removed

## What happened
After the 26.11 merge, `nh home switch` on the Mac (pb-mb) compiled for 45 minutes before it was killed. Cause: the
`overlays/thrift-darwin.nix` overlay (added to dodge a Catch/libcxx test failure under Apple SDK 26) changes `thrift`, which
rebuilds everything above it: arrow-cpp -> pyarrow -> dask -> tqdm -> afdko -> nototools -> noto-fonts-color-emoji (and
visidata). Python itself and the plain packages are cached for aarch64-darwin on cache.nixos.org at this nixpkgs rev;
only our modified thrift chain was not.

## Fix
- Checked that plain nixpkgs `thrift`, `arrow-cpp`, `pyarrow`, `afdko`, `nototools`, `noto-fonts-color-emoji` and `visidata`
  are all substitutable for aarch64-darwin at the pinned rev (the overlay's retirement condition), then deleted the overlay and
  its `overlays/default.nix` entry. `nix build --dry-run` for p@pb-mb: 29 derivations to build, all config glue or downloads;
  arrow/pyarrow/thrift/visidata/emoji font now come from the cache (47 MiB).
- `scripts/check-builds.sh` (new): runs `--dry-run` for a home-manager or NixOS configuration and flags derivations that look
  like compiles (python, arrow, llvm, gcc, kernel, browser engines). Exit 1 if any. Documented in AGENTS.md and CLAUDE.md as a
  step before pushing lock bumps, overlays or overrides.
- WSL checked from Andromeda (LAN cache + cache.nixos.org): p@wsl needs nothing built; p@wsl-arm lists 18 derivations, but
  they are wrappers (`nodejs-22.24.0` is a symlink join over the cached `nodejs-slim`, copilot-cli is a fetchurl plus wrapper).
  No heavy build found there. If WSL was compiling something, it was before Andromeda's cache warmer had caught up with the
  merged `main` (it polls every 15 minutes); tell me which package it was.

## graphify removed
Deleted `scripts/graphify-nix`, `scripts/graphify-nix-test`, `docs/graphify-nix-handoff.md`, the `graphify-out/` ignores (root
and homelab `.gitignore`) and `graphifyy` from `flake.lib.aiUvTools`. New `flake.lib.aiUvToolsRetired = [ "graphifyy" ]`: the
home-manager activation (Linux/Mac) and `setup.ps1` (Windows) uninstall it where it is still installed; delete that entry once every
machine has switched once. Uninstalled by hand on this Mac. Past session notes mentioning graphify are left as history.

## Work WSL machines: no LAN cache, no PyPI (owner, 2026-12-19)
The wsl / wsl-arm hosts also run at work, where `nix-cache.lan` and public PyPI/pythonhosted are unreachable. With only
cache.nixos.org (dry-run against an empty store from Andromeda) a `p@wsl` switch needs NO compile of anything large. What it still
needs from the network: github.com (fetchFromGitHub / release downloads: mermaid-ascii source, herdr binary, the copilot-cli tarball,
the nix-index database), proxy.golang.org (the mermaid-ascii Go module download plus a roughly one-minute Go build), and, on the NixOS
side, crates.io (NixOS-WSL's own `nixos-wsl-utils` Rust build). `nodejs-22/24` and `python3-3.14.10-env` listed as "to build" are
symlink wrappers over cached packages.
- Done (owner: "avoid building it, prebuilt bins unless there is a real reason"): `graphrag` is removed as well (uninstalled via
  `flake.lib.aiUvToolsRetired`, now `[ graphifyy graphrag ]`), so no Linux/Mac switch installs from PyPI any more and the
  PyPI probe I had added there was dead code and went with it. The Windows uv step keeps its PyPI probe (it still installs visidata).
- Done: `overlays/mermaid-ascii.nix` now packages the upstream release binary (1.4.0, static Go binary on Linux, ad-hoc signed
  on Darwin; x86_64 and aarch64 for both) instead of `buildGoModule`; the Windows bundle unpacks the release `.exe` instead of
  cross-compiling. No Go toolchain, no proxy.golang.org, no compile anywhere. Pinned at 1.4.0 on purpose (md-view's dialect
  normalisation was written against it; latest is 1.6.2). Verified: the Mac config now has 0 derivations to build, the binary runs on
  the Mac, the Windows exe is a 13.8 MB PE32+ file, `p@wsl` and the Windows bundle build on Andromeda.
- Policy added to AGENTS.md and CLAUDE.md: prefer upstream prebuilt release binaries; build from source only for a patch, a
  fast-tracked fix or a feature missing from the release, stated in the overlay header. Audit of our other overlays: herdr and the
  Copilot app are already binaries; evdi (kernel-compat patch), displaylink (a fetchurl swap), fantasque-terminal (our glyph patching)
  have real reasons; the homelab's Caddy-with-plugins needs a build by nature.
