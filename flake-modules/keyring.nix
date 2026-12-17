# Secret Service (gnome-keyring) for the graphical workstations.
#
# Why it exists: GUI apps that store a login (the GitHub Copilot desktop app
# talks to the libsecret D-Bus API) need something answering at
# org.freedesktop.secrets. The niri sessions here have no GNOME session to
# start one, so without this such an app either cannot sign in or cannot
# remember that it did. ~/.local/share/keyrings is already persisted by
# impermanence.nix.
#
# `security.pam.services.ly.enableGnomeKeyring` unlocks (and on first login
# creates) the "login" keyring with the login password, so nothing prompts.
# A fingerprint-only unlock cannot do that: the first password login after
# boot is what opens the keyring.
#
# Retire when: no graphical host runs an app that needs a Secret Service,
#   or ly is replaced by a display manager that already starts one.
{
  flake.modules.nixos.keyring = {
    services.gnome.gnome-keyring.enable = true;
    security.pam.services.ly.enableGnomeKeyring = true;
  };
}
