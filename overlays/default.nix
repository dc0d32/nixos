# Flake-wide overlays. Each overlay lives in its own file and MUST include:
#   1. A comment explaining *why* the override exists.
#   2. A retirement condition — the trigger that says it's safe to delete.
# Without (2), overlays accumulate forever and nobody remembers which are
# still needed. When nixpkgs catches up, delete the file and remove its
# entry from the list below.
#
# Consumed by:
#   - flake-modules/nix-settings.nix (sets `nixpkgs.overlays` system-wide).
#   - flake-modules/mk-pkgs.nix (the shared HM-side `pkgs` factory each
#     host bridge calls via `config.flake.lib.mkPkgs`).
{ inputs }:
[
  # EVDI 1.15.0: Linux 7.2 DRM API compatibility, pending the nixpkgs bump.
  # Retire when nixpkgs packages EVDI >= 1.15.0. See the file header.
  (import ./evdi.nix)

  # DisplayLink userspace driver: swap nixpkgs' `requireFile` source for a
  # `fetchurl`, so DisplayLink docks work on unattended installs/upgrades.
  # Retire when nixpkgs drops requireFile, or no host imports
  # flake.modules.nixos.displaylink. See the file header.
  (import ./displaylink.nix)

  # mermaid-ascii: not in nixpkgs, and the packaged alternative
  # (mermaid-cli) is a 2.1 GiB Chromium closure that only emits images
  # alacritty can't display. Used by md-view to render ```mermaid blocks.
  # Retire when nixpkgs packages it. See the file header.
  (import ./mermaid-ascii.nix)

  # Fantasque with terminal-safe Braille, triangle, and clock glyphs.
  # Retire when upstream carries equivalent glyph coverage and metrics.
  # See the file header.
  (import ./fantasque-terminal.nix)

  # Thrift: drop its test build on Darwin, where the vendored Catch tests no
  # longer compile under the Apple SDK 26 libcxx (breaks arrow-cpp/pyarrow/
  # visidata). Retire when nixpkgs' thrift builds on aarch64-darwin without
  # it. See the file header.
  (import ./thrift-darwin.nix)

  # herdr: agent-aware terminal multiplexer, packaged from the official
  # static release binaries (upstream builds need Rust 1.96.1 + Zig 0.16).
  # Retire when nixpkgs packages it. See the file header.
  (import ./herdr.nix)

  # github-copilot-app: the GitHub Copilot desktop app, absent from
  # nixos-26.05 and months stale on nixpkgs master. Prebuilt unfree binary.
  # Retire when the followed nixpkgs packages a current version. See the
  # file header.
  (import ./github-copilot-app.nix)
]
