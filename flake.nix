{
  description = "dc0d32 NixOS + home-manager flake (dendritic substrate)";

  # Top-level flake-parts configuration. Every Nix file under
  # ./flake-modules/ is a top-level module of this configuration,
  # auto-imported by `vic/import-tree`.
  #
  # See docs/sessions/2026-04-30-dendritic-migration.md for the rationale.
  # The migration is complete: every feature lives in its own
  # ./flake-modules/<feature>.nix; there is no legacy ./modules/ tree.
  inputs = {
    # Pinned to the stable release channel (nixos-26.11), NOT unstable.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };

    import-tree.url = "github:vic/import-tree";

    home-manager = {
      # Track the matching home-manager release branch for the pinned
      # stable nixpkgs (release-26.11 ↔ nixos-26.11). Mismatched HM/nixpkgs
      # versions trip HM's release-compat assertion.
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # niri-flake — scrollable-tiling Wayland compositor.
    #
    # We deliberately do NOT set `inputs.nixpkgs.follows = "nixpkgs"`
    # here. niri-flake publishes prebuilt binaries to niri.cachix.org
    # keyed off ITS OWN nixpkgs pin; overriding that pin diverges every
    # closure hash from cachix and forces a local source rebuild of
    # niri (slow on weak laptops, sometimes flaky on intermittent
    # networks — observed during pb-t480 install). Letting niri keep
    # its own nixpkgs costs a slightly bigger eval-time closure but
    # gives us cache hits.
    #
    # The niri-flake NixOS module also auto-installs the cachix
    # substituter on first rebuild (see niri-flake README / opt-out via
    # `niri-flake.cache.enable = false;`). We do not opt out.
    niri.url = "github:sodiboo/niri-flake";

    # NixOS inside WSL, from upstream (the dc0d32/nixos-aarch64-wsl fork sets
    # boot.bootspec.enable, which NixOS 26.11 removed, and upstream now ships
    # aarch64-linux too). Follow main until a release-26.11 branch exists.
    # aarch64-linux rootfs for Windows on ARM; also works fine on x86_64.
    nixos-wsl = {
      url = "github:nix-community/NixOS-WSL/main";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # nixos-hardware — community-maintained hardware-specific NixOS
    # modules (kernel modules, firmware, sane defaults, quirks). Used
    # by laptop hosts to import their model-specific module
    # (e.g. lenovo-thinkpad-t480) instead of hand-rolling each fix.
    # Pinned to nixpkgs-follows-free release branch (no nixpkgs input
    # to override).
    nixos-hardware.url = "github:NixOS/nixos-hardware";

    # git-hooks.nix — declarative pre-commit hooks. We use it to wire
    # gitleaks (secret scanner) into every commit, since this repo is
    # public and a leaked plaintext API key would be immediately scraped
    # by GitHub's bot ecosystem. Wired from flake-modules/dev-shell.nix.
    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # disko — declarative disk partitioning & formatting. Drives both
    # install-time (via nixos-anywhere, which calls disko) and runtime
    # (the NixOS module reads `disko.devices` and emits
    # `config.fileSystems.*` / `swapDevices` / LUKS unlock entries
    # automatically). See flake-modules/disko.nix for the layout
    # factory and per-host bridges for the call sites.
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # impermanence — opinionated `/persist`-style state management.
    # Provides `environment.persistence."<root>"` (NixOS) with per-user
    # sub-attribute `users.<login>` for HM-style bind mounts under
    # /home/<login>. Wired by flake-modules/impermanence.nix. Standalone
    # HM (this flake's mode) cannot use the upstream HM module — it's
    # deprecated and requires home-manager-as-NixOS-module. The NixOS
    # module exposes the same per-user functionality natively.
    impermanence.url = "github:nix-community/impermanence";

    # sops-nix — encrypted secret deployment for the private homelab flake.
    # The public flake carries only the version pin and reusable module input;
    # encrypted payloads and recipient topology remain in the private repo.
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # nix-index-database — weekly-updated prebuilt nix-index database, so
    # `comma` (`, cowsay hi`) and command-not-found work out of the box
    # without each host running the slow `nix-index` to build the DB
    # locally. The HM module wraps nix-index against this DB. Wired in
    # flake-modules/zsh.nix.
    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # microvm.nix — lightweight declarative VMs. NOT used by any host in
    # THIS (public) flake; it lives here purely as the centralized version
    # pin that the private homelab flake follows (microvm.follows =
    # "pub/microvm"). The homelab's edge DMZ + redzone detonation microVMs
    # import `inputs.microvm.nixosModules.host`; centralizing the pin here
    # (like disko/impermanence/nixos-hardware) means the homelab has zero
    # independent inputs, so bumping this flake's lock — via the weekly
    # update-flake-lock workflow — carries the WHOLE fleet, incl. the
    # homelab microVMs, with no separate private-repo lock to maintain.
    # (github:astro/microvm.nix is a public project — no topology leak.)
    #
    # Retire when: the homelab stops using microvm.nix, or the private
    # flake gains its own input-update automation.
    microvm = {
      url = "github:astro/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; }
      (inputs.import-tree ./flake-modules);
}
