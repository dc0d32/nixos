# GitHub Copilot desktop app (github/app): the agent-native control centre
# for parallel Copilot sessions, pull requests and reviews. A GUI companion
# to the Copilot CLI that ai-cli.nix installs.
#
# The package comes from overlays/github-copilot-app.nix (Linux .deb,
# macOS .dmg). Windows installs it through winget instead
# (`GitHub.CopilotApp`, see flake-modules/windows/windows.nix). The WSL hosts
# do not import this module: they are headless and the Windows copy serves
# the same repositories.
#
# On Linux the app logs in through a Secret Service (the libsecret D-Bus
# API); flake-modules/keyring.nix provides one on the workstation hosts.
# Its state lives under the Tauri identifier `com.github.githubapp`, which
# flake-modules/impermanence.nix persists.
#
# Retire when: the app is dropped from the daily workflow (delete this file
#   and its imports in bundles/home-desktop.nix and hosts/pb-mb.nix).
{
  flake.modules.homeManager.github-copilot-app = { pkgs, ... }: {
    home.packages = [ pkgs.github-copilot-app ];
  };
}
