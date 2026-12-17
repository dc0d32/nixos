#!/usr/bin/env bash
# Repair the Mac's Nix install after a macOS upgrade, then re-activate the
# user environment. Safe to run any time: every step first checks, and only
# fixes what is actually broken.
#
# Why it exists: a macOS upgrade can overwrite /etc/zshrc and /etc/bashrc
# (Nix drops off PATH), remove the nix-daemon launchd job, or leave an
# /etc/nix/nix.conf without our `!include /etc/nix/lan-cache.conf` line (every
# Nix command then warns "ignoring untrusted substituter"). In the worst case
# Nix is gone entirely. The Mac is standalone home-manager and this flake
# never owns /etc, so the repair lives here, run by hand, not in the config.
#
# Retire when: the Mac no longer runs this flake, or Nix survives macOS
#   upgrades without help.
#
# Usage:
#   scripts/mac-restore.sh              check, repair (asks for sudo), re-switch
#   scripts/mac-restore.sh --check      report only; no sudo, changes nothing
#   scripts/mac-restore.sh --no-switch  repair, but skip home-manager switch
#   scripts/mac-restore.sh --yes        do not ask before installing Nix
#
# The MAC_RESTORE_* variables below exist so the repair logic can be tested
# against a scratch directory; leave them alone in normal use.
set -euo pipefail

ETC_DIR=${MAC_RESTORE_ETC:-/etc}
LAUNCHD_DIR=${MAC_RESTORE_LAUNCHD:-/Library/LaunchDaemons}
NIX_DEFAULT=${MAC_RESTORE_NIX_DEFAULT:-/nix/var/nix/profiles/default}
SUDO=${MAC_RESTORE_SUDO-sudo}
LAUNCHCTL=${MAC_RESTORE_LAUNCHCTL:-launchctl}
INSTALLER_URL=https://nixos.org/nix/install
DAEMON_LABEL=org.nixos.nix-daemon
INCLUDE_LINE='!include /etc/nix/lan-cache.conf'
FRAGMENT="$HOME/.config/nix/lan-cache-daemon.conf"

CHECK_ONLY=0 DO_SWITCH=1 ASSUME_YES=0
for arg in "$@"; do
  case "$arg" in
    --check) CHECK_ONLY=1 ;;
    --no-switch) DO_SWITCH=0 ;;
    --yes) ASSUME_YES=1 ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done

if [[ "$(uname -s)" != Darwin && -z "${MAC_RESTORE_ETC:-}" ]]; then
  echo "This repair is for macOS only." >&2
  exit 1
fi
if [[ $EUID -eq 0 ]]; then
  echo "Run as your normal user, not root: it uses sudo only where needed." >&2
  exit 1
fi

cd "$(dirname "${BASH_SOURCE[0]}")/.."
stamp="$(date +%Y%m%d%H%M%S)-$$"
export PATH="$NIX_DEFAULT/bin:$HOME/.nix-profile/bin:$PATH"
# A wiped store leaves ~/.config/nix/nix.conf dangling, so flakes would be off.
export NIX_CONFIG="experimental-features = nix-command flakes"

restart_needed=0
problems=0

ok() { printf '  ok    %s\n' "$1"; }
bad() { printf '  BAD   %s\n' "$1"; }
fixed() { printf '  FIXED %s\n' "$1"; }
note() { printf '        %s\n' "$1"; }

# The block the Nix installer appends to /etc/zshrc and /etc/bashrc.
hook_block() {
  printf '\n# Nix\nif [ -e %s ]; then\n  . %s\nfi\n# End Nix\n' \
    "'$NIX_DEFAULT/etc/profile.d/nix-daemon.sh'" "'$NIX_DEFAULT/etc/profile.d/nix-daemon.sh'"
}

# root:wheel 0644 copy; the scratch-directory tests run without sudo and
# cannot chown, so they get a plain 0644 copy.
install_root() {
  if [[ -n "$SUDO" ]]; then
    $SUDO install -o root -g wheel -m 0644 "$1" "$2"
  else
    install -m 0644 "$1" "$2"
  fi
}

has_nix() { [[ -x "$NIX_DEFAULT/bin/nix" ]]; }

# --- step: nix itself -------------------------------------------------------
check_nix() { has_nix; }
fix_nix() {
  if [[ -d /nix/store ]] && [[ -n "$(ls -A /nix/store 2>/dev/null)" ]]; then
    note "/nix/store exists but $NIX_DEFAULT/bin/nix is missing."
    note "Reinstalling over it is not safe to automate; inspect /nix by hand."
    return 1
  fi
  if (( ! ASSUME_YES )); then
    read -r -p "        Nix is missing. Install it with the official multi-user installer? [y/N] " reply
    [[ "$reply" =~ ^[Yy]$ ]] || return 1
  fi
  sh <(curl --proto '=https' --tlsv1.2 -sSfL "$INSTALLER_URL") --daemon --yes
  has_nix
}

# --- step: nix on PATH in new shells ---------------------------------------
check_hooks() {
  local f
  for f in zshrc bashrc; do
    grep -qs 'nix-daemon.sh' "$ETC_DIR/$f" || return 1
  done
}
fix_hooks() {
  local f
  for f in zshrc bashrc; do
    if ! grep -qs 'nix-daemon.sh' "$ETC_DIR/$f"; then
      if [[ -e "$ETC_DIR/$f" ]]; then
        $SUDO cp -p "$ETC_DIR/$f" "$ETC_DIR/$f.before-mac-restore.$stamp"
      fi
      hook_block | $SUDO tee -a "$ETC_DIR/$f" >/dev/null
    fi
  done
}

# --- step: build users ------------------------------------------------------
check_buildusers() {
  [[ -n "${MAC_RESTORE_ETC:-}" ]] && return 0
  dscl . -list /Users 2>/dev/null | grep -q '^_nixbld'
}
fix_buildusers() {
  note "The _nixbld* build users are gone. They are created by the installer;"
  note "rerun it by hand: sh <(curl -L $INSTALLER_URL) --daemon"
  return 1
}

# --- step: launchd job ------------------------------------------------------
daemon_plist="$LAUNCHD_DIR/$DAEMON_LABEL.plist"
check_plist() { [[ -f "$daemon_plist" ]]; }
fix_plist() {
  local src="$NIX_DEFAULT/Library/LaunchDaemons/$DAEMON_LABEL.plist"
  [[ -f "$src" ]] || { note "no template at $src"; return 1; }
  install_root "$src" "$daemon_plist"
  restart_needed=1
}

# --- step: base nix.conf ----------------------------------------------------
check_nixconf() { grep -qs '^build-users-group' "$ETC_DIR/nix/nix.conf"; }
fix_nixconf() {
  $SUDO mkdir -p "$ETC_DIR/nix"
  printf 'build-users-group = nixbld\n' | $SUDO tee -a "$ETC_DIR/nix/nix.conf" >/dev/null
  restart_needed=1
}

# --- step: LAN cache trust --------------------------------------------------
# The daemon-side trust fragment is generated by home-manager. After a wipe it
# may not exist yet, so building it is deferred to the activation package.
fragment_path() {
  if [[ -f "$FRAGMENT" ]]; then
    printf '%s\n' "$FRAGMENT"
  else
    local out
    out="$(nix build --no-link --print-out-paths \
      .#homeConfigurations.'p@pb-mb'.activationPackage)" || return 1
    printf '%s\n' "$out/home-files/.config/nix/lan-cache-daemon.conf"
  fi
}
check_cache() {
  grep -qxF "$INCLUDE_LINE" "$ETC_DIR/nix/nix.conf" 2>/dev/null || return 1
  [[ -f "$ETC_DIR/nix/lan-cache.conf" ]] || return 1
  [[ -f "$FRAGMENT" ]] && ! cmp -s "$FRAGMENT" "$ETC_DIR/nix/lan-cache.conf" && return 1
  return 0
}
fix_cache() {
  local fragment
  fragment="$(fragment_path)" || { note "could not build the cache trust fragment"; return 1; }
  [[ -f "$fragment" ]] || { note "missing $fragment"; return 1; }
  $SUDO cp -p "$ETC_DIR/nix/nix.conf" "$ETC_DIR/nix/nix.conf.before-mac-restore.$stamp"
  install_root "$fragment" "$ETC_DIR/nix/lan-cache.conf"
  if ! grep -qxF "$INCLUDE_LINE" "$ETC_DIR/nix/nix.conf"; then
    printf '\n%s\n' "$INCLUDE_LINE" | $SUDO tee -a "$ETC_DIR/nix/nix.conf" >/dev/null
  fi
  restart_needed=1
}

# --- step: daemon running and answering -------------------------------------
check_daemon() {
  $LAUNCHCTL print "system/$DAEMON_LABEL" 2>/dev/null | grep -q 'state = running' || return 1
  nix store ping --store daemon >/dev/null 2>&1
}
fix_daemon() {
  if ! $LAUNCHCTL print "system/$DAEMON_LABEL" >/dev/null 2>&1; then
    $SUDO "$LAUNCHCTL" bootstrap system "$daemon_plist"
  else
    $SUDO "$LAUNCHCTL" kickstart -k "system/$DAEMON_LABEL"
  fi
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    check_daemon && return 0
    sleep 1
  done
  return 1
}

run_step() {
  local name=$1 label=$2
  if "check_$name"; then
    ok "$label"
    return 0
  fi
  bad "$label"
  if (( CHECK_ONLY )); then
    problems=1
    return 0
  fi
  if "fix_$name" && { [[ $name == daemon || $name == nix ]] || "check_$name"; }; then
    fixed "$label"
  else
    problems=1
    echo "        could not repair this automatically" >&2
  fi
}

echo "Checking the Nix install on this Mac..."
run_step nix "Nix is installed"
if ! has_nix; then
  echo "Nix is not available, so the remaining steps cannot run." >&2
  exit 1
fi
run_step hooks "Nix is on PATH in new shells (/etc/zshrc, /etc/bashrc)"
run_step buildusers "build users (_nixbld*) exist"
run_step plist "nix-daemon launchd job is installed"
run_step nixconf "/etc/nix/nix.conf is present"
# The daemon must answer before cache trust, which may need `nix build`.
if (( ! CHECK_ONLY )) && (( restart_needed )); then
  fix_daemon && restart_needed=0 || true
fi
run_step daemon "nix-daemon is running and answers"
run_step cache "LAN cache trust (!include lan-cache.conf)"
if (( ! CHECK_ONLY )) && (( restart_needed )); then
  if fix_daemon; then
    fixed "nix-daemon restarted to pick up the new config"
  else
    bad "nix-daemon did not come back after the config change"
    problems=1
  fi
fi

if (( CHECK_ONLY )); then
  if (( problems )); then
    echo "Problems found. Run scripts/mac-restore.sh to repair."
    exit 1
  fi
  echo "All checks passed."
  exit 0
fi

if (( problems )); then
  echo "Not switching home-manager: fix the problems above first." >&2
  exit 1
fi

if (( DO_SWITCH )); then
  echo "Activating the user environment (home-manager switch)..."
  if command -v home-manager >/dev/null; then
    home-manager switch -b "before-restore-$stamp" --flake .#'p@pb-mb'
  else
    nix run home-manager/master -- switch -b "before-restore-$stamp" --flake .#'p@pb-mb'
  fi
fi
echo "Done."
