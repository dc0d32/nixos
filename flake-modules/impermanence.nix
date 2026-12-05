# impermanence — wipe the root subvol back to an empty snapshot on
# every boot. Anything that should survive a reboot lives under
# `/persist` and is bind-mounted back into its original location by
# the upstream impermanence module. The list covers BOTH system state
# (under /var, /etc, /root) AND per-user state (under each normal
# user's home — browsers, bitwarden, gnupg, kicad, freecad, etc.).
# Everything else is ephemeral — Nix-managed config in /etc, /var
# ephemera, and whatever the user accidentally drops in $HOME between
# boots gets vaporised.
#
# Why a single NixOS-side module rather than NixOS-side + HM-side:
#   The upstream impermanence HM module is deprecated for standalone
#   HM use (it requires home-manager to be wired into NixOS as a
#   module, which we deliberately do not do — see CLAUDE.md). The
#   NixOS module exposes `environment.persistence."<x>".users.<login>`
#   which gives us exactly the same per-user bind-mount machinery
#   without that coupling. So all of impermanence — system + user —
#   lives in this one file.
#
# Why a fresh install loses its mind without this:
#   On a long-lived NixOS host, /var and $HOME accumulate state that
#   nothing in the flake describes (browser profiles, ad-hoc dotfiles,
#   FreeCAD prefs, machine-id, NetworkManager keyrings, …). After
#   six months you can't tell what's "real config" vs "I once ran
#   command X and it left a turd". Reinstalling such a host means
#   re-deriving that pile by hand — exactly the toil this whole
#   exercise exists to eliminate.
#
#   With impermanence, every irreducible piece of state is explicitly
#   listed below. The next time we reinstall, the new install
#   boots into a blank root, and the backup-restore wrapper from
#   flake-modules/backup.nix puts /persist back exactly as it was —
#   which the impermanence bind-mounts then re-expose at /var/...,
#   /home/<user>/..., etc. Anything NOT on the persistence list is,
#   by definition, "stuff we didn't care enough about to declare" and
#   is gone.
#
# Mechanics (btrfs root-rollback in initrd):
#   At install time, the disko script creates an empty RO snapshot of
#   the freshly-created `root` subvol named `root-blank` at the btrfs
#   top level. On every boot, before the rootfs mount, an initrd
#   systemd service mounts the top-level (subvolid=5) at /btrfs_tmp,
#   archives the live `root` subvol under .../old_roots/<timestamp>/,
#   then restores a fresh writable copy of `root` from the
#   `root-blank` RO snapshot. The kernel then mounts subvol=root at /
#   as usual. /persist + /nix + /home (separate subvols) survive
#   untouched because nothing deletes them.
#
# Why btrfs subvol rollback (not tmpfs root):
#   - tmpfs root caps available memory and forces every store path
#     resolution onto RAM during boot.
#   - subvol rollback keeps the btrfs layout disko already manages —
#     no new filesystem in the mount table.
#   - "Wipe the world on reboot" is the same posture either way; only
#     the storage mechanism differs.
#
# Cross-module signal:
#   options.impermanence.enable (declared INSIDE the NixOS module,
#   so it's per-NixOS-config rather than a flake-parts singleton) is
#   set to true by this module's own config block. Other NixOS modules
#   that care about impermanence (e.g. flake-modules/backup.nix to
#   decide whether to include /persist as a backup source) declare the
#   SAME option (with the same default = false). NixOS module merge
#   makes it true wherever this module is imported, false elsewhere.
#
# Pattern A: importing IS enabling. Hosts that want impermanence add
#   config.flake.modules.nixos.impermanence
# to their bridge `imports = [ … ]`. The disko factory creates the
# `root-blank` snapshot AND the `persist` subvol unconditionally
# (both are tiny and harmless on hosts that don't currently use
# impermanence), so importing this module on an already-disko-installed
# host just works after a `sudo nixos-rebuild boot && reboot`.
#
# Retire when:
#   - Every host in this repo runs impermanence (the option gate
#     becomes redundant), AND
#   - NixOS upstream ships a first-class root-rollback option that
#     supersedes the hand-rolled initrd script below.
{ inputs, ... }:
{
  flake.modules.nixos.impermanence = { lib, config, pkgs, ... }:
    let
      cfg = config.impermanence;
      # Per-user dotfile/dir persistence targets a user's home, so it only
      # makes sense for real login users (home under /home). Service accounts
      # that happen to be isNormalUser for a fixed uid — e.g. the `nas`
      # NFS/Samba account with home=/var/empty and a nologin shell — must be
      # excluded: /var/empty is read-only, so bind-mounting .zsh_history there
      # fails and aborts the whole activation (switch exits non-zero).
      normalUsers = lib.filterAttrs
        (_: u: u.isNormalUser && lib.hasPrefix "/home/" u.home)
        config.users.users;

      # User/group database files that carry mutable runtime state
      # (passwords, group membership, subordinate-id ranges). These are
      # persisted by COPY (not bind mount) — see the restore/save wiring
      # in the config block and the NOTE in the persistence file list.
      authFiles = [ "passwd" "shadow" "group" "gshadow" "subuid" "subgid" ];
      persistEtc = "${cfg.persistRoot}/etc";
      saveAuthScript = pkgs.writeShellScript "persist-auth-save" ''
        set -eu
        ${pkgs.coreutils}/bin/install -d -m 0755 ${persistEtc}
        for f in ${lib.concatStringsSep " " authFiles}; do
          if [ -e /etc/$f ]; then
            ${pkgs.coreutils}/bin/cp -a --remove-destination /etc/$f ${persistEtc}/$f
          fi
        done
      '';
    in
    {
      imports = [ inputs.impermanence.nixosModules.impermanence ];

      options.impermanence = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Cross-module signal: true on hosts that import
            flake.modules.nixos.impermanence, false elsewhere. Read by
            flake.modules.nixos.backup to decide whether /persist is
            one of the backup sources. Don't set this manually — import
            this module to enable impermanence; the module sets the
            signal itself.
          '';
        };

        persistRoot = lib.mkOption {
          type = lib.types.str;
          default = "/persist";
          description = ''
            Mountpoint of the persistent subvol/dataset. Defaults to
            /persist; only override if a host needs to relocate it
            (very rarely useful — the path is referenced by
            environment.persistence."<x>" and by the backup module
            with the same default).
          '';
        };

        backend = lib.mkOption {
          type = lib.types.enum [ "btrfs" "zfs" ];
          default = "btrfs";
          description = ''
            Root-rollback backend. "btrfs" (default) rolls the btrfs
            `root` subvol back to the `root-blank` snapshot the
            bare-metal disko factory made. "zfs" runs
            `zfs rollback -r <zfsRootDataset>@blank` in initrd — used by
            the homelab nodes on the zfs-bare-metal layout. Must match
            the disko factory the host installed with.
          '';
        };

        zfsRootDataset = lib.mkOption {
          type = lib.types.str;
          default = "rpool/root";
          description = ''
            The ZFS root dataset to roll back (only used when
            backend = "zfs"). The `@blank` snapshot on it is created by
            the zfs-bare-metal disko factory at install time.
          '';
        };

        userDirectories = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          description = ''
            Directories inside every normal user's home that are
            bind-mounted from <persistRoot>/home/<login>/. Anything
            listed here survives root rollback; anything NOT listed
            (and not Nix-managed via HM) is gone after reboot.

            Curated for the desktop persona this flake targets: shell
            history, browsers, gnupg/ssh, bitwarden, freecad/kicad,
            gh cli, the operator's working trees (~/nixos, ~/src,
            ~/Documents, ~/Downloads, ~/Pictures). Per-host extras
            extend in the host bridge:
              environment.persistence."/persist".users.<login>.directories
                = [ "extra/dir" ];

            Why NixOS-side rather than HM-side: the HM impermanence
            module is deprecated for standalone HM and requires the
            HM-NixOS-module integration we deliberately avoid (see
            CLAUDE.md "Do not wire home-manager into NixOS as a
            module"). The NixOS impermanence module exposes the same
            functionality via `environment.persistence.<x>.users.<login>`
            without that coupling.
          '';
          default = [
            ".local/share/zsh"
            ".local/share/atuin"
            ".local/state/nix"
            ".local/state/home-manager"
            ".local/state/agent-status"
            ".copilot"
            ".ssh"
            ".gnupg"
            ".mozilla"
            ".config/google-chrome"
            ".config/chromium"
            ".config/BraveSoftware"
            ".config/Bitwarden CLI"
            ".config/FreeCAD"
            ".local/share/FreeCAD"
            ".config/kicad"
            ".local/share/kicad"
            ".config/gh"
            "nixos"
            "src"
            "code"
            "Documents"
            "Downloads"
            "Pictures"
            ".local/share/Trash"
            ".config/systemd"
            ".local/share/systemd"
            # cliphist clipboard history DB. flake.modules.homeManager
            # .desktop-shell installs cliphist + a pair of systemd-user
            # watchers; without this entry the history is wiped every
            # boot and Mod+Shift+C lands on an empty fuzzel picker.
            ".local/share/cliphist"
            # direnv allow-list + cached envs. flake.modules.homeManager
            # .direnv enables direnv with nix-direnv; without this entry
            # every `cd` into a project re-prompts `direnv allow` and
            # re-evaluates the flake env from scratch.
            ".local/share/direnv"
            # gnome-keyring / libsecret store. Many GUI apps (browsers,
            # bitwarden CLI, gh, vscode, JetBrains, signal, slack)
            # default to libsecret for credential storage. Listing
            # speculatively is harmless on hosts that don't install
            # those apps.
            ".local/share/keyrings"
            # GitHub Copilot desktop app (Tauri identifier
            # com.github.githubapp): settings, window state, local sessions.
            ".config/com.github.githubapp"
            ".local/share/com.github.githubapp"
            # dconf — GTK app prefs (file manager state, gtk dark mode,
            # cursor blink, per-app remembered window sizes). Browsers
            # and GTK apps key off this; losing it resets a long tail
            # of small UX state on every boot.
            ".config/dconf"
            # DuckDB extension cache. flake.modules.homeManager.zsh ships
            # duckdb + a ~/.duckdbrc that auto-installs known extensions
            # (so `duckdb -ui` works). Downloaded extensions land here;
            # without this entry every boot re-downloads `ui`/`httpfs`/…
            # on first use and breaks DuckDB entirely when offline.
            ".duckdb"
            # uv-installed tools (flake.modules.homeManager.ai-cli installs
            # graphrag/graphifyy via `uv tool install`). `.local/share/uv`
            # holds the per-tool venvs + uv's managed Python; `.local/bin`
            # holds the launcher scripts. BOTH must persist — if only the
            # venvs survive, the ai-cli install-if-missing check sees the
            # tool as present and never recreates the wiped ~/.local/bin
            # launcher, so the command vanishes after a boot.
            ".local/share/uv"
            ".local/bin"
          ];
        };

        userFiles = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          description = ''
            Files (rather than whole dirs) bind-mounted per user.
            Use sparingly — bind-mounting individual files is
            fragile; the impermanence module falls back to symlinks.
          '';
          default = [
            ".zsh_history"
            # Display layout saved by `display-save` (wdisplays →
            # Mod+Shift+D). Persisted as a FILE, not by adding
            # ".config/niri" to userDirectories: home-manager owns
            # ~/.config/niri/config.kdl as a read-only store symlink and
            # rewrites it on every generation, so bind-mounting the whole
            # directory would fight HM for it. Only the mutable sibling
            # needs to survive the boot-time wipe.
            #
            # Without this, a kid on pb-t480 rearranges their monitors,
            # saves, and silently loses the layout at next boot — the
            # exact papercut flake-modules/displays.nix exists to fix.
            ".config/niri/outputs.local.kdl"
          ];
        };

        userFilesAppendOnly = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          description = ''
            Subset of `userFiles` whose contents are append-style
            line-oriented text (shell history and the like), and which
            can therefore be safely de-shadowed by merging the shadowing
            copy into the persisted one as a line-union.

            Files NOT listed here are treated as structured documents: a
            shadowing copy is moved aside to `<name>.shadow-<timestamp>`
            instead of being merged, because concatenating two of them
            produces a syntactically invalid file rather than a longer
            one. For `outputs.local.kdl` a line-union would emit
            duplicate `output` blocks, which niri rejects — taking the
            user's whole desktop config down over a saved monitor
            layout.
          '';
          default = [
            ".zsh_history"
          ];
        };
      };

      config = {
        # Publish the signal. Importing IS enabling.
        impermanence.enable = lib.mkDefault true;

        # ── root-rollback in initrd (btrfs subvol OR zfs dataset) ──
        # systemd-stage-1 initrd: required for the rollback service to
        # fire before sysroot mount. NixOS 26.11 removed the scripted
        # initrd, so `boot.initrd.systemd.enable` no longer exists and the
        # systemd initrd is always in use.

        # The rollback tool in initrd: btrfs-progs (btrfs) or zfs (zfs).
        boot.initrd.systemd.initrdBin =
          if cfg.backend == "zfs" then [ pkgs.zfs ] else [ pkgs.btrfs-progs ];

        boot.initrd.systemd.services.rollback =
          if cfg.backend == "zfs" then
            let
              pool = builtins.head (lib.splitString "/" cfg.zfsRootDataset);
            in
            {
              description = "Rollback ZFS root dataset ${cfg.zfsRootDataset} to @blank";
              wantedBy = [ "initrd.target" ];
              # After the root pool is imported, before / is mounted.
              after = [ "zfs-import-${pool}.service" ];
              before = [ "sysroot.mount" ];
              path = [ pkgs.zfs ];
              unitConfig.DefaultDependencies = "no";
              serviceConfig.Type = "oneshot";
              # `zfs rollback -r` discards any snapshots of the root
              # dataset newer than @blank (there are none — only /persist
              # + the data pool are snapshotted). No old_roots archive on
              # zfs: recovery of forgotten state relies on /persist +
              # sanoid snapshots of the persist/data datasets.
              script = ''
                zfs rollback -r ${cfg.zfsRootDataset}@blank
              '';
            }
          else
            {
              description = "Rollback btrfs root subvol to root-blank";
              wantedBy = [ "initrd.target" ];
              # Must finish BEFORE sysroot is mounted from subvol=root.
              # systemd-initrd uses sysroot.mount for that. We don't list
              # the device unit explicitly because the unit name encodes
              # systemd-escape-mangled partlabels which vary by host /
              # encryption / disk; sysroot.mount has its own dependency
              # graph on the right device and we just need to fire before
              # it, regardless of how it gets unblocked.
              before = [ "sysroot.mount" ];
              unitConfig.DefaultDependencies = "no";
              serviceConfig.Type = "oneshot";
              script = ''
                set -euo pipefail
                mkdir -p /btrfs_tmp

                # Mount the btrfs top-level (subvolid=5) so we can see +
                # edit the subvol tree. Try the LUKS-opened mapper first
                # (encrypted hosts), then the partlabel (plaintext hosts).
                # Whichever exists is what disko produced.
                if [ -b /dev/mapper/cryptroot ]; then
                  mount -t btrfs -o subvol=/ /dev/mapper/cryptroot /btrfs_tmp
                else
                  mount -t btrfs -o subvol=/ \
                    /dev/disk/by-partlabel/disk-main-nixos /btrfs_tmp
                fi

                # Archive whatever is currently in `root` under
                # /btrfs_tmp/old_roots/<timestamp>/ so a wedged debugging
                # session has a chance to recover anything the operator
                # forgot to declare in environment.persistence. Cleaned up
                # below if it's older than 30 days.
                if [ -e /btrfs_tmp/root ]; then
                  mkdir -p /btrfs_tmp/old_roots
                  timestamp=$(date --date="@$(stat -c %Y /btrfs_tmp/root)" "+%Y-%m-%dT%H:%M:%S" 2>/dev/null || echo unknown)
                  mv /btrfs_tmp/root "/btrfs_tmp/old_roots/$timestamp" || \
                    btrfs subvolume delete /btrfs_tmp/root || true
                fi

                # Prune old archives (>30 days) so the disk doesn't fill
                # up with forgotten rollbacks. -mtime tolerates clock skew
                # on a host that hasn't synced NTP yet (first boot).
                if [ -d /btrfs_tmp/old_roots ]; then
                  for old in $(find /btrfs_tmp/old_roots/ -maxdepth 1 -mindepth 1 -mtime +30 2>/dev/null); do
                    btrfs subvolume delete "$old" || true
                  done
                fi

                # Restore a fresh writable copy of `root` from the RO
                # `root-blank` snapshot the disko factory created at
                # install time. If root-blank is missing (host is not yet
                # migrated to a disko factory that creates it), abort
                # cleanly and let the existing root mount through — the
                # operator can run the migration script and try again.
                if [ ! -e /btrfs_tmp/root-blank ]; then
                  echo "rollback: /btrfs_tmp/root-blank missing; restoring archived root in place" >&2
                  if [ -d /btrfs_tmp/old_roots ]; then
                    last=$(ls -1t /btrfs_tmp/old_roots | head -1 || true)
                    if [ -n "$last" ]; then
                      btrfs subvolume snapshot \
                        "/btrfs_tmp/old_roots/$last" /btrfs_tmp/root
                    fi
                  fi
                else
                  btrfs subvolume snapshot /btrfs_tmp/root-blank /btrfs_tmp/root
                fi

                umount /btrfs_tmp
              '';
            };

        # ── /persist must be mounted before /var (and most of /) is
        # accessed by impermanence's bind-mount machinery ───────────
        # Disko declares the `persist` subvol at mountpoint
        # persistRoot. Mark it neededForBoot so it's mounted in
        # initrd, before systemd-tmpfiles or any service that
        # touches the directories impermanence binds back.
        #
        # Set unconditionally — checking `config.fileSystems` here
        # creates infinite recursion (this block IS a definition of
        # config.fileSystems). If the host's disko layout doesn't
        # actually produce /persist, the assertion below + NixOS'
        # own fileSystems validator catches it.
        #
        # /home is also needed early: impermanence assertion requires
        # every filesystem hosting a persistence target to be
        # neededForBoot, and `users.<login>` targets land under /home.
        fileSystems.${cfg.persistRoot}.neededForBoot = lib.mkDefault true;
        fileSystems."/home".neededForBoot = lib.mkDefault true;

        # ── Default persistence list ───────────────────────────────
        # Anything irreducible at the SYSTEM level. Hosts can extend
        # this list in their bridge with
        #   environment.persistence."/persist".directories = [ … ];
        # or
        #   environment.persistence."/persist".files = [ … ];
        # but the defaults below cover the common 90%.
        environment.persistence.${cfg.persistRoot} = {
          hideMounts = true;
          directories = [
            # System logs — survives reboots so journalctl history is
            # useful across crashes.
            "/var/log"
            # Bluetooth pairings (PINs, link keys, profile DBs).
            "/var/lib/bluetooth"
            # systemd state (resolved cache, timesync drift, rfkill,
            # random seed).
            "/var/lib/systemd"
            # NixOS internal state — `nixos-rebuild` writes here.
            "/var/lib/nixos"
            # auto-update bookkeeping: the `last-success` stamp that
            # drives the ">24h since a good run, go anyway" fallback in
            # flake-modules/auto-update.nix. Not persisting it would
            # make every boot look like "never updated" and fire an
            # unwanted rebuild the moment the machine comes up.
            "/var/lib/auto-update"
            # NetworkManager: declared connections + system-connection
            # secrets. Losing this means re-pairing every WiFi network.
            "/etc/NetworkManager/system-connections"
            # NetworkManager runtime state — DHCP leases, last-known
            # state, connection timestamps. Without this, every boot
            # NM treats every known network as never-seen-before,
            # which delays reconnect and re-runs DHCP from scratch.
            "/var/lib/NetworkManager"
            # AccountsService — user metadata consumed by ly + future
            # greeters (avatar paths, last-session). Cheap to list.
            "/var/lib/AccountsService"
            # fwupd firmware DB cache. flake.modules.nixos.power
            # enables fwupd; without this, every boot re-downloads
            # the LVFS catalog before the first `fwupdmgr` call.
            "/var/lib/fwupd"
            # UPower — battery history (informational; tiny).
            "/var/lib/upower"
            # fprintd / iwd state if the host has biometrics or iwd.
            # Listing speculatively is harmless — impermanence creates
            # them empty as needed.
            "/var/lib/fprint"
            "/var/lib/iwd"
            # timekpr — per-user screen-time accounting (work/<user>.time
            # holds TIME_SPENT_DAY/WEEK/MONTH) and the runtime-editable
            # per-user policy under config/. MUST persist: without it a
            # kid reboots and the day's consumed time resets to zero,
            # which defeats the whole point of the enforcement. Owned by
            # flake.modules.nixos.timekpr; listed here (like /etc/restic
            # below) so importing only impermanence still survives
            # timekpr's eventual addition.
            "/var/lib/timekpr"
            # libvirt / docker / colord — cheap to list speculatively.
            "/var/lib/docker"
            "/var/lib/libvirt"
            "/var/lib/colord"
            # NOTE: power-profiles-daemon's state dir
            # (/var/lib/power-profiles-daemon) is deliberately NOT persisted.
            # PPD re-applies its persisted active profile on every restart
            # with no auto-restore, so a stale `power-saver` could otherwise
            # stick across reboots and cap the CPU at min frequency. Letting
            # it evaporate to the balanced default each boot — with
            # flake-modules/power-profile-auto.nix re-asserting the correct
            # profile from the battery%/AC matrix within seconds — means the
            # latch can never stick.
            # tpm2-tss "owner" persistent objects index (TPM2 LUKS
            # unlock + future signing keys).
            "/var/lib/tpm2-tss"
            # sudo lecture cache — without this, sudo re-displays its
            # first-use lecture on every boot.
            "/var/db/sudo/lectured"
            # root's home (for whatever a recovery sudo session leaves
            # behind — bash history, ad-hoc ssh keys).
            "/root"
            # Backup credentials. Owned by flake.modules.nixos.backup;
            # listed here so importing only impermanence (without
            # backup) still survives the backup module's eventual
            # addition without an extra persist entry.
            "/etc/restic"
            "/etc/ssh-restic"
          ];
          files = [
            # machine-id: many services key host identity off this.
            # Losing it churns systemd journals + breaks systemd-id128.
            "/etc/machine-id"
            # RTC drift calibration written by hwclock --adjust. Tiny
            # text file; losing it means the kernel re-learns RTC
            # drift on every boot from scratch, which is harmless but
            # wastes the calibration the previous boot did for us.
            "/etc/adjtime"
            # SSH host keys: changing these on every boot is a recipe
            # for SSH client warnings and Tailscale-style identity
            # churn. Pin them.
            "/etc/ssh/ssh_host_ed25519_key"
            "/etc/ssh/ssh_host_ed25519_key.pub"
            "/etc/ssh/ssh_host_rsa_key"
            "/etc/ssh/ssh_host_rsa_key.pub"
            # NOTE: /etc/{passwd,shadow,group,gshadow,subuid,subgid} are
            # NOT in this bind-mount list. update-users-groups.pl rewrites
            # them via atomic write+rename on EVERY activation, and
            # rename() over a bind mountpoint fails with EBUSY — so
            # bind-mounting them breaks every `nixos-rebuild switch`.
            # They DO carry mutable state (passwords, group membership),
            # so rather than bind-mount we persist them by COPY: restored
            # from /persist before the `users` snippet on a wiped boot,
            # and saved back on change + at shutdown. See the restore/save
            # wiring just below the persistence block.
          ];

          # Per-user persistence — impermanence's NixOS module supports
          # users.<login>.{directories,files} natively. Paths are
          # automatically prefixed with the user's home dir. Storage
          # ends up under <persistRoot>/home/<login>/<path>.
          users = lib.mapAttrs
            (_: _: {
              directories = cfg.userDirectories;
              files = cfg.userFiles;
            })
            normalUsers;
        };

        # Native, persistent passwords under impermanence.
        #
        # mutableUsers stays at its default (true) so `passwd`, `chsh`,
        # `gpasswd`, usermod, … work natively. We persist the user/group
        # database across the root wipe by COPYING it to /persist — never
        # bind-mounting (update-users-groups.pl atomic-renames these files
        # on every activation, and rename() over a mountpoint fails
        # EBUSY).
        #
        # Restore runs as an activation snippet ordered BEFORE the `users`
        # snippet: on a freshly-wiped boot /etc/shadow is missing, so we
        # seed it (and the rest) from /persist, and update-users-groups
        # then preserves those passwords (mutableUsers = true merges
        # existing state). On a running-system `switch` the files are
        # already populated, so the `! -s` guard skips the copy — we never
        # clobber live state with a staler /persist copy.
        #
        # Retire when: a secrets framework owns user passwords, or NixOS
        #   grows first-class persistence for mutable /etc state.
        system.activationScripts.restorePersistedAuth = {
          deps = [ "specialfs" ];
          text = ''
            for f in ${lib.concatStringsSep " " authFiles}; do
              if [ ! -s /etc/$f ] && [ -f ${persistEtc}/$f ]; then
                ${pkgs.coreutils}/bin/cp -a --remove-destination \
                  ${persistEtc}/$f /etc/$f
              fi
            done
          '';
        };
        # Run the user/group activation AFTER the restore so
        # update-users-groups sees the persisted passwords. (deps is a
        # list option — this merges with upstream's [ "specialfs" ].)
        system.activationScripts.users.deps = [ "restorePersistedAuth" ];

        # ── De-shadow impermanence userFiles ───────────────────────────
        # /home is its own btrfs subvol that survives the root rollback,
        # yet impermanence ALSO bind-mounts these per-user dotfiles from
        # ${cfg.persistRoot} (so they land in the restic backup, which only
        # covers /persist). If a real file is ever written directly into a
        # user's home before that bind mount is established — e.g. a kid
        # logs in and zsh creates ~/.zsh_history while the persist-*.service
        # is failing — impermanence's mount-file REFUSES to mount over the
        # pre-existing regular file and the unit fails ("A file already
        # exists at …!"). It is self-perpetuating: no mount ⇒ the shell
        # keeps writing the real file ⇒ the next boot / `nixos-rebuild
        # switch` fails again with a non-zero activation exit.
        #
        # switch-to-configuration runs activation scripts BEFORE it
        # (re)starts units, so relocating any shadowing file here — merged
        # into ${cfg.persistRoot} so no history is lost — makes the switch
        # self-heal. We then restart any persist-* unit we just unblocked
        # so the bind mount comes up within the same activation (this also
        # converges the boot path, where the unit fails early and this
        # script runs afterwards). userFiles is meant for append-style text
        # (shell history), so the merge is a line-union: order-stable, with
        # exact duplicate lines dropped.
        system.activationScripts.deshadowPersistedHomeFiles = {
          deps = [ "specialfs" ];
          text =
            let
              relocate = home: file:
                "deshadow_file ${lib.escapeShellArg "${home}/${file}"} "
                + "${lib.escapeShellArg "${cfg.persistRoot}${home}/${file}"} "
                + (if lib.elem file cfg.userFilesAppendOnly then "merge" else "aside")
                + "\n";
              calls = lib.concatStrings (lib.mapAttrsToList
                (_: u: lib.concatMapStrings (relocate u.home) cfg.userFiles)
                normalUsers);
            in
            ''
              deshadow_file() {
                target="$1"; src="$2"; strategy="''${3:-aside}"
                # Default to the lossless "aside" strategy: a caller that forgets
                # to classify a new file must not silently get the destructive
                # line-union merge. `relocate` always passes an explicit arg.
                # Already the bind mount, or no shadow, or an HM symlink? skip.
                if ${pkgs.util-linux}/bin/mountpoint -q "$target" 2>/dev/null; then return 0; fi
                if [ ! -e "$target" ]; then return 0; fi
                if [ -L "$target" ] || [ ! -f "$target" ]; then return 0; fi
                ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$src")"
                if [ -e "$src" ] && [ "$strategy" != "merge" ]; then
                  # Structured file (KDL/JSON/TOML): a line-union would
                  # produce an invalid document, so keep the persisted
                  # copy authoritative and park the shadow next to it
                  # rather than destroying either.
                  aside="$target.shadow-$(${pkgs.coreutils}/bin/date +%Y%m%d-%H%M%S)"
                  if ${pkgs.coreutils}/bin/mv -f "$target" "$aside"; then
                    echo "deshadow: moved shadowing $target aside to $aside (persisted copy wins)"
                    return 0
                  fi
                  echo "deshadow: could not move $target aside, left in place" >&2
                  return 0
                fi
                if [ -e "$src" ]; then
                  tmp=$(${pkgs.coreutils}/bin/mktemp)
                  if ${pkgs.coreutils}/bin/cat "$src" "$target" \
                       | ${pkgs.gawk}/bin/awk '!seen[$0]++' > "$tmp" \
                     && ${pkgs.coreutils}/bin/cp -f "$tmp" "$src"; then
                    ${pkgs.coreutils}/bin/rm -f "$tmp" "$target"
                  else
                    ${pkgs.coreutils}/bin/rm -f "$tmp"
                    echo "deshadow: merge failed for $target, left in place" >&2
                    return 0
                  fi
                else
                  ${pkgs.coreutils}/bin/cp -a "$target" "$src" && ${pkgs.coreutils}/bin/rm -f "$target"
                fi
                echo "deshadow: relocated shadow $target into $src"
              }
              ${calls}
              # Re-establish any bind mounts the relocations just unblocked,
              # so this same activation finishes clean.
              for u in $(${pkgs.systemd}/bin/systemctl list-units --type=service \
                           --state=failed --no-legend --plain 'persist-*' 2>/dev/null \
                           | ${pkgs.gawk}/bin/awk '{print $1}'); do
                ${pkgs.systemd}/bin/systemctl restart "$u" 2>/dev/null || true
              done
            '';
        };

        # Save the live database back to /persist promptly on any change
        # (passwd, gpasswd, usermod, …) …
        systemd.services.persist-auth-save = {
          description = "Copy /etc user/group database to /persist";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = saveAuthScript;
          };
        };
        systemd.paths.persist-auth-save = {
          description = "Watch /etc user/group database for changes";
          wantedBy = [ "multi-user.target" ];
          pathConfig.PathChanged = map (f: "/etc/${f}") authFiles;
        };
        # Safety net: a `.path` unit can miss an atomic write+rename replacement
        # of /etc/passwd (usermod/update-users-groups.pl etc. rename a temp file
        # over the path), and an UNCLEAN shutdown skips the ExecStop save below —
        # either way an auth change could be lost on the next impermanence wipe.
        # A periodic save bounds that window to a few minutes regardless. The
        # copy is a handful of KB, so the cost is negligible.
        systemd.timers.persist-auth-save = {
          description = "Periodic safety-net save of /etc user/group database to /persist";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "5min";
            OnUnitActiveSec = "5min";
            Persistent = true;
          };
        };
        # … and once more at shutdown, to capture the very last change.
        systemd.services.persist-auth-shutdown = {
          description = "Persist /etc user/group database on shutdown";
          wantedBy = [ "multi-user.target" ];
          before = [ "shutdown.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.coreutils}/bin/true";
            ExecStop = saveAuthScript;
          };
        };

        # impermanence binds /var/lib/nixos from /persist. If /persist
        # is missing the host won't allocate uids correctly on second
        # boot. This assertion is documentation, not enforcement.
        assertions = [{
          assertion = config.fileSystems ? ${cfg.persistRoot};
          message = ''
            impermanence is imported but no fileSystems."${cfg.persistRoot}"
            is declared. The host's disko layout must include a
            persist subvol mounted at ${cfg.persistRoot}. See
            flake-modules/disko.nix (bare-metal factory) — the factory
            now creates the persist subvol unconditionally.
          '';
        }];
      };
    };
}
