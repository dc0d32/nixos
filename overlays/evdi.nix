# EVDI 1.15.1 does not build against Linux 7.4; apply the two upstream fixes until a release carries them.
#
# WHY THIS EXISTS
# ---------------
# Linux 7.4 moved <drm/drm_fb_helper.h> and dropped .reset from the DRM crtc/plane funcs, so evdi 1.15.1 (the version
# nixpkgs packages) fails with "drm/drm_fb_helper.h: No such file or directory". That broke the weekly flake.lock job
# on 2026-12-26 (it builds every host, and pb-x1/pb-t480 load evdi for DisplayLink docks). Upstream fixed it on master after the
# 1.15.1 release (2026-09-15), and no release contains the fix yet:
#   - 67dfbede6f "Build on Linux 7.4"        (2026-11-03)  -> 0001-Build-on-Linux-7.4.patch
#   - 51748043f3 "Fix build on kernel 7.4"   (2026-11-06)  -> 0002-Fix-build-on-kernel-7.4.patch
# Both are taken verbatim from DisplayLink/evdi (`git format-patch`) and apply cleanly on v1.15.1. A source patch is the only
# option for a kernel module: there is no prebuilt binary to prefer, and the module is built locally by every consumer.
#
# Only linuxPackages_latest is patched: that is the kernel set the workstation bundle selects. The guard (evdi == 1.15.1 AND
# kernel >= 7.4) makes this a no-op for any other combination; if nixpkgs moves to a version that still lacks the fix, the build
# fails loudly instead of silently dropping the patches.
#
# RETIREMENT CONDITION
# --------------------
# Delete this file, overlays/evdi/ and the overlays/default.nix entry once nixpkgs packages an evdi release newer than 1.15.1
# (check: `nix eval nixpkgs#linuxPackages_latest.evdi.version`) that builds against the kernel in linuxPackages_latest.
# (Replaces the 1.15.0 override of 2026-12, which nixpkgs has since passed.)
final: prev:
let
  base = prev.linuxPackages_latest;
  needsFix =
    base.evdi.version == "1.15.1" && prev.lib.versionAtLeast base.kernel.version "7.4";
in
{
  linuxPackages_latest =
    if needsFix then
      base.extend
        (
          _: linuxPrev: {
            evdi = linuxPrev.evdi.overrideAttrs (old: {
              patches = (old.patches or [ ]) ++ [
                ./evdi/0001-Build-on-Linux-7.4.patch
                ./evdi/0002-Fix-build-on-kernel-7.4.patch
              ];
            });
          }
        )
    else
      base;
}
