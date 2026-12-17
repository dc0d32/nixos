# Copilot settings, layered: flake defaults + a per-machine overlay (Windows).
#
# Why: Copilot CLI and the GitHub Copilot desktop app share ~/.copilot/settings.json and rewrite it
# themselves (`/settings`, the app's UI, herdr's hook installer). Nix cannot own that file outright:
# a read-only link breaks the tools, and an overwrite loses what they wrote. So hm_win runs
# flake-modules/copilot-settings/copilot-settings.py, which writes settings.json as
#   defaults (this file) + overlay (a file on the machine that no deploy overwrites)
# and folds anything the tools changed into the overlay first. See the script's header for the rules.
#
# Only Windows uses it for now. Linux and macOS can keep settings.json by hand; to bring them in, run
# the script from a home-manager activation step with the same defaults file.
#
# Defaults hold only settings every machine should share. Keep them to keys the CLI documents: an
# unknown top-level key is listed under Problems in /settings. No model here: availability depends on
# the account and plan.
#
# Retire when: Copilot reads layered settings from a machine-level location natively, or Windows is
#   dropped from the fleet.
{
  flake.lib.copilotSettings = {
    script = ./copilot-settings/copilot-settings.py;

    defaults = {
      effortLevel = "high";
      footer = {
        showModelEffort = true;
        showDirectory = true;
        showBranch = true;
        showContextWindow = true;
        showQuota = true;
        showAiUsed = true;
        showAgent = true;
        showCodeChanges = true;
        showSandbox = true;
      };
    };
  };
}
