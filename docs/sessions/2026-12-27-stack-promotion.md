# Two-key deployment for compose stacks: `homelab.stackPromotion` (2026-12-27)

## Why

`flake-modules/homelab/stacks.nix` turns each registry entry into a `stack-<name>` systemd oneshot: `ExecStartPre` installs the
generation's compose files into the stack's directory, `ExecStart` runs `docker compose up -d`, `ExecStop` runs `docker compose down`.
The unit text contains the store path of the compose file, so any change to a stack's files changes the unit, and NixOS's default is to
restart a changed unit when a generation is applied.

Net effect (shown by comparing the unit files of two generations, and by the control machine in the rehearsal below): **applying a
generation recreates every app whose compose file changed, on whatever image version the file names.** Merging a pull request that bumps
an image therefore "deploys" at the next apply, with no separate decision, even for apps with databases whose upgrades cannot be undone.
The operator's fear was exactly that: approving an upgrade proposal blindly and having it take services down.

## What it does

New option `homelab.stackPromotion.enable` (default `false`; with it off every host's system derivation is byte-identical to before,
checked for the three real homelab hosts). When on:

- **Apply stages, it does not deploy.** A separate `stack-stage-<name>` unit, restarted on every apply, copies the generation's files
  (the `configDir` tree or the `composeSrc` file) into `<composeDir>/.next`. The stack unit has `restartIfChanged = false` and
  `stopIfChanged = false`, so a running app is never touched. The stack unit only `Wants=` and is ordered `After=` the stage unit
  (never `Requires=`: a restart of a required unit propagates to its dependants).
- **A restart or a reboot keeps the approved files.** The stack unit runs `docker compose up -d` from the live files, not from `.next`.
  On a fresh host (no compose file yet) the stage unit also takes the generation's files as the live ones, so bootstrap is unchanged.
- **Promotion is deliberate.** `sudo stack-pending` lists apps with files waiting. `sudo stack-promote <app>` shows the diff, asks the
  operator to type the app name, keeps the previous files in `<composeDir>/.prev/<timestamp>/`, copies the new files in, and runs
  `systemctl reload stack-<app>` (`ExecReload` = `docker compose up -d --remove-orphans`, which recreates only the containers whose
  configuration changed, without `down`). If a file cannot be written (for example it is locked with `chattr +i`) it undoes the copies
  and restarts nothing. `sudo stack-rollback <app>` restores the newest saved files and reloads. `--yes` skips the prompt.

## Rehearsal

`packages.x86_64-linux.stack-promotion-test` (`flake-modules/homelab/stacks-test.nix`) is a NixOS VM test with a toy app (two local
images, v1 and v2, loaded without a registry). It is a package, not a flake check, because it needs KVM:
`nix build .#packages.x86_64-linux.stack-promotion-test` on a host with the `kvm`/`nixos-test` system features. Three machines:

- `legacy` (promotion off): applying a generation whose compose file changed recreates the app on v2 (today's behaviour, the risk).
- `machine` (promotion on): the same apply leaves the container untouched (same start time, still v1); the live file is v1 and
  `.next` holds v2; `stack-pending` lists it; a restart of the unit keeps v1; `stack-promote` with a wrong confirmation changes nothing,
  with the right one recreates the app on v2; `stack-rollback` returns to v1.
- `enabling` (starts with promotion off): **one apply that turns promotion on and changes the files at the same time restarts
  nothing.** This is the first-rollout case, because NixOS reads the restart policy from the NEW unit file.

All seven checks passed on 2026-12-27. The first run found a real flaw (nothing refreshed `.next` when the stack unit was no longer
restarted at apply), which is why staging has its own unit.

## Not covered, and cautions

- The test covers the `configDir` payload; the `composeSrc` single-file payload shares the same copy helper but is not exercised.
- Reboot ordering (stage before stack) is exercised by the initial boot of each VM (fresh host) and by a unit restart, not by a reboot
  into a changed generation.
- Files removed from a `configDir` tree are not removed from the live directory (same as before this option).
- Apps with their own bespoke guard (Immich: an immutable runtime compose file plus a fail-closed check) keep it: the stage unit only
  writes `.next`, and `stack-promote` refuses to overwrite an immutable file.
- Only compose stacks are covered. Anything else that restarts on apply (microVMs, Caddy, ordinary services) behaves as before.
- Observation, not changed: the module's assertion reads `(exposed == { } && edgeExposed == { }) -> (domain != "")`, which demands a
  domain precisely when nothing is exposed; real hosts always set one, the test sets one to satisfy it. It looks inverted.

## Enabling it on a host (not done)

Set `homelab.stackPromotion.enable = true;` in the host bridge. Before the first real apply, run `switch-to-configuration dry-activate`
on the host and confirm it lists no `stack-*` restart; expect new `stack-stage-*` units to start. After it, every pending change shows up
in `stack-pending` instead of going live.

Retire when stacks move to an orchestrator that owns rollout (the module's own retirement condition) or if a better gate replaces it.
