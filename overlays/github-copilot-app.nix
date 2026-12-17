# github-copilot-app — the GitHub Copilot desktop app (agent-native control
# centre: parallel agent sessions in git worktrees, pull-request and review
# tracking). Upstream: https://github.com/github/app
#
# WHY THIS EXISTS
# ---------------
# nixos-26.05 has no `github-copilot-app` at all, and nixpkgs master carries
# 1.1.32 while upstream ships a release about every five days (1.8.0 on
# 2026-12-15). The app is an unfree prebuilt binary, so this is the nixpkgs
# recipe (`pkgs/by-name/gi/github-copilot-app/package.nix`) with the version
# and hashes moved forward: a .deb unpacked and patched with autoPatchelf on
# Linux, the .dmg unpacked with undmg on macOS. The app's own updater cannot
# replace files in the Nix store, so updates arrive by bumping this file.
# Windows is not handled here: winget carries it (`GitHub.CopilotApp`, see
# flake-modules/windows/windows.nix).
#
# UPDATING
# --------
# Bump `version`, then refresh each hash from the release's asset digests:
#   gh api repos/github/app/releases/tags/v<version> \
#     --jq '.assets[]|"\(.name) \(.digest)"'
# and convert with `nix hash convert --hash-algo sha256 --to sri <hex>`.
# A release may add shared-library needs: autoPatchelf fails the Linux
# build with the missing name, which is then added to `buildInputs`.
#
# RETIRE WHEN
# -----------
# The nixpkgs release this flake follows (26.11 or later) packages a
# github-copilot-app at or past the version here, OR the app is dropped
# from the daily workflow. Delete this file and its entry in
# overlays/default.nix; the attribute name matches, so nothing else changes.
final: prev:
let
  inherit (final) lib stdenv;

  version = "1.8.0";

  sources = {
    x86_64-linux = final.fetchurl {
      url = "https://github.com/github/app/releases/download/v${version}/GitHub-Copilot-linux-x64.deb";
      hash = "sha256-DgcwzXqHpsZcvHSJIl/PzMG2GbF9W3/b7+qjDJrVD24=";
    };
    aarch64-linux = final.fetchurl {
      url = "https://github.com/github/app/releases/download/v${version}/GitHub-Copilot-linux-arm64.deb";
      hash = "sha256-NIYY0OUIJHtlvyxbme4OMGRVha4EzrFThtqpJyjvCaQ=";
    };
    aarch64-darwin = final.fetchurl {
      url = "https://github.com/github/app/releases/download/v${version}/GitHub-Copilot-darwin-arm64.dmg";
      hash = "sha256-+WXIVg5vgdLIsQ6hlZ82JZogEpel4chKz+DxwTFyEbw=";
    };
  };
in
{
  github-copilot-app = stdenv.mkDerivation {
    pname = "github-copilot-app";
    inherit version;

    src = sources.${stdenv.hostPlatform.system}
      or (throw "github-copilot-app: unsupported system ${stdenv.hostPlatform.system}");

    nativeBuildInputs =
      lib.optionals stdenv.hostPlatform.isLinux
        (with final; [
          dpkg
          autoPatchelfHook
          patchelfUnstable
          wrapGAppsHook3
        ])
      ++ lib.optionals stdenv.hostPlatform.isDarwin [ final.undmg ];

    buildInputs = lib.optionals stdenv.hostPlatform.isLinux (with final; [
      alsa-lib
      gtk3
      pango
      harfbuzz
      gdk-pixbuf
      cairo
      glib
      dbus
      webkitgtk_4_1
      atk
      libsoup_3
      openssl_3_5
      libayatana-appindicator
      libpulseaudio
      stdenv.cc.cc.lib
    ]);

    runtimeDependencies = lib.optionals stdenv.hostPlatform.isLinux [
      final.libayatana-appindicator
    ];

    # Microsoft.AI.Foundry.Local.Core.so dlopen()s libssl; its RUNPATH is only
    # $ORIGIN, and autoPatchelf replaces it, so re-add $ORIGIN for the bundled
    # libonnxruntime.so.
    appendRunpaths = lib.optionals stdenv.hostPlatform.isLinux [
      "$ORIGIN"
      "${lib.getLib final.openssl_3_5}/lib"
    ];

    dontStrip = true;
    strictDeps = true;
    __structuredAttrs = true;

    unpackCmd = if stdenv.hostPlatform.isDarwin then "undmg $curSrc" else "dpkg-deb -x $curSrc .";
    sourceRoot = ".";

    installPhase = ''
      runHook preInstall
    '' + (
      if stdenv.hostPlatform.isDarwin then ''
        mkdir -p $out/Applications
        cp -r *.app $out/Applications/

        mkdir -p $out/bin
        ln -s "$out/Applications/"*.app/Contents/MacOS/git-credential-copilot "$out"/bin/git-credential-copilot
        ln -s "$out/Applications/"*.app/Contents/MacOS/github "$out"/bin/github-copilot-app
      '' else ''
        mkdir -p $out/bin $out/share $out/lib

        cp -r usr/share/* $out/share/
        cp -r usr/lib/* $out/lib/

        # `github` is too generic a name for a PATH entry.
        mv usr/bin/github $out/bin/github-copilot-app
        cp usr/bin/git-credential-copilot $out/bin/

        # libfoundry_local.so asks for libonnxruntime.so.1 but the package ships
        # the library unversioned; $ORIGIN is in its RPATH, so a symlink resolves it.
        ln -s libonnxruntime.so "$out/lib/GitHub Copilot/libonnxruntime.so.1"

        substituteInPlace $out/share/applications/*.desktop \
          --replace-fail "Exec=github" "Exec=github-copilot-app" \
          --replace-fail "StartupWMClass=github" "StartupWMClass=github-copilot-app"
      ''
    ) + ''
      runHook postInstall
    '';

    passthru = { inherit sources; };

    meta = {
      description = "Agent-native desktop experience for GitHub repositories";
      homepage = "https://github.com/github/app";
      license = lib.licenses.unfree;
      mainProgram = "github-copilot-app";
      platforms = lib.attrNames sources;
      sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    };
  };
}
