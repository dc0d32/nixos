#!/usr/bin/env bash
# Preflight for "will this switch compile something big?" Run it before pushing a flake.lock bump,
# a new overlay or a package override; and on a Mac/WSL/laptop before a long `nh ... switch`.
#
# It asks Nix, with --dry-run, which derivations would have to be BUILT (everything else is fetched
# from a cache) and flags ones that look like real compiles. Config glue (units, etc, wrappers,
# fetchurl downloads) is normal; python, arrow, llvm, a kernel, a browser engine is not: an overlay
# that changes a low-level package rebuilds everything above it (2026-12-19: the thrift overlay
# made a Mac compile arrow-cpp, pyarrow and the Python tools on top of it for 45 minutes).
#
# usage: scripts/check-builds.sh [installable ...]      default: the HM config of this machine
#   scripts/check-builds.sh                    # p@<this host> (pb-mb on the Mac)
#   scripts/check-builds.sh '.#homeConfigurations."p@wsl-arm".activationPackage'
#   scripts/check-builds.sh '.#nixosConfigurations.pb-x1.config.system.build.toplevel'
# Exit status: 0 nothing heavy, 1 heavy-looking derivations found, 2 nix failed.
# Retire when: every host always substitutes everything (e.g. all overlays are gone).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

HEAVY='^(python3?[0-9.]*|python3\.[0-9]+-.*|arrow-cpp|thrift|nodejs-slim|llvm|clang|gcc|rustc|cargo|ghc|go|chromium|firefox|webkitgtk|qemu|linux|glibc|openssl|boost|icu4c|ffmpeg|libreoffice|texlive|cmake|gtk[0-9]*|qt[0-9a-z]*|mesa|vscode-extension.*|opencv|pytorch|numpy|pandas|scipy)(-[0-9].*)?$'

if [[ $# -eq 0 ]]; then
  # Same guess as nh: <user>@<hostname>, then plain <user> (macOS renames hosts, e.g. pb-mb-3).
  names="$(nix eval --json '.#homeConfigurations' --apply builtins.attrNames 2>/dev/null || echo '[]')"
  for name in "${USER}@$(hostname -s)" "${USER}"; do
    if grep -qF "\"${name}\"" <<<"$names"; then
      set -- ".#homeConfigurations.\"${name}\".activationPackage"
      break
    fi
  done
  [[ $# -gt 0 ]] || { echo "no home configuration found for ${USER}@$(hostname -s); pass an installable" >&2; exit 2; }
fi

status=0
for target in "$@"; do
  echo "== $target"
  if ! out="$(nix build --dry-run "$target" 2>&1)"; then
    echo "$out" | tail -5
    status=2
    continue
  fi
  built="$(printf '%s\n' "$out" | awk '/will be built:|derivations will be built/{f=1;next} /will be fetched|^$/{f=0} f && /\.drv$/ {print}' \
    | sed -E 's|^ */nix/store/[a-z0-9]{32}-||; s|\.drv$||')"
  total="$(printf '%s\n' "$built" | grep -c . || true)"
  heavy="$(printf '%s\n' "$built" | grep -E "$HEAVY" || true)"
  echo "   $total derivations to build (config glue and downloads are normal)"
  if [[ -n "$heavy" ]]; then
    echo "   HEAVY-LOOKING (a compile, not a download):"
    printf '%s\n' "$heavy" | sed 's/^/     /'
    [[ $status -eq 0 ]] && status=1
  fi
done
exit "$status"
