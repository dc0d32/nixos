# mermaid-ascii — render Mermaid diagrams as text, for terminal viewing.
#
# WHY THIS EXISTS
# ---------------
# Not in nixpkgs (checked 2026-08-04: `nixpkgs#mermaid-ascii` does not
# resolve), and it is the only sensible way to show a ```mermaid block
# in `md-view` (flake-modules/markdown-viewer.nix).
#
# The obvious alternative, `mermaid-cli` (mmdc), IS in nixpkgs but drags
# in a full Chromium: measured 2.1 GiB closure. It also only emits
# PNG/SVG, which alacritty cannot display — mainline alacritty (0.17
# here) implements no image protocol, neither sixel nor the kitty
# graphics protocol — so the image would then need chafa (another
# 157 MiB) to become illegible Unicode-block art. Roughly 2.3 GiB on
# every host to render diagrams badly.
#
# mermaid-ascii is a single small Go binary emitting plain text, which
# is exactly what a pager wants. MIT licensed. It covers flowcharts and
# sequence diagrams; class and state diagrams are not supported upstream
# yet, and md-view leaves those blocks as source rather than pretending.
#
# WHY A PREBUILT BINARY, NOT A SOURCE BUILD
# -----------------------------------------
# Policy (CLAUDE.md): package upstream release binaries unless there is a real reason to
# build (a patch, a fast-tracked fix, a feature missing from the release). There is none
# here, and a source build costs every host a Go build plus a Go-module download from
# proxy.golang.org, which networks like a work WSL cannot always reach. The release assets
# are static (Linux) or ad-hoc signed (Darwin) Go binaries, so nothing is patched or linked.
# The Windows build is the release .exe, which replaces the old GOOS=windows cross-compile.
#
# Pinned to 1.4.0, not the newer 1.6.x: md-view's dialect normalisation (markdown-viewer.nix
# and windows/profile.ps1) was written and tested against 1.4.0's behaviour. Move the pin
# deliberately, with a diagram test.
#
# UPDATING
# --------
# Bump `version`, then refresh each hash from the release's asset digests:
#   gh api repos/AlexanderGrooff/mermaid-ascii/releases/tags/<version> --jq '.assets[]|"\(.name) \(.digest)"'
# and convert with `nix hash convert --hash-algo sha256 --to sri <hex>`.
#
# RETIRE WHEN
# -----------
# nixpkgs packages mermaid-ascii (then delete this file and drop the
# entry from overlays/default.nix; the Windows bundle then needs its own
# fetch of the .exe), OR md-view stops rendering mermaid, OR upstream goes
# unmaintained and the diagrams stop rendering correctly.
final: prev:
let
  version = "1.4.0";
  base = "https://github.com/AlexanderGrooff/mermaid-ascii/releases/download/${version}";

  assets = {
    x86_64-linux = { name = "Linux_x86_64"; hash = "sha256-pZl0x04/3f0ED4Bhig9+rlNevljZGqHY2Ha8mYFdwDc="; };
    aarch64-linux = { name = "Linux_arm64"; hash = "sha256-slb69X/uqDBYpL/N7f/WCjckxHt9LwliB8elX1HTh9U="; };
    aarch64-darwin = { name = "Darwin_arm64"; hash = "sha256-vaozWsV0goZFrCK8OBRg9VwBcKO7HD+QN9+Yb6Mb7Fc="; };
    x86_64-darwin = { name = "Darwin_x86_64"; hash = "sha256-9xjsbhhpUoA6n9BthDB8EIIIh3V2U0tl/Ff7tewv2dk="; };
  };

  asset = assets.${prev.stdenv.hostPlatform.system}
    or (throw "mermaid-ascii: no release binary for ${prev.stdenv.hostPlatform.system}");
in
{
  mermaid-ascii = prev.stdenvNoCC.mkDerivation {
    pname = "mermaid-ascii";
    inherit version;

    src = prev.fetchurl {
      url = "${base}/mermaid-ascii_${asset.name}.tar.gz";
      inherit (asset) hash;
    };

    sourceRoot = ".";
    # A signed or static Go binary: stripping or patching would only break it.
    dontStrip = true;
    dontFixup = true;

    installPhase = ''
      runHook preInstall
      install -Dm755 mermaid-ascii $out/bin/mermaid-ascii
      runHook postInstall
    '';

    passthru = {
      # Native Windows build for the PowerShell md-view (flake-modules/windows).
      windowsExe = prev.fetchurl {
        url = "${base}/mermaid-ascii_Windows_x86_64.zip";
        hash = "sha256-RqDzvmAvDN5e8WDxrw6Fv9uVxIOLQEqXPeYE3q2SE5c=";
      };
    };

    meta = with prev.lib; {
      description = "Render Mermaid diagrams as ASCII art";
      homepage = "https://github.com/AlexanderGrooff/mermaid-ascii";
      license = licenses.mit;
      mainProgram = "mermaid-ascii";
      platforms = builtins.attrNames assets;
      sourceProvenance = [ sourceTypes.binaryNativeCode ];
    };
  };
}
