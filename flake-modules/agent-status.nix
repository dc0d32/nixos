# agent-status — workspaces and AI-agent state for tmux (Linux/macOS) and psmux (Windows).
#
# Why: with several Copilot sessions running across projects you want to see, at a glance, which
# workspace needs you, which agent is working, which is waiting on background tasks, and which has
# finished. herdr does this, but tmux (and psmux on Windows) is the multiplexer in daily use, so this
# brings the same idea to it. A workspace is a tmux session you name yourself, not a folder.
#
# How (all in flake-modules/agent-status/agent-status.py, one file shared by every platform):
#   - A Copilot hook (sessionStart / sessionEnd) records which pane runs which session id and the
#     command line that launched it.
#   - A daemon started from the multiplexer config reads each such pane's screen with herdr's Copilot
#     rules and writes the status bar: a workspace row (only while there are two or more workspaces),
#     a window row, and a summary, all through multiplexer options and formats.
#   - `prefix w` workspace switcher, `prefix a` jump to the next agent that needs you,
#     `prefix N` new workspace, `prefix M` move window to another workspace.
#   - The daemon keeps a snapshot of what is open; on a fresh server after a crash or reboot (not after you closed
#     things on purpose) it restores workspaces,
#     windows, panes and folders, and re-launches each Copilot pane with its original command line,
#     `--resume` removed and `--resume=<session id>` added.
# The Windows side (flake-modules/windows) deploys the same script and runs it through `uv`.
#
# Retire when: Copilot CLI exposes its own agent status to multiplexers (OSC 7501), or the
#   multiplexer is no longer tmux/psmux.
{ lib, ... }:
let
  script = ./agent-status/agent-status.py;

  # Copilot hook file. `commands` carries one command prefix per shell family; the event name is
  # appended. Only the families given are written.
  hookFile = commands: builtins.toJSON {
    version = 1;
    hooks = lib.genAttrs [ "sessionStart" "sessionEnd" ] (event: [
      ({ type = "command"; timeoutSec = 20; }
        // lib.optionalAttrs (commands ? bash) { bash = "${commands.bash} ${event}"; }
        // lib.optionalAttrs (commands ? powershell) { powershell = "${commands.powershell} ${event}"; })
    ]);
  };

  # Multiplexer config, identical for tmux and psmux. `cmd` runs the script from the multiplexer's shell.
  tmuxBlock = cmd: ''
    # --- agent-status: workspaces, agent state, layout restore ---
    set -gq @agent_summary ""
    set -gq menu-style "bg=colour235,fg=colour250"
    set -gq menu-selected-style "bg=colour39,fg=colour232,bold"
    set -gq menu-border-style "fg=colour39"
    set -gq menu-border-lines rounded
    bind w run-shell '${cmd} menu switch "#{client_name}" "#{session_name}" "#{window_id}"'
    bind M run-shell '${cmd} menu move "#{client_name}" "#{session_name}" "#{window_id}"'
    bind a run-shell '${cmd} next "#{session_name}" "#{pane_id}"'
    # Previous / next workspace in the order of the top row (tmux's own ( and ) go by name instead).
    bind ( run-shell '${cmd} workspace -1 "#{client_name}" "#{session_name}"'
    bind ) run-shell '${cmd} workspace 1 "#{client_name}" "#{session_name}"'
    # %1, not %%: tmux substitutes only the first %% in a template.
    bind N command-prompt -p "new workspace:" "new-session -d -s '%1' ; switch-client -t '%1'"
    bind C-s run-shell '${cmd} save'
    bind C-r run-shell '${cmd} restore'
    run-shell -b '${cmd} daemon'
    # Closing the last workspace on purpose (or kill-server) marks the snapshot so it is not restored.
    # Synchronous run-shell: a background job would be killed as the server exits. The command comes from
    # an option so its quotes (PowerShell paths on Windows) never meet the hook's own quoting.
    set -g @agent_status_cmd '${cmd}'
    set-hook -g session-closed 'run-shell "#{@agent_status_cmd} closed"'
  '';
in
{
  flake.lib.agentStatus = { inherit script hookFile tmuxBlock; };

  flake.modules.homeManager.agent-status = { config, pkgs, ... }:
    let
      pkg = pkgs.writers.writePython3Bin "agent-status"
        {
          libraries = [ pkgs.python3Packages.psutil ];
          doCheck = false;
        }
        (builtins.readFile script);
      bin = "${pkg}/bin/agent-status";
    in
    {
      home.packages = [ pkg ];
      home.file.".copilot/hooks/agent-status.json".text = hookFile { bash = "${bin} hook"; };
      programs.tmux.extraConfig = lib.mkAfter (tmuxBlock bin);

      # The shell saves the line it is about to run for the pane. A wrapper that exec()s copilot leaves
      # only `node /nix/store/...` as the process command line, and that store path is gone after the next
      # garbage collection; the typed line (`mywrapper cp --k1`) is what restore needs.
      programs.zsh.initContent = lib.mkIf config.programs.zsh.enable (lib.mkAfter ''
        if [[ -n $TMUX_PANE ]]; then
          _agent_status_typed() {
            local d=''${XDG_STATE_HOME:-$HOME/.local/state}/agent-status/typed
            [[ -d $d ]] || mkdir -p $d
            print -r -- "$1" >| "$d/''${''${TMUX%%,*}:t}_''${TMUX_PANE#%}"
          }
          autoload -Uz add-zsh-hook
          add-zsh-hook preexec _agent_status_typed
        fi
      '');
    };
}
