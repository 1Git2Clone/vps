# ==============================================================================
# Are the containers' loopback ports caddy's alone?
# ==============================================================================
# caddy runs on the host and reaches every backend through a port published on
# 127.0.0.1 (infra.loopbackPorts). The firewall's output chain is what keeps
# those ports from being a back door: only caddy's uid may open a connection to
# one, so a compromised host service cannot walk into forgejo or webmail past
# Anubis and the sign-in. That rule is one line in a policy-drop chain, and a
# wrong match (a uid, a port set, the `ct original` form) fails OPEN, silently.
#
# So this boots the REAL modules/firewall.nix, with the real options and ids,
# and asserts from both sides: caddy's uid gets through, another service's uid
# and root are refused BY THAT RULE (its counter), and a port outside the table
# is untouched, so the rule is no wider than it says.
#
# HAND-RUN, NOT IN CI (needs /dev/kvm): nix build .#checks.x86_64-linux.loopback-isolation -L
{ nixpkgs, system }:

let
  pkgs = nixpkgs.legacyPackages.${system};
in
pkgs.testers.runNixOSTest {
  name = "loopback-isolation";

  nodes.host =
    { config, pkgs, ... }:
    let
      forgejoPort = toString config.infra.loopbackPorts.forgejo;
    in
    {
      imports = [
        ../modules/options.nix
        ../modules/ids.nix
        ../modules/firewall.nix
      ];

      users.users = {
        caddy = {
          isSystemUser = true;
          uid = config.infra.serviceId.caddy;
          group = "caddy";
        };
        # Stands in for any other service on the host.
        svc-other = {
          isSystemUser = true;
          group = "svc-other";
        };
      };
      users.groups.svc-other = { };

      environment.systemPackages = [ pkgs.socat ];

      # One listener on a table port (forgejo's), one outside the table.
      systemd.services = {
        backend = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.socat}/bin/socat TCP-LISTEN:${forgejoPort},bind=127.0.0.1,fork,reuseaddr SYSTEM:'echo backend-ok'";
        };
        unrelated = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.socat}/bin/socat TCP-LISTEN:19999,bind=127.0.0.1,fork,reuseaddr SYSTEM:'echo unrelated-ok'";
        };
      };

    };

  testScript =
    { nodes, ... }:
    let
      port = toString nodes.host.infra.loopbackPorts.forgejo;
    in
    ''
      host.wait_for_unit("nftables.service")
      host.wait_for_unit("backend.service")
      host.wait_for_unit("unrelated.service")
      host.wait_until_succeeds("ss -ltn | grep -q '127.0.0.1:${port}'")

      def refused():
          out = host.succeed("nft list counter inet nixos-fw loopback_refused")
          return int(out.split("packets ")[1].split()[0])

      with subtest("caddy's uid reaches a backend"):
          out = host.succeed("sudo -u caddy socat -T3 - TCP:127.0.0.1:${port} </dev/null")
          assert "backend-ok" in out, out

      with subtest("another service's uid is refused by the loopback rule"):
          before = refused()
          host.fail("sudo -u svc-other socat -T3 - TCP:127.0.0.1:${port} </dev/null")
          assert refused() > before, "refused, but not by loopback_refused"

      with subtest("root is refused too"):
          before = refused()
          host.fail("socat -T3 - TCP:127.0.0.1:${port} </dev/null")
          assert refused() > before, "refused, but not by loopback_refused"

      with subtest("a port outside the table is untouched"):
          out = host.succeed("sudo -u svc-other socat -T3 - TCP:127.0.0.1:19999 </dev/null")
          assert "unrelated-ok" in out, out
    '';
}
