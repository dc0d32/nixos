# stacks-test.nix — rehearsal of homelab.stackPromotion on a throwaway virtual machine (no real data, no real servers).
#
# WHY: stackPromotion changes what applying a generation does to running apps, so it must be proven before any real host
# opts in. The test boots two VMs that each run one toy app ("probe", a sleeping container; two images, v1 and v2) through the
# real stacks module: `legacy` (promotion off, today's behaviour) and `machine` (promotion on). It then applies a generation in
# which the app's compose file changed to v2 and checks that:
#   legacy   the app is recreated on v2 at apply time (the risk this exists to remove)
#   machine  nothing restarts; the new files wait in <dir>/.next; `stack-pending` lists them; a restart (as at boot) keeps v1;
#            `stack-promote` refuses a wrong confirmation, then on the right one recreates the app on v2; `stack-rollback` returns to v1.
# It is a package, not a check, because it needs KVM: nix build .#packages.x86_64-linux.stack-promotion-test (on andromeda).
# Retirement: when stackPromotion is removed (or covered by a better test).
{ config, ... }:
{
  perSystem = { pkgs, lib, system, ... }: {
    config = lib.mkIf (system == "x86_64-linux") {
      packages.stack-promotion-test =
        let
          image = tag: pkgs.dockerTools.buildImage {
            name = "probe";
            inherit tag;
            copyToRoot = pkgs.buildEnv { name = "probe-root"; paths = [ pkgs.busybox ]; pathsToLink = [ "/bin" ]; };
            config.Cmd = [ "/bin/sleep" "100000" ];
          };
          images = [ (image "v1") (image "v2") ];
          # A config directory like the real ones (configDir): compose file named docker-compose.yaml.
          stackDir = tag: pkgs.runCommand "probe-stack-${tag}" { } ''
            mkdir -p $out
            cat > $out/docker-compose.yaml <<'EOF'
            services:
              probe:
                image: probe:${tag}
                pull_policy: never
                container_name: probe
                restart: unless-stopped
            EOF
          '';
          node = promote: { lib, pkgs, ... }: {
            imports = [ config.flake.modules.nixos.stacks-registry config.flake.modules.nixos.stacks ];
            virtualisation.docker.enable = true;
            virtualisation.memorySize = 1536;
            homelab.domain = "test.invalid"; # the module's assertion wants a domain even when nothing is exposed
            homelab.registry.probe = {
              composeDir = "/persist/stacks/probe";
              configDir = stackDir "v1";
              upstream = "127.0.0.1:1";
              exposeDefault = "none";
            };
            homelab.stacks.probe = { };
            homelab.stackPromotion.enable = promote;
            # The VM has no registry: load both images before the stack starts.
            systemd.services.load-probe-images = {
              wantedBy = [ "multi-user.target" ];
              before = [ "stack-probe.service" ];
              after = [ "docker.service" ];
              requires = [ "docker.service" ];
              path = [ pkgs.docker ];
              serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
              script = lib.concatMapStringsSep "\n" (i: "docker load < ${i}") images;
            };
            # The "next generation": the same host with the app's compose file changed to v2.
            specialisation.v2.configuration.homelab.registry.probe.configDir = lib.mkForce (stackDir "v2");
            # The first real rollout: the SAME apply turns promotion on and changes the app's files.
            specialisation.enable.configuration = {
              homelab.stackPromotion.enable = lib.mkForce true;
              homelab.registry.probe.configDir = lib.mkForce (stackDir "v2");
            };
          };
        in
        pkgs.testers.runNixOSTest {
          name = "stack-promotion";
          nodes.legacy = node false;
          nodes.enabling = node false;
          nodes.machine = node true;
          testScript = ''
            def image(m):
                return m.succeed("docker inspect -f '{{.Config.Image}}' probe").strip()

            def started(m):
                return m.succeed("docker inspect -f '{{.State.StartedAt}}' probe").strip()

            def wait_image(m, tag):
                m.wait_until_succeeds(f"test \"$(docker inspect -f '{{{{.Config.Image}}}}' probe)\" = probe:{tag}")

            start_all()
            for m in (legacy, enabling, machine):
                m.wait_for_unit("stack-probe.service")
                assert image(m) == "probe:v1", image(m)
            first_start = started(machine)

            with subtest("promotion off (today): applying a changed compose file recreates the app on the new version"):
                legacy.succeed("/run/current-system/specialisation/v2/bin/switch-to-configuration test")
                wait_image(legacy, "v2")

            with subtest("promotion on: applying the same change leaves the running app alone"):
                machine.succeed("/run/current-system/specialisation/v2/bin/switch-to-configuration test")
                machine.sleep(5)
                assert image(machine) == "probe:v1", image(machine)
                assert started(machine) == first_start, "the container was restarted"
                machine.succeed("grep -q probe:v1 /persist/stacks/probe/docker-compose.yaml")
                machine.succeed("grep -q probe:v2 /persist/stacks/probe/.next/docker-compose.yaml")
                out = machine.succeed("stack-pending")
                assert "probe" in out and "docker-compose.yaml" in out, out

            with subtest("a restart of the unit (as at boot) keeps the approved version"):
                machine.succeed("systemctl restart stack-probe.service")
                machine.wait_for_unit("stack-probe.service")
                assert image(machine) == "probe:v1", image(machine)
                machine.succeed("grep -q probe:v2 /persist/stacks/probe/.next/docker-compose.yaml")

            with subtest("promote refuses a wrong confirmation and changes nothing"):
                machine.fail("echo nope | stack-promote probe")
                assert image(machine) == "probe:v1", image(machine)

            with subtest("promote with the right confirmation recreates the app on the new version"):
                machine.succeed("echo probe | stack-promote probe")
                wait_image(machine, "v2")
                machine.succeed("grep -q probe:v2 /persist/stacks/probe/docker-compose.yaml")
                assert "No app has changes waiting" in machine.succeed("stack-pending")

            with subtest("rollback returns to the previous version"):
                machine.succeed("stack-rollback probe")
                wait_image(machine, "v1")
                machine.succeed("grep -q probe:v1 /persist/stacks/probe/docker-compose.yaml")

            with subtest("the first rollout: one apply that turns promotion ON and changes the files restarts nothing"):
                before = started(enabling)
                enabling.succeed("/run/current-system/specialisation/enable/bin/switch-to-configuration test")
                enabling.sleep(5)
                assert image(enabling) == "probe:v1", image(enabling)
                assert started(enabling) == before, "the container was restarted"
                enabling.succeed("grep -q probe:v1 /persist/stacks/probe/docker-compose.yaml")
                enabling.succeed("grep -q probe:v2 /persist/stacks/probe/.next/docker-compose.yaml")
                assert "probe" in enabling.succeed("stack-pending")
          '';
        };
    };
  };
}
