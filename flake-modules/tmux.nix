# tmux — terminal multiplexer config (vi keys, mouse on, sane history,
# 256-color/truecolor passthrough, Mod+|/Mod+- splits, PageUp scrollback,
# and a tasteful minimal status bar).
#
# The portable subset (QOL binds + status bar — everything that also works
# on native Windows) is published as `flake.lib.tmuxPortableConfig` and
# consumed by flake-modules/windows for psmux, so the two configs can't
# drift. Linux-only lines (terminfo truecolor, the alternate-screen PageUp
# passthrough) and the per-platform reload path stay in their own module.
#
# No host-supplied data; identical config across hosts that want tmux.
#
# Retire when: tmux is dropped from the daily workflow, or replaced by
#   a different multiplexer (e.g. zellij, screen) on every host that
#   imports it.
let
  # Shared with psmux on Windows. Only plain settings/binds that psmux
  # implements natively — no format conditionals, no `send -X`, no
  # terminfo. Colours: colour39 accent (active pane / current window /
  # session), colour245 muted text, colour238 separators, colour232 near
  # black for the current-window label on the accent background.
  tmuxPortableConfig = ''
    # --- Quality-of-life binds (portable: tmux + psmux) ---
    set -g focus-events on
    set -g display-time 1500

    # New splits and windows inherit the current pane's working directory.
    bind | split-window -h -c "#{pane_current_path}"
    bind - split-window -v -c "#{pane_current_path}"
    bind c new-window -c "#{pane_current_path}"

    # Vim-style pane navigation (prefix then h/j/k/l).
    bind h select-pane -L
    bind j select-pane -D
    bind k select-pane -U
    bind l select-pane -R

    # Repeatable pane resize (prefix then H/J/K/L, repeat within repeat-time).
    bind -r H resize-pane -L 5
    bind -r J resize-pane -D 5
    bind -r K resize-pane -U 5
    bind -r L resize-pane -R 5

    # --- Status bar (informative, rounded, RDP-readable, not gaudy) ---
    # Nerd Font powerline caps round the two identity anchors: the session
    # pill (left) and the current-window pill. Exactly one bright pill =
    # "you are here", so it stays legible through remote-desktop colour
    # compression. Everything else is muted text on a defined dark bar
    # (colour235), which RDP renders more consistently than a transparent
    # one. Icons are core Font Awesome glyphs, present in every Nerd Font.
    set -g status-interval 5
    set -g status-justify left
    set -g status-style "bg=colour235,fg=colour250"
    # Left: session pill (muted teal — identity, not alarm).
    set -g status-left "#[fg=colour31,bg=colour235]#[fg=colour232,bg=colour31,bold] #S #[fg=colour31,bg=colour235]#[default] "
    set -g status-left-length 40
    # Windows: the current one is the only bright rounded pill.
    setw -g window-status-separator " "
    setw -g window-status-format "#[fg=colour245,bg=colour235] #I:#W "
    setw -g window-status-current-format "#[fg=colour39,bg=colour235]#[fg=colour232,bg=colour39,bold] #I:#W #[fg=colour39,bg=colour235]#[default]"
    # Right: agent summary (flake-modules/agent-status.nix; empty without agents) · dir slug · machine · short date + time (minute in accent).
    set -g status-right "#{@agent_summary}#[fg=colour245] #{b:pane_current_path}  #[fg=colour109,bold] #H  #[fg=colour250] %a %d %b #[fg=colour39,bold]%H:%M "
    set -g status-right-length 70
    set -g pane-border-style "fg=colour238"
    set -g pane-active-border-style "fg=colour39"
  '';
in
{
  flake.lib.tmuxPortableConfig = tmuxPortableConfig;

  flake.modules.homeManager.tmux = { config, lib, pkgs, ... }: {
    # tmux reads its config only when the server starts, so `home-manager switch` alone never reaches a
    # running tmux. Re-source it into the running default server right after the files are written.
    # A server from an older tmux than this package refuses (protocol mismatch) and is simply skipped. After
    # that, the agent-status daemon reloads on later config changes by itself (psmux included).
    home.activation.reloadTmux = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      # Only the default server: it is the one that loads this file. Other servers (`tmux -L name`, `-f other.conf`) belong
      # to something else and must not be handed this config.
      socket="''${TMUX_TMPDIR:-/tmp}/tmux-$(${pkgs.coreutils}/bin/id -u)/default"
      if [ -S "$socket" ]; then
        $DRY_RUN_CMD ${config.programs.tmux.package}/bin/tmux -S "$socket" \
          source-file ${config.xdg.configHome}/tmux/tmux.conf >/dev/null 2>&1 || true
      fi
    '';

    programs.tmux = {
      enable = true;
      terminal = "tmux-256color";
      baseIndex = 1;
      keyMode = "vi";
      mouse = true;
      escapeTime = 10;
      historyLimit = 100000;
      extraConfig = ''
        set -g renumber-windows on
        # keyMode = "vi" above also makes the command prompt (rename, new workspace, `:`) vi-style, where Esc
        # only leaves insert mode and never cancels (Ctrl-c does). Emacs keys there, so Esc backs out;
        # copy-mode keeps vi keys (mode-keys).
        set -g status-keys emacs

        # Closing the last window of a workspace (session) moves the client to another workspace, the most
        # recently used one, instead of detaching. The last workspace still exits. Not in the portable block:
        # psmux runs one server per session and has no such option.
        set -g detach-on-destroy off
        # Reset first: this file is re-sourced into a running server, and -a/-as would otherwise add the same
        # entries again on every reload.
        set -su terminal-overrides
        set -su terminal-features
        set -ga terminal-overrides ",*256col*:Tc"
        # kitty's TERM (xterm-kitty) has no "256col" in it, so say truecolor explicitly.
        set -ga terminal-overrides ",xterm-kitty:Tc"

        # Extended keys (kitty keyboard protocol / CSI u). Without this tmux
        # collapses Ctrl+I into Tab, Ctrl+M into Enter, drops Ctrl+Shift+<key>,
        # Ctrl+Enter, Shift+Enter and friends, so editors and TUIs inside tmux
        # never see them even when the outer terminal (kitty, alacritty >= 0.13)
        # sends them. `extkeys` tells tmux the outer terminal can do it;
        # `csi-u` is the encoding it hands to apps inside (the xterm default
        # confuses apps that speak the kitty protocol). TERM is xterm-kitty,
        # alacritty or xterm-256color, so match xterm* and alacritty*.
        # Not in the portable block above: psmux (Windows) does not implement
        # these options.
        set -s extended-keys on
        set -s extended-keys-format csi-u
        set -as terminal-features 'xterm*:extkeys'
        set -as terminal-features 'alacritty*:extkeys'

        ${tmuxPortableConfig}
        # Reload this config in place (prefix r).
        bind r source-file ~/.config/tmux/tmux.conf \; display "config reloaded"

        # PageUp enters copy-mode and scrolls back one page (vi copy-mode
        # then handles further PageUp/PageDown). Inside a full-screen app
        # on the alternate screen (less, vim, htop) the key is passed
        # through so the app pages instead. `copy-mode -eu` = enter
        # copy-mode, page up, and auto-exit when scrolled back to bottom.
        bind -n PageUp if-shell -F "#{alternate_on}" "send-keys PageUp" "copy-mode -eu"
      '';
    };
  };
}
