# AI assistant CLIs.
#
# These are user-scoped tools (they read user config from $XDG_CONFIG_HOME and
# auth tokens from the user's keyring), so they belong in home-manager rather
# than environment.systemPackages.
#
# - github-copilot-cli: `ghcs`/`ghce` shell suggestions, requires
#   `gh auth login` (handled by ./gh.nix) and `gh extension install
#   github/gh-copilot` on first use.
# - opencode: this very tool. Config lives at ~/.config/opencode/.
#
# Removed uv tools: graphifyy (2026-12-19) and graphrag (2026-12-19) are no longer installed. The
# activation entry below uninstalls them where an earlier switch put them (`uv tool uninstall`), and the
# Windows setup.ps1 does the same, from the shared list `flake.lib.aiUvToolsRetired`. Delete that list and
# the activation entry once every machine has switched once. Nothing here installs from PyPI any more,
# so a switch never needs PyPI (work WSL machines cannot reach it). uv itself comes from
# flake-modules/zsh.nix (Linux) / winget (Windows); the script calls it by its absolute store path.
# The activation runs only at real `home-manager switch` activation, never during `nix build`.
#
# API keys (OPENAI_API_KEY, ANTHROPIC_API_KEY, etc) are NOT installed here.
# These tools authenticate via gh (`gh auth login`) or read keys from the
# user's shell environment / app keystores. There is no secrets framework
# in this repo today (see AGENTS.md); export keys from ~/.zshenv or a
# similar untracked dotfile until a secrets module is wired.
#
# Retire when: neither github-copilot-cli nor opencode is
#   part of the daily workflow, or they are replaced by a different AI CLI
#   surface (e.g. a single editor-integrated assistant).
let
  # Removed uv tools, uninstalled if still present (see the header); also read by flake-modules/windows/windows.nix.
  aiUvToolsRetired = [
    "graphifyy" # the `graphify` AI-agent memory layer
    "graphrag" # Microsoft GraphRAG
  ];
in
{
  flake.lib.aiUvToolsRetired = aiUvToolsRetired;

  flake.modules.homeManager.ai-cli = { pkgs, lib, config, ... }:
    let
      # uv installs tool executables into its default user bin dir; surface
      # it on PATH (zsh's login env doesn't include it by default).
      localBin = "${config.home.homeDirectory}/.local/bin";
    in
    {
      home.packages = with pkgs; [
        github-copilot-cli
        opencode
      ];

      home.sessionPath = [ localBin ];

      # Publish app state even through wsl.exe, whose foreground process hides Copilot.
      # No markers in pipes, subshell/background jobs, or tmux's outer pane.
      # Calls the nix package by store path, not `command copilot`: under WSL
      # the Windows PATH (interop) can sort ahead of ~/.nix-profile/bin and
      # shadow it with an older npm/VS Code copy (seen: 0.0.365 vs 1.0.x).
      programs.zsh.initContent = ''
        copilot() {
          local exit_code=0 mark_pane=0
          if (( ZSH_SUBSHELL == 0 )) && [[ -t 0 && -t 1 && -z "''${TMUX:-}" ]]; then
            printf '\033]1337;SetUserVar=nix_copilot=MQ==\007'
            mark_pane=1
          fi
          {
            ${pkgs.github-copilot-cli}/bin/copilot "$@"
            exit_code=$?
          } always {
            if (( mark_pane )); then
              printf '\033]1337;SetUserVar=nix_copilot=MA==\007'
            fi
          }
          return "$exit_code"
        }
      '';

      home.activation.aiUvToolsRetired = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        uv=${pkgs.uv}/bin/uv
        installed="$("$uv" tool list 2>/dev/null || true)"
        for tool in ${lib.escapeShellArgs aiUvToolsRetired}; do
          if printf '%s\n' "$installed" | ${pkgs.gnugrep}/bin/grep -q "^$tool "; then
            verboseEcho "ai-cli: uninstalling retired uv tool '$tool'"
            $DRY_RUN_CMD "$uv" tool uninstall "$tool" \
              || warnEcho "ai-cli: 'uv tool uninstall $tool' failed; run it by hand."
          fi
        done
      '';
    };
}
