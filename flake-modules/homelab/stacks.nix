# stacks.nix — placement + expose engine for homelab docker stacks.
#
# Why this exists:
#   Turns the declarative registry (stacks-registry.nix) + a per-host
#   placement list into (1) a systemd `stack-<name>` oneshot that
#   `docker compose up -d`s each stack on this host, and (2) native Caddy
#   vhosts generated from each stack's expose metadata
#   (`none | lan | public`). Moving a service between nodes = move its line
#   between host bridges; making it public = flip `expose` (plus the
#   external port-forward + DNS record, which live at the gateway/Cloudflare).
#
# Compose stacks stay external files (existing repo decision); this only
# wires the OS around them. authentik forward-auth enforcement is added in
# P1 when the authentik endpoint exists.
#
# Inert until `homelab.stacks` is non-empty.
#
# Retire when: Nomad takes over scheduling (it would consume the registry
#   and this static compose-up/vhost generation goes away).
{ ... }:
{
  flake.modules.nixos.stacks = { config, lib, pkgs, ... }:
    let
      cfg = config.homelab.stacks;
      registry = config.homelab.registry;
      domain = config.homelab.domain;
      compose = "${pkgs.docker-compose}/bin/docker-compose";
      promote = config.homelab.stackPromotion.enable;

      # Shared by the three operator commands below: the staged files that differ from the live ones.
      stackLib = ''
        waiting_files() {
          local dir="$1" f rel
          [ -d "$dir/.next" ] || return 0
          while IFS= read -r -d "" f; do
            rel="''${f#"$dir"/.next/}"
            if [ ! -e "$dir/$rel" ] || ! cmp -s "$f" "$dir/$rel"; then printf '%s\n' "$rel"; fi
          done < <(find "$dir/.next" -type f -print0)
        }
        need_root() { [ "$(id -u)" = 0 ] || { echo "run this with sudo"; exit 1; }; }
        stack_field() { jq -r --arg n "$1" --arg f "$2" '.[] | select(.name == $n) | .[$f]' /etc/homelab/stacks.json; }
      '';
      stackToolInputs = [ pkgs.coreutils pkgs.diffutils pkgs.findutils pkgs.jq pkgs.systemd ];
      stack-pending = pkgs.writeShellApplication {
        name = "stack-pending";
        runtimeInputs = stackToolInputs;
        text = ''
          ${stackLib}
          found=0
          while IFS= read -r row; do
            name=$(jq -r .name <<<"$row"); dir=$(jq -r .dir <<<"$row")
            mapfile -t files < <(waiting_files "$dir")
            if [ "''${#files[@]}" -gt 0 ]; then
              found=1
              echo "$name: ''${#files[@]} file(s) waiting: ''${files[*]}"
            fi
          done < <(jq -c '.[]' /etc/homelab/stacks.json)
          [ "$found" = 1 ] || echo "No app has changes waiting."
        '';
      };
      stack-promote = pkgs.writeShellApplication {
        name = "stack-promote";
        runtimeInputs = stackToolInputs;
        text = ''
          ${stackLib}
          name="''${1:-}"; yes="''${2:-}"
          [ -n "$name" ] || { echo "usage: sudo stack-promote <app> [--yes]"; exit 2; }
          need_root
          dir=$(stack_field "$name" dir); unit=$(stack_field "$name" unit)
          [ -n "$dir" ] || { echo "unknown app: $name"; exit 1; }
          mapfile -t changed < <(waiting_files "$dir")
          [ "''${#changed[@]}" -gt 0 ] || { echo "Nothing is waiting for $name."; exit 0; }
          echo "=== $name: changes waiting (running files -> new files)"
          for rel in "''${changed[@]}"; do
            echo "--- $rel"
            if [ -e "$dir/$rel" ]; then diff -u "$dir/$rel" "$dir/.next/$rel" || true; else echo "(new file)"; fi
          done
          if [ "$yes" != "--yes" ]; then
            echo
            echo "This recreates the containers of $name that these changes touch (docker compose up -d)."
            echo "Before you go on: is the backup or snapshot this app needs taken, and are its release notes read?"
            read -r -p "Type the app name ($name) to go on; anything else cancels: " answer
            [ "$answer" = "$name" ] || { echo "Cancelled. Nothing changed."; exit 1; }
          fi
          prev="$dir/.prev/$(date +%Y%m%dT%H%M%S)"
          mkdir -p "$prev"
          copied=()
          undo() {
            for r in "''${copied[@]}"; do
              if [ -e "$prev/$r" ]; then cp -a "$prev/$r" "$dir/$r"; else rm -f "$dir/$r"; fi
            done
          }
          for rel in "''${changed[@]}"; do
            if [ -e "$dir/$rel" ]; then mkdir -p "$prev/$(dirname "$rel")"; cp -a "$dir/$rel" "$prev/$rel"; fi
            mkdir -p "$dir/$(dirname "$rel")"
            if cp --no-preserve=ownership "$dir/.next/$rel" "$dir/$rel"; then
              copied+=("$rel")
            else
              echo "Could not write $dir/$rel (locked with chattr +i?). Undoing; nothing was restarted."
              undo
              exit 1
            fi
          done
          echo "Promoted. Recreating the changed containers ($unit reload)."
          systemctl reload "$unit"
          echo "Done. If $name misbehaves: sudo stack-rollback $name"
        '';
      };
      stack-rollback = pkgs.writeShellApplication {
        name = "stack-rollback";
        runtimeInputs = stackToolInputs;
        text = ''
          ${stackLib}
          name="''${1:-}"
          [ -n "$name" ] || { echo "usage: sudo stack-rollback <app>"; exit 2; }
          need_root
          dir=$(stack_field "$name" dir); unit=$(stack_field "$name" unit)
          [ -n "$dir" ] || { echo "unknown app: $name"; exit 1; }
          latest=$(find "$dir/.prev" -mindepth 1 -maxdepth 1 -type d ! -name '*.used' 2>/dev/null | sort | tail -n1)
          [ -n "$latest" ] || { echo "No earlier version is saved for $name."; exit 1; }
          echo "Restoring the files saved in $latest"
          (cd "$latest" && find . -type f -print0) | while IFS= read -r -d "" f; do cp -a "$latest/$f" "$dir/$f"; done
          mv "$latest" "$latest.used"
          systemctl reload "$unit"
          echo "Done. The previous files are back and the changed containers were recreated."
        '';
      };

      enabled = lib.filterAttrs (_: s: s.enable) cfg;
      # Only generate for stacks that actually have a registry entry; the
      # missing ones are reported by an assertion below (nicer than a raw
      # "attribute missing" eval error).
      valid = lib.filterAttrs (name: _: registry ? ${name}) enabled;
      resolve = name: s:
        let r = registry.${name};
        in {
          inherit (r) composeDir composeSrc configDir gitClone subdomain upstream tlsUpstream;
          expose = if s.expose != null then s.expose else r.exposeDefault;
          auth = if s.auth != null then s.auth else r.authDefault;
        };
      resolved = lib.mapAttrs resolve valid;
      exposed = lib.filterAttrs (_: r: r.expose != "none") resolved;
      # composeDir → git-tracked compose file / config dir / clone URL.
      srcByDir = lib.listToAttrs (lib.filter (x: x.value != null)
        (lib.mapAttrsToList (_: r: lib.nameValuePair r.composeDir r.composeSrc) resolved));
      dirByDir = lib.listToAttrs (lib.filter (x: x.value != null)
        (lib.mapAttrsToList (_: r: lib.nameValuePair r.composeDir r.configDir) resolved));
      cloneByDir = lib.listToAttrs (lib.filter (x: x.value != null)
        (lib.mapAttrsToList (_: r: lib.nameValuePair r.composeDir r.gitClone) resolved));

      # Edge proxies: vhosts on THIS host that reverse-proxy to a REMOTE
      # upstream (a service still hosted elsewhere, pre-migration). Same Caddy
      # treatment as a local stack, but no compose unit. `resolve`-shaped so
      # they flow through mkVhostConfig unchanged.
      edgeResolved = lib.mapAttrs
        (_name: e: {
          inherit (e) subdomain upstream tlsUpstream expose auth;
          composeDir = null;
        })
        config.homelab.edgeProxies;
      edgeExposed = lib.filterAttrs (_: r: r.expose != "none") edgeResolved;

      # authentik outpost address (for forward_auth). Falls back to the
      # conventional local port if the SSO stack isn't in the registry.
      authikUpstream =
        if registry ? authentik then registry.authentik.upstream else "127.0.0.1:9000";

      # The upstream reverse_proxy directive — https + skip-verify for
      # self-signed HTTPS upstreams (code-server), plain http otherwise.
      proxyDirective = r:
        if r.tlsUpstream then ''
          reverse_proxy https://${r.upstream} {
            transport http {
              tls_insecure_skip_verify
            }
          }''
        else "reverse_proxy ${r.upstream}";

      # LAN-only guard: 403 anything whose source isn't an RFC1918 client.
      # Defense-in-depth behind the gateway (which simply doesn't
      # port-forward lan vhosts) — a misconfigured forward can't expose them.
      lanGuard = ''
        @external not remote_ip private_ranges
        respond @external "Forbidden (LAN only)" 403
      '';

      # authentik forward-auth (the P0-deferred enforcement). Passes the
      # outpost path straight through, then gates every other request on the
      # authentik Caddy outpost and copies the identity headers upstream.
      authBlock = ''
        reverse_proxy /outpost.goauthentik.io/* ${authikUpstream}
        forward_auth ${authikUpstream} {
          uri /outpost.goauthentik.io/auth/caddy
          copy_headers X-Authentik-Username X-Authentik-Groups X-Authentik-Email X-Authentik-Name X-Authentik-Uid X-Authentik-Jwt X-Authentik-Meta-Jwks X-Authentik-Meta-Outpost X-Authentik-Meta-Provider X-Authentik-Meta-App X-Authentik-Meta-Version
        }
      '';

      # Compose one vhost body. When a guard/auth step is present the whole
      # thing is wrapped in `route { }` so directives run in written order
      # (Caddy's default directive ordering would otherwise reshuffle the
      # two reverse_proxy blocks around forward_auth).
      mkVhostConfig = r:
        let
          parts =
            lib.optional (r.expose == "lan") lanGuard
            ++ lib.optional (r.auth == "authentik") authBlock
            ++ [ (proxyDirective r) ];
          body = lib.concatStringsSep "\n" parts;
        in
        if (r.expose == "lan") || (r.auth == "authentik")
        then "route {\n${body}\n}"
        else body;
    in
    {
      options.homelab.stacks = lib.mkOption {
        default = { };
        description = ''
          Registry stacks that run on THIS host (placement), with optional
          per-host overrides. Key must match a `homelab.registry` entry.
        '';
        example = { immich.expose = "public"; plex = { }; };
        type = lib.types.attrsOf (lib.types.submodule (_: {
          options = {
            enable = lib.mkOption { type = lib.types.bool; default = true; };
            expose = lib.mkOption {
              type = lib.types.nullOr (lib.types.enum [ "none" "lan" "public" ]);
              default = null;
              description = "Override the registry exposeDefault.";
            };
            auth = lib.mkOption {
              type = lib.types.nullOr (lib.types.enum [ "none" "authentik" "basic" ]);
              default = null;
            };
          };
        }));
      };

      options.homelab.stackPromotion.enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Two-key deployment for the compose stacks. Off (the default): applying a generation installs each stack's new compose
          files and RESTARTS any stack whose files changed, so a new image version goes live at apply time. On: applying a
          generation only STAGES the new files in `<composeDir>/.next`; nothing is restarted, and a reboot or a manual restart
          keeps running the last approved files. A new version starts only when an operator runs `sudo stack-promote <app>`
          (shows the diff, asks for the app name as confirmation, keeps the previous files, then recreates just the containers
          that changed). `stack-pending` lists what is waiting and `stack-rollback <app>` returns to the previous files.
          On a fresh host, where nothing is live yet, the first start takes the generation's files as they are.
        '';
      };

      options.homelab.edgeProxies = lib.mkOption {
        default = { };
        description = ''
          Temporary edge vhosts on THIS host that reverse-proxy a hostname to
          a REMOTE upstream — a service still hosted elsewhere (e.g. a not-yet-
          migrated Proxmox VM). Gets the same Caddy treatment as a local stack
          (lan-guard / authentik forward-auth / tlsUpstream) but has NO compose
          unit. Retire each entry once the service becomes a real
          `homelab.stacks` entry on its new host.
        '';
        example = {
          photos = { upstream = "192.168.10.10:2283"; expose = "public"; };
          home = { upstream = "192.168.10.2:8123"; expose = "public"; };
        };
        type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
          options = {
            subdomain = lib.mkOption {
              type = lib.types.str;
              default = name;
              description = "Subdomain under homelab.domain (defaults to the key).";
            };
            upstream = lib.mkOption {
              type = lib.types.str;
              example = "192.168.10.10:2283";
              description = "REMOTE host:port Caddy reverse-proxies to.";
            };
            expose = lib.mkOption {
              type = lib.types.enum [ "none" "lan" "public" ];
              default = "public";
            };
            auth = lib.mkOption {
              type = lib.types.enum [ "none" "authentik" "basic" ];
              default = "none";
            };
            tlsUpstream = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Upstream speaks HTTPS (proxy with https:// + skip-verify).";
            };
          };
        }));
      };

      config = lib.mkIf (enabled != { } || edgeExposed != { }) {
        assertions =
          (lib.mapAttrsToList
            (name: _: {
              assertion = registry ? ${name};
              message = "homelab.stacks.${name}: no matching homelab.registry.${name} entry.";
            })
            enabled)
          # `basic` is in the enum but mkVhostConfig only ever emits the
          # lan guard and the authentik forward-auth block — setting it
          # would produce a vhost with NO authentication at all. A silent
          # no-op is the worst possible failure mode for an auth knob, so
          # reject it until someone actually implements it.
          ++ (lib.mapAttrsToList
            (name: r: {
              assertion = r.auth != "basic";
              message =
                "homelab.edgeProxies.${name}: auth = \"basic\" is not implemented "
                + "(it would silently produce an UNAUTHENTICATED vhost). Use "
                + "\"authentik\", or have the upstream service do its own auth.";
            })
            edgeResolved)
          ++ [{
            assertion = (exposed == { } && edgeExposed == { }) -> (domain != "");
            message = "homelab.domain must be set when any stack or edge proxy is exposed.";
          }];

        # One compose-up oneshot per UNIQUE composeDir. Stacks that share a
        # compose project (e.g. cyberchef + it-tools live in the same dir)
        # must NOT get two units — two concurrent `docker compose up` on the
        # same project race on network/container creation and one fails
        # (observed in the ursa rehearsal: stack-it-tools failed while its
        # container was already up via stack-cyberchef). Keying by composeDir
        # collapses them to a single unit named after the dir; each stack
        # still gets its own vhost below.
        #
        # TimeoutStartSec is generous (30m): on a fresh host EVERY stack
        # pulls images at once and saturates the link — a 10m timeout tripped
        # several units in the rehearsal that succeeded fine when pulled
        # serially. The runbook additionally suggests pre-pulling.
        systemd.services =
          let
            composeDirs = lib.unique (lib.mapAttrsToList (_: r: r.composeDir) resolved);
            # The generation's files for a stack: the whole configDir tree, or the single composeSrc file.
            hasPayload = dir: dirByDir ? ${dir} || srcByDir ? ${dir};
            copyPayload = dir: to:
              if dirByDir ? ${dir}
              then "${pkgs.coreutils}/bin/cp -rL --no-preserve=mode,ownership ${dirByDir.${dir}}/. ${to}/"
              else "${pkgs.coreutils}/bin/install -Dm0644 ${srcByDir.${dir}} ${to}/${baseNameOf srcByDir.${dir}}";
            # With stackPromotion: stage the payload in <dir>/.next (never touching the live files), and only on a fresh
            # host, where no compose file exists yet, take it as the live files.
            stageScript = dir: pkgs.writeShellScript "stage-${baseNameOf dir}" ''
              set -euo pipefail
              next=${lib.escapeShellArg dir}/.next
              rm -rf "$next.tmp"
              mkdir -p "$next.tmp"
              ${copyPayload dir "\"$next.tmp\""}
              rm -rf "$next"
              mv "$next.tmp" "$next"
              if [ ! -e ${lib.escapeShellArg dir}/docker-compose.yml ] && [ ! -e ${lib.escapeShellArg dir}/docker-compose.yaml ]; then
                ${pkgs.coreutils}/bin/cp -a --no-preserve=ownership "$next"/. ${lib.escapeShellArg dir}/
              fi
            '';
            # The staging runs in its OWN unit, which (unlike the stack unit) is restarted on every apply, so `.next` is
            # refreshed whenever a generation changes the files, while the running containers are never touched. The stack
            # unit only Wants + is ordered After it (never Requires: a restart of this unit must not restart the stack).
            stageUnitName = dir: "stack-stage-${baseNameOf dir}.service";
            stageUnit = dir: lib.nameValuePair (lib.removeSuffix ".service" (stageUnitName dir)) {
              description = "homelab compose stack ${baseNameOf dir}: stage the generation's files (restarts nothing)";
              wantedBy = [ "multi-user.target" ];
              before = [ "stack-${baseNameOf dir}.service" ];
              after = [ "systemd-tmpfiles-setup.service" ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = "${stageScript dir}";
              };
            };
            stagedDirs = lib.optionals promote (lib.filter hasPayload composeDirs);
          in
          lib.listToAttrs (map
            (dir: lib.nameValuePair "stack-${baseNameOf dir}" {
              description = "homelab compose stack: ${baseNameOf dir}";
              wantedBy = [ "multi-user.target" ];
              after = [ "docker.service" "network-online.target" ] ++ lib.optional (lib.elem dir stagedDirs) (stageUnitName dir);
              requires = [ "docker.service" ];
              wants = [ "network-online.target" ] ++ lib.optional (lib.elem dir stagedDirs) (stageUnitName dir);
              path = [ pkgs.docker pkgs.docker-compose ];
              # With stackPromotion a changed compose file must NOT restart a running stack at apply time: a new
              # image version starts only when an operator promotes it (stack-promote).
              restartIfChanged = !promote;
              stopIfChanged = !promote;
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                WorkingDirectory = dir;
                # (1) If the stack's source lives in its own repo (gitClone),
                # clone it into composeDir when no compose is present yet
                # (fresh-host bootstrap; existing checkouts untouched). (2) Then
                # render any git-tracked config: configDir (whole tree) wins over
                # a single composeSrc file. git = source of truth; data + secret
                # env stay alongside on /persist. With stackPromotion step (2)
                # is done by the separate stage unit instead (see the option).
                ExecStartPre =
                  (lib.optional (cloneByDir ? ${dir})
                    "${pkgs.bash}/bin/bash -c '[ -e ${dir}/docker-compose.yml ] || [ -e ${dir}/docker-compose.yaml ] || ${pkgs.git}/bin/git clone ${cloneByDir.${dir}} ${dir}'")
                  ++ (lib.optional (hasPayload dir && !promote) (copyPayload dir dir));
                ExecStart = "${compose} up -d --remove-orphans";
                ExecStop = "${compose} down";
                TimeoutStartSec = "1800";
              } // lib.optionalAttrs promote {
                # `systemctl reload` = recreate only the containers whose config changed, without taking the stack down.
                ExecReload = "${compose} up -d --remove-orphans";
              };
            })
            composeDirs)
          // lib.listToAttrs (map stageUnit stagedDirs);

        # Ensure git-managed stack dirs exist (WorkingDirectory + the install
        # target above need them present, e.g. on a fresh host).
        systemd.tmpfiles.rules =
          lib.mapAttrsToList (dir: _: "d ${dir} 0755 root root -")
            (srcByDir // dirByDir // cloneByDir);

        # The operator commands of stackPromotion, and the list of apps they read.
        environment.systemPackages = lib.mkIf promote [ stack-pending stack-promote stack-rollback ];
        environment.etc."homelab/stacks.json" = lib.mkIf promote {
          text = builtins.toJSON (map
            (dir: { name = baseNameOf dir; inherit dir; unit = "stack-${baseNameOf dir}.service"; })
            (lib.unique (lib.mapAttrsToList (_: r: r.composeDir) resolved)));
        };

        # Native Caddy vhosts for exposed stacks + edge proxies (auto-enable
        # Caddy if any). Edge proxies point at remote upstreams (services not
        # yet migrated to this host) and reuse the same vhost treatment.
        # logFormat overrides the nixpkgs default only to add `mode 0640` so the
        # access logs are group-readable — a co-located IPS (crowdsec, in the
        # caddy group) must be able to tail them (Caddy's file logger defaults
        # to 0600, which locks everything else out).
        services.caddy.enable = lib.mkDefault (exposed != { } || edgeExposed != { });
        services.caddy.virtualHosts =
          let
            accessLog = sub: ''
              output file ${config.services.caddy.logDir}/access-${sub}.${domain}.log {
                mode 0640
              }'';
          in
          (lib.mapAttrs'
            (_name: r: lib.nameValuePair "${r.subdomain}.${domain}" {
              logFormat = accessLog r.subdomain;
              extraConfig = mkVhostConfig r;
            })
            exposed)
          // (lib.mapAttrs'
            (_name: r: lib.nameValuePair "${r.subdomain}.${domain}" {
              logFormat = accessLog r.subdomain;
              extraConfig = mkVhostConfig r;
            })
            edgeExposed);
      };
    };
}
