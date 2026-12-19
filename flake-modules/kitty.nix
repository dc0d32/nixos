# kitty — GPU terminal with the kitty keyboard protocol and the kitty graphics protocol.
#
# Why this exists: it replaces alacritty on the Linux desktops and is added on macOS (2026-12-12).
# Alacritty speaks the keyboard protocol but has no graphics protocol at all, so no inline images and no
# diagrams (see overlays/mermaid-ascii.nix, which exists because of that). kitty has both, and is the one
# terminal in this repo that is native on Linux and macOS. kitty has no official Windows build, so Windows uses
# Windows Terminal styled to match (flake.lib.kittyLook below feeds flake-modules/windows/windows.nix).
#
# Pattern A: hosts opt in by importing this module (home-desktop and home-kid bundles on Linux, pb-mb on macOS).
#
# Settings are chosen to match what the alacritty module did: same font and size, 8 px padding, beam
# cursor, 100k lines of scrollback, no window decorations on Linux (niri draws none). Plain PageUp/PageDown
# scroll the scrollback at the prompt; kitty only applies the scroll actions on the main screen, so inside
# full-screen apps (less, vim, htop, tmux) the keys pass through, which is the behaviour the alacritty
# bindings spelled out by hand. The frosted-glass look comes from niri's window rule (app-id `kitty`).
#
# SSH: kitty sets TERM=xterm-kitty, and hosts without that terminfo entry complain ("unknown terminal
# type"). zsh.nix aliases `ssh` to `kitten ssh` inside kitty, which installs the entry on the remote side.
#
# Retire when: kitty is dropped for another terminal, or no host in the repo wants a GUI terminal.
{ ... }:
let
  # The look, in one place. kitty on Linux/macOS reads it below; the native-Windows generator
  # (flake-modules/windows/windows.nix) turns the same values into the Windows Terminal profile, so the
  # terminals match. The colours are kitty's built-in defaults (checked against kitty 0.51.1,
  # kitty/options/definition.py), written out so Windows Terminal, which has no such defaults, can copy them.
  look = {
    padding = 8;
    fontSize = 14;
    # Frosted glass, 85%: macOS kitty does it itself (below); on Linux niri applies it to kitty's window
    # (flake-modules/niri/window-rules.nix) so kitty stays opaque there; Windows Terminal reads it too.
    opacityPercent = 85;
    colors = {
      background = "#000000";
      foreground = "#dddddd";
      cursor = "#cccccc";
      selection_background = "#fffacd";
      selection_foreground = "#000000";
      # ANSI 0-15: black red green yellow blue magenta cyan white, then the bright row.
      palette = [
        "#000000"
        "#cc0403"
        "#19cb00"
        "#cecb00"
        "#0d73cc"
        "#cb1ed1"
        "#0dcdcd"
        "#dddddd"
        "#767676"
        "#f2201f"
        "#23fd00"
        "#fffd00"
        "#1a8fff"
        "#fd28ff"
        "#14ffff"
        "#ffffff"
      ];
    };
  };
in
{
  flake.lib.kittyLook = look;

  flake.modules.homeManager.kitty = { lib, pkgs, ... }:
    let
      inherit (pkgs.stdenv.hostPlatform) isDarwin;
    in
    {
      programs.kitty = {
        enable = true;
        font = {
          # The "... Nerd Font Mono" family, not the bare family: the non-Mono patched family keeps the Nerd
          # glyphs at their original (often 1.5-2x) advance width, which overlaps adjacent cells.
          name = "FantasqueSansM Nerd Font Mono";
          # Shared with the Windows Terminal profile through kittyLook.
          size = look.fontSize;
        };
        settings = {
          window_padding_width = look.padding;
          inherit (look.colors) background foreground cursor selection_background selection_foreground;
          cursor_shape = "beam";
          cursor_blink_interval = 0;
          scrollback_lines = 100000;
          confirm_os_window_close = 0;
          enable_audio_bell = false;
          update_check_interval = 0;
          # No remote control: nothing here needs it, and it lets any program in the terminal drive kitty.
          allow_remote_control = "no";
        } // lib.listToAttrs (lib.imap0 (i: c: lib.nameValuePair "color${toString i}" c) look.colors.palette)
        // lib.optionalAttrs (!isDarwin) {
          hide_window_decorations = "yes";
        } // lib.optionalAttrs isDarwin {
          # Left Option is Alt/Meta (shell word movement, tmux, vim); the right one keeps composing
          # characters (accents, symbols).
          macos_option_as_alt = "left";
          macos_quit_when_last_window_closed = "yes";
          background_opacity = look.opacityPercent / 100.0;
          background_blur = 20;
        };
        keybindings = {
          "page_up" = "scroll_page_up";
          "page_down" = "scroll_page_down";
        };
      };
    };
}
