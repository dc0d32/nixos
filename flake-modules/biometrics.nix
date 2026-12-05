# Biometrics — fingerprint reader (Synaptics Prometheus) baseline
# + optional face auth (howdy via IR camera) + PAM stack reordering.
#
# Pattern A: hosts opt in by importing this module. Importing IS
# enabling fingerprint. Face unlock is a SEPARATE per-host opt-in
# via `flake-modules/face-unlock.nix` (it just sets
# `biometrics.face = true`), because howdy pulls a multi-GiB
# closure (OpenCV + dlib + face models) that not every
# biometric host wants.
#
# A `biometrics.enable` signal option is published so other dendritic
# modules could adapt their UI. Nothing reads it after the quickshell
# retreat — see the WARNING below before wiring a consumer.
#
# Top-level options:
#   - biometrics.enable — see the WARNING below. Read by nothing today.
#   - biometrics.cameraDevice — fallback /dev/video* path used at
#     boot before the autodetect oneshot picks the real IR sensor.
#
# WARNING — `biometrics.enable` does NOT mean what the name suggests.
# It is a flake-parts *top-level* option, and import-tree loads every
# file under flake-modules/ unconditionally, so the `mkDefault true`
# below applies once for the whole flake. The flag reads `true` on
# EVERY host, including m-pc and wsl which never import this
# module. It is not "true iff imported into the host". Do not gate
# anything on it without replacing the mechanism. Same caveat applies
# to bluetooth.enable; see flake-modules/bluetooth.nix for why moving
# the assignment into the class modules does not fix it either.
#
# `biometrics.face` is unaffected — it is declared inside the NixOS
# module below and so is genuinely per-host.
#     Optional; defaults to /dev/video2.
#
# NixOS-level option (declared inside the NixOS module so face-unlock
# can co-evaluate against it):
#   - biometrics.face — when true, install howdy + IR emitter
#     calibration + camera autodetect + howdy PAM rule. Default
#     false. Set to true by importing flake-modules/face-unlock.nix
#     alongside this module.
{ lib, config, ... }:
let
  cfg = config.biometrics;
in
{
  options.biometrics = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Read by nothing today. Reads `true` on every host in the flake,
        NOT just the ones importing this module — see the WARNING in the
        file header before gating anything on it.
      '';
    };
    cameraDevice = lib.mkOption {
      type = lib.types.str;
      default = "/dev/video2";
      description = ''
        IR camera device path used as the initial / fallback value in
        /etc/howdy/config.ini. The howdy-camera-autodetect systemd
        service rewrites this at boot once it walks /dev/video* and
        finds an IR-capable node.
      '';
    };
  };

  config = {
    # Importing this module IS enabling biometrics. Publish that fact as
    # a signal (no current consumer post-quickshell-retreat, but kept
    # for future cross-module wiring).
    biometrics.enable = lib.mkDefault true;

    flake.modules.nixos.biometrics = { lib, pkgs, config, ... }:
      let
        face = config.biometrics.face;
      in
      {
        options.biometrics.face = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            When true, install howdy + IR emitter calibration + camera
            autodetect + howdy PAM rule. Pulls a multi-GiB closure. Default false;
            set to true by importing flake-modules/face-unlock.nix
            alongside flake-modules/biometrics.nix.
          '';
        };

        config = {
          # ── Fingerprint reader (Synaptics Prometheus, 06cb:00fc) ─
          services.fprintd.enable = true;

          # ── Face auth (IR camera, howdy) — only on `face` hosts ──
          # services.howdy.enable auto-wires pam_howdy into the
          # standard PAM stacks at
          # security.pam.services.<name>.howdy.enable. IR emitter
          # must be configured once after first boot:
          #   sudo -E linux-enable-ir-emitter configure
          # device_path is overwritten at boot by
          # udev-howdy-camera.service below. The static value here
          # is just the initial / fallback in case autodetect finds
          # nothing.
          services.howdy = lib.mkIf face {
            enable = true;
            control = lib.mkDefault "sufficient";
            settings.video.device_path = lib.mkDefault cfg.cameraDevice;

            # Allow darker rooms. The default `dark_threshold = 60`
            # means a frame is rejected if more than 60% of its
            # pixels fall in the lowest 1/8 of the histogram. Raising
            # to 85 accepts dimmer rooms; false-accept risk is
            # unchanged because the actual face match still uses the
            # `certainty` threshold (3.5).
            # mkForce because upstream pins this to 60 at normal
            # priority, so mkDefault loses the merge.
            settings.video.dark_threshold = lib.mkForce 85;
          };

          services.linux-enable-ir-emitter = lib.mkIf face {
            enable = true;
            # Strip the /dev/ prefix; the option takes a bare device name.
            device = lib.removePrefix "/dev/" cfg.cameraDevice;
          };

          # ── PAM auth ordering ───────────────────────────────────
          #
          # The default NixOS biometric stack runs `auth sufficient
          # pam_howdy.so` and `auth sufficient pam_fprintd.so`
          # BEFORE `auth sufficient pam_unix.so`. That means PAM
          # blocks on the fingerprint sensor (a synchronous read)
          # for several seconds even when the user has already typed
          # a password — the password line is unreachable until
          # fprintd returns.
          #
          # We override the `order` of howdy and fprintd so they
          # slot deliberately around `pam_unix`. There are two
          # policies, applied per-service:
          #
          #   "face-first"     (sudo, login, ly):
          #       howdy → pam_unix → fprintd → deny
          #     The IR camera is fast (~1s); leading with face gives
          #     a Windows Hello-style "look at the laptop and you're
          #     in" experience. Falls through to a typed password if
          #     the camera shot doesn't match, then to fingerprint
          #     as a slower last-resort biometric.
          #
          #   "password-first" (bitwarden):
          #       pam_unix → howdy → fprintd → deny
          #     Vault unlock is a deliberate gesture; we want the
          #     user to type a password rather than glance and have
          #     the vault open. Biometrics remain available as a
          #     fallback.
          #
          # On `face=false` hosts, the howdy.order assignments below
          # are skipped (mkIf face) — only fprintd's order matters
          # and the stack collapses to pam_unix → fprintd → deny.
          #
          # Important caveats for "face-first" on login/ly:
          # `pam_unix-early` (optional, order 11700) and
          # `pam_gnome_keyring` (optional, order 12200) still run
          # before howdy *only if howdy is ordered above them*. On
          # sudo there is no keyring, so howdy can sit at the very
          # top. On login/ly we slot howdy at 12500 — above the
          # keyring (12200), below the *sufficient* pam_unix
          # (12900) — so:
          #   1. unix-early(11700) tries to capture an AUTHTOK.
          #   2. gnome_keyring(12200) consumes the AUTHTOK if present.
          #   3. howdy(12500) attempts face match; on success, short-circuits.
          #   4. unix(12900) prompts for password as fallback.
          #   5. fprintd(13000) prompts for finger as final fallback.
          #   6. deny(13100) — required-last sentinel so a complete
          #      fall-through yields a clean failure rather than
          #      landing on the next module.
          #
          # KEYRING CAVEAT: when face-login wins on login/ly, no
          # password is ever typed, so AUTHTOK is empty, and
          # pam_gnome_keyring cannot unlock the login keyring. The
          # user will get a separate "unlock keyring" prompt later
          # when an app needs it. To get the keyring auto-unlocked,
          # type the password into ly/login instead of using face.
          #
          # The pam_deny rule MUST stay last. Different services
          # have different default deny orders (login/ly: 13700;
          # sudo/bitwarden: 12500); we relocate deny to 13100
          # explicitly so we don't get stranded behind it on sudo /
          # bitwarden. Don't go below 13000 or fprintd becomes
          # unreachable.
          # NixOS 26.11 renumbered the default PAM rule orders (unix moved from
          # 12900 to 13100 on login/ly, deny from 13700 to 13900), and two hard-coded
          # orders collided. The orders below are therefore RELATIVE to the
          # service's own pam_unix rule, so a future renumbering cannot break them;
          # the odd offsets (50) keep them clear of the round default orders.
          security.pam.services =
            let
              mkReorder = { name, howdyAbove }: {
                rules.auth =
                  let
                    unix = config.security.pam.services.${name}.rules.auth.unix.order;
                  in
                  {
                    # After the password prompt, as a final fallback.
                    fprintd.order = unix + 50;
                    # Force deny last (above every default rule on every service).
                    deny.order = 19999;
                  } // lib.optionalAttrs face {
                    howdy.order = unix - howdyAbove;
                  };
              };
              # Face-first for sudo: howdy at the very top (just above pam_unix;
              # sudo has no keyring or unix-early rules in between).
              reorderFaceFirstSudo = name: mkReorder { inherit name; howdyAbove = 150; };
              # Face-first for login: below the keyring rules, just above pam_unix. The `ly`
              # greeter's PAM service (NixOS 26.11) has no rules of its own: it substacks
              # `login`, so this one entry covers both.
              reorderFaceFirstLogin = name: mkReorder { inherit name; howdyAbove = 50; };
            in
            {
              sudo = reorderFaceFirstSudo "sudo" // { fprintAuth = lib.mkDefault true; };
              login = reorderFaceFirstLogin "login" // { fprintAuth = lib.mkDefault true; };
            };

          # ── Camera autodetect (face-only) ───────────────────────
          # USB enumeration order is not stable: the Chicony IR
          # camera may land on /dev/video0, /dev/video2, /dev/video4,
          # etc. depending on boot timing. Hardcoding device_path
          # breaks face unlock whenever the kernel renumbers the
          # v4l2 nodes.
          #
          # Workaround: at boot (after systemd-udev-settle) walk
          # /dev/video* and pick the first node that v4l2-ctl
          # reports as having the V4L2_CAP_META_CAPTURE | infrared
          # capability flag, falling back to device-name match for
          # "infrared" / "IR". Rewrite /etc/howdy/config.ini
          # in-place so howdy sees the right device on its next
          # invocation.
          #
          # Retire when nixpkgs services.howdy gets a
          # `device.autodetect = true` option, or when the kernel /
          # firmware exposes a stable /dev/v4l/by-id/ symlink for
          # the IR camera (currently unreliable on this hardware).
          systemd.services.howdy-camera-autodetect = lib.mkIf face {
            description = "Auto-detect IR camera device path for howdy";
            wantedBy = [ "multi-user.target" ];
            after = [ "systemd-udev-settle.service" ];
            wants = [ "systemd-udev-settle.service" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            path = [ pkgs.v4l-utils pkgs.gnused pkgs.coreutils pkgs.gawk ];
            script = ''
              set -eu
              cfg=/etc/howdy/config.ini

              pick_ir_device() {
                for dev in /dev/video*; do
                  [ -e "$dev" ] || continue
                  info=$(v4l2-ctl --device "$dev" --info 2>/dev/null || true)
                  name=$(printf '%s' "$info" | awk -F': ' '/Card type/ {print $2; exit}')
                  case "$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')" in
                    *infrared*|*"ir camera"*|*"ir cam"*|*hellocam*)
                      echo "$dev"
                      return 0
                      ;;
                  esac
                done
                return 1
              }

              detected=$(pick_ir_device || true)
              if [ -z "$detected" ]; then
                echo "howdy-camera-autodetect: no IR-capable /dev/video* found, leaving howdy config untouched" >&2
                exit 0
              fi
              echo "howdy-camera-autodetect: selected $detected" >&2

              if [ -L "$cfg" ] || [ -f "$cfg" ]; then
                tmp=$(mktemp)
                sed "s|^device_path = .*|device_path = $detected|" "$cfg" > "$tmp"
                rm -f "$cfg"
                mv "$tmp" "$cfg"
                chmod 0644 "$cfg"
              fi
            '';
          };

          environment.systemPackages = [
            pkgs.v4l-utils # `v4l2-ctl` for users running `face-doctor` or debugging

            # Interactive enrollment helper. Wraps fprintd-enroll +
            # (when face is enabled) linux-enable-ir-emitter
            # configure + howdy add into one discoverable command.
            # Subcommands: fingerprint | face | all (default) |
            # verify. On `face=false` hosts the face / all / verify
            # subcommands gracefully report that face unlock isn't
            # installed; fingerprint always works.
            # Retire when: nixpkgs ships an equivalent enrollment
            # TUI, or the howdy/fprintd setup becomes a one-liner
            # upstream.
            (pkgs.writeShellApplication {
              name = "biometrics-enroll";
              runtimeInputs = [
                pkgs.fprintd
                pkgs.coreutils
                pkgs.gnused
                pkgs.gawk
              ] ++ lib.optionals face [
                pkgs.howdy
                pkgs.linux-enable-ir-emitter
              ];
              bashOptions = [ "errexit" "nounset" "pipefail" ];
              text = builtins.readFile ../scripts/biometrics-enroll.sh;
            })
          ];
        };
      };
  };
}
