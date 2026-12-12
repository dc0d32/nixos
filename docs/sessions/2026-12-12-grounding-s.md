# 2026-12-12 Grounding `s`: Lock in the controller plus a local zero budget

## Ask
`s` is grounded for now. Make sure the laptop cannot be taken offline to fall back to the default budget.

## Two layers
1. **Controller Lock (done live, no deploy).** `POST /lock user=s` on the timekpr controller (ursa :8780, parent basic auth) set `s` to locked, no end
   time: `remaining: 0`, `locked: true`. It reaches any host that reports to the controller and survives midnight and reboots. Lift it with Unlock on
   the dashboard. The budget policy itself is one shared value for `m` and `s`, so zeroing it would have grounded both.
2. **Local zero budget (this change, ships with the next update of each kid host).** New option `timekpr.users.<u>.grounded` in
   `flake-modules/timekpr.nix`: when true, `LIMITS_PER_WEEKDAYS`, `LIMIT_PER_WEEK` and `LIMIT_PER_MONTH` are written as zero (the header line says GROUNDED).
   Upstream (`server/user/userdata.py`): time left = limit minus spent, floored at zero, so a zero limit means no time on any day and the daemon locks the
   session per `lockoutType` (`lock` here). Zero is accepted by the config parser (no range check on `LIMITS_PER_WEEKDAYS`). The list of grounded
   kids is `flake.lib.kidGrounded` (now `[ "s" ]`) in `kid-hm.nix`; `flake.lib.kidTimekprFor user` adds `grounded = true` to the shared policy for those
   users; `pb-t480` and `m-pc` use `lib.genAttrs kidUsers config.flake.lib.kidTimekprFor`.

## Checked
Built the seed configs (`timekpr-seed-config`) for pb-t480 on Andromeda, before and after: `m`'s seed has the identical store path (unchanged, no
re-seed of `m`); `s`'s seed is `LIMITS_PER_WEEKDAYS = 0;0;0;0;0;0;0`, `LIMIT_PER_WEEK = 0`, `LIMIT_PER_MONTH = 0`. Evaluated both hosts: `m-pc` has `m` only
(grounded false), `pb-t480` has `m` false and `s` true. `timekpr-seed-config` re-copies a user's file when the declared seed changes, so the zero
config lands on the next switch of the host (the auto-update does that); runtime `timekpra` edits on `s` are overwritten at that point.

## Lifting it later
Remove `"s"` from `flake.lib.kidGrounded`, push, let the laptop update, and press Unlock for `s` in the controller. Doing only the Unlock leaves the
local zero in place: the sync agent clamps what the controller can grant to `limit_today + maxExtraMinutes`, so `s` would get at most the small
"extra" allowance, not the day's budget.

## Not covered
A laptop that never updates again (the local file stays as it was), and anything that is not the timekpr daemon (a boot from a live USB, another
account). The controller's own budget for `s` in `homelab/nix/hosts/ursa.nix` is unchanged; Lock zeroes the remaining time there.
