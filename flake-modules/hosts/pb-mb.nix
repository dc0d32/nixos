# pb-mb — MacBook Air M4 (aarch64-darwin), userland-only.
#
# Naming: `pb-mb` = "pb" (initials) + "mb" (MacBook). Sibling to the
# bare-metal Linux laptops pb-x1 / pb-t480.
#
# Unlike every other host bridge in this repo, pb-mb declares NO
# `configurations.nixos.*` — it is a *standalone home-manager* config
# only. macOS is the base OS; this flake never owns the system. That is
# the deliberate, reversible model AGENTS.md keeps HM standalone for
# ("HM runs standalone so the same user modules can apply on macOS
# later"). Concretely:
#
#   - The Nix package manager itself (the official multi-user installer)
#     owns the only system footprint: the /nix APFS volume, the _nixbld*
#     build users, the nix-daemon launchd job, and a few lines appended to
#     /etc/zshrc + /etc/bashrc. A macOS upgrade can damage that footprint;
#     `scripts/mac-restore.sh` checks and repairs it.
#   - This config writes ONLY under $HOME (~/.nix-profile,
#     ~/.config/home-manager, ~/.local/state/…, dotfile symlinks, and
#     per-user launchd agents under ~/Library/LaunchAgents). No sudo,
#     no /etc, no `defaults write`, no system launchd daemons. Removed
#     by `home-manager uninstall`.
#
# So "I don't want this anymore" is a short walk back to vanilla macOS,
# no repave. nix-darwin is intentionally NOT used — it is the layer that
# mutates /etc, launchd daemons, and `defaults`, which is exactly the
# system-level footprint this host is built to avoid.
#
# What it imports: the cross-platform `dev` bundle (shells, git, gh,
# tmux, vim, btop, direnv, the ai-cli + build-deps tooling) plus a thin
# GUI slice (vscode) and the cross-platform `fonts` module (which, on
# darwin, installs the face set into the profile and mirrors it into
# ~/Library/Fonts/HomeManager/ for Core Text). Wayland desktop, audio,
# bluetooth, power/battery, biometrics, disko/impermanence/backup are
# Linux-only and deliberately absent. Terminal: kitty (added 2026-12-12); Terminal.app
# stays because macOS cannot remove it, and no other terminal is installed.
#
# Bootstrap on the Mac (after installing Nix + enabling flakes):
#   nix run home-manager/master -- switch --flake .#'p@pb-mb'
# Thereafter:
#   home-manager switch --flake .#'p@pb-mb'
#
# Retire when: the M4 Air is decommissioned, or the experiment is
#   abandoned (delete this file + `home-manager uninstall` + uninstall
#   Nix itself on the Mac, per the Nix manual).
{ config, ... }:
let
  hostName = "pb-mb";
  # Single source of truth for the account name; everything below
  # derives from it (config name, home.username, home.homeDirectory).
  # Kept as a literal (not env-derived) on purpose: standalone HM needs
  # these at eval time, and reading $USER/$HOME would force `--impure`
  # on every switch — a forget-the-flag landmine. This is the same
  # convention the Linux host bridges (pb-x1, m-pc, wsl) use.
  user = "p";
  system = "aarch64-darwin";
  stateVersion = "25.11";

  # HM pkgs instance via the shared factory in ../mk-pkgs.nix (overlays
  # + allowUnfree + allowAliases=false), resolved for aarch64-darwin.
  hmPkgs = config.flake.lib.mkPkgs system;

  # Shared by the two names below.
  hmConfig = {
    pkgs = hmPkgs;
    module = {
      imports = config.flake.lib.bundles.homeManager.dev ++ [
        # Thin GUI slice. vscode is a cross-platform HM module; the rest
        # of the desktop bundle (niri/waybar/mako/lockscreen/etc.) is
        # Wayland-only and excluded. kitty is the terminal here too.
        config.flake.modules.homeManager.vscode
        config.flake.modules.homeManager.kitty
        # Fonts: on darwin this installs the face set + mirrors it into
        # ~/Library/Fonts/HomeManager/. See flake-modules/fonts.nix.
        config.flake.modules.homeManager.fonts
        config.flake.modules.homeManager.lan-nix-cache
        # Agentic GitHub Copilot desktop app (.dmg from overlays/github-copilot-app.nix).
        config.flake.modules.homeManager.github-copilot-app
      ];

      # HM manages itself.
      programs.home-manager.enable = true;

      # EDITOR/VISUAL default to "vim" via flake-modules/vim.nix.

      home.username = user;
      # macOS homes live under /Users, not /home.
      home.homeDirectory = "/Users/${user}";
      home.stateVersion = stateVersion;
    };
  };

in
{
  # Note: this host sets NO top-level (flake-parts level) options. It
  # deliberately does NOT redeclare `git`/`locale` — those are
  # flake-parts singletons already set to this same author's identity by
  # the Linux host bridges, and redeclaring them with a different value
  # would conflict (same value would be redundant). pb-mb inherits them.

  configurations.homeManager = {
    "${user}@${hostName}" = hmConfig;
    # `nh home switch` guesses `<user>@<hostname>` and then plain `<user>`. macOS renames
    # a Mac's hostname (pb-mb -> pb-mb-2, -3 ...) when Bonjour sees a name clash, which
    # silently breaks the first guess, so the bare user name is published too. Only this
    # Mac config uses it (the NixOS auto-upgrade matches `@<host>` suffixes, so it ignores it).
    "${user}" = hmConfig;
  };
}
