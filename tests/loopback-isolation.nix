# ==============================================================================
# Are the loopback ports locked to the right uids, and do the native services
# run inside their sandbox?
# ==============================================================================
# caddy runs on the host and reaches every backend through a port on 127.0.0.1
# (infra.loopbackPorts). The firewall's output chain is what keeps those ports
# from being a back door: only the uids in infra.loopbackClients may open each
# one, caddy's alone by default, so a compromised host service cannot walk
# into forgejo or webmail past Anubis and the sign-in. That rule is a few lines
# in a policy-drop chain, and a wrong match (a uid, a port, the `ct original`
# form) fails OPEN, silently.
#
# So this boots the REAL modules/firewall.nix, with the real options and ids,
# and the REAL anubis and oauth2-proxy units under the shared sandbox
# (modules/hardening.nix), and asserts from every side:
#
#   * the native services (anubis, oauth2-proxy, kuma) start and answer
#     caddy's uid;
#   * kuma's and navidrome's first start copies their database out of the
#     docker volume, owner-only;
#   * navidrome reads the library through its bind mount from a 0700 home;
#   * oauth2-proxy's uid reaches forgejo's port (its token exchange) and
#     nothing else in the table;
#   * any other uid, and root, is refused BY THE RULE (its counter);
#   * a port outside the table is untouched, so the rule is no wider than it
#     says.
#
# sops is stubbed: oauth2-proxy reads its env file from a fixed path here.
# The kuma volume is seeded with the package's template kuma.db.
#
# HAND-RUN, NOT IN CI (needs /dev/kvm): nix build .#checks.x86_64-linux.loopback-isolation -L
{ nixpkgs, system }:

let
  pkgs = nixpkgs.legacyPackages.${system};

  # Stands in for sops-nix: the modules read placeholders and a template path.
  sopsStub =
    { lib, ... }:
    {
      options.sops = lib.mkOption {
        type = lib.types.anything;
        default = { };
      };
      config.sops = {
        placeholder = {
          oauth2_proxy_client_id = "test";
          oauth2_proxy_client_secret = "test";
          oauth2_proxy_cookie_secret = "test";
          navidrome_lastfm_api_key = "test";
          navidrome_lastfm_secret = "test";
        };
        templates."navidrome.env".path = "/dev/null";
        templates."oauth2-proxy.env".path = "/etc/oauth2-proxy.env";
        secrets.kuma_healthcheck_url.path = "/dev/null";
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "loopback-isolation";

  nodes.host =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      p = config.infra.loopbackPorts;
      listen =
        port: reply:
        "${pkgs.socat}/bin/socat TCP-LISTEN:${toString port},bind=127.0.0.1,fork,reuseaddr SYSTEM:'echo ${reply}'";
    in
    {
      imports = [
        sopsStub
        ../modules/options.nix
        ../modules/ids.nix
        ../modules/hardening.nix
        ../modules/firewall.nix
        ../modules/containers/anubis.nix
        ../modules/containers/oauth2-proxy.nix
        ../modules/containers/kuma.nix
        ../modules/containers/navidrome.nix
      ];

      # What the docker volume held: kuma's migration copies it on first start.
      systemd.tmpfiles.rules = [
        "C /var/lib/docker/volumes/kuma_data/_data/kuma.db 0644 root root - ${config.services.uptime-kuma.package}/lib/node_modules/uptime-kuma/db/kuma.db"
        # An empty file is an empty SQLite database; navidrome migrates it.
        "f /var/lib/docker/volumes/navidrome_data/_data/navidrome.db 0644 root root -"
        # The library as syncthing leaves it: in a 0700 home, files 0644.
        "d /home/hutao 0700 hutao users -"
        "d /home/hutao/syncthing/Music 0755 hutao users -"
      ];
      virtualisation.memorySize = 2048;

      users.users = {
        caddy = {
          isSystemUser = true;
          uid = config.infra.serviceId.caddy;
          group = "caddy";
        };
        # Stands in for any other service on the host.
        hutao = {
          isNormalUser = true;
          createHome = false;
        };
        svc-other = {
          isSystemUser = true;
          group = "svc-other";
        };
      };
      users.groups.svc-other = { };

      environment.systemPackages = [
        pkgs.socat
        pkgs.curl
      ];

      # 32 bytes, as oauth2-proxy requires of a cookie secret.
      environment.etc."oauth2-proxy.env".text = ''
        OAUTH2_PROXY_CLIENT_ID=test
        OAUTH2_PROXY_CLIENT_SECRET=test
        OAUTH2_PROXY_COOKIE_SECRET=${lib.concatStrings (lib.replicate 32 "x")}
      '';

      # A stand-in for a backend still in a container, at its real port.
      systemd.services = {
        forgejo-stub = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = listen p.forgejo "forgejo-ok";
        };
        unrelated = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = listen 19999 "unrelated-ok";
        };
      };
    };

  testScript =
    { nodes, ... }:
    let
      p = nodes.host.infra.loopbackPorts;
      forgejo = toString p.forgejo;
      kuma = toString p.kuma;
      navidrome = toString p.navidrome;
      anubis = toString p.anubis;
      oauth = toString p.oauth2-proxy;
    in
    ''
      host.wait_for_unit("nftables.service")
      for u in ["forgejo-stub", "unrelated", "anubis", "oauth2-proxy", "uptime-kuma", "navidrome"]:
          host.wait_for_unit(f"{u}.service")
      for port in ["${forgejo}", "${kuma}", "${anubis}", "${oauth}", "${navidrome}", "19999"]:
          host.wait_until_succeeds(f"ss -ltn | grep -q '127.0.0.1:{port} '", timeout=180)

      def refused():
          out = host.succeed("nft list counter inet nixos-fw loopback_refused")
          return int(out.split("packets ")[1].split()[0])

      def connect(user, port):
          prefix = f"sudo -u {user} " if user else ""
          return f"{prefix}socat -T3 - TCP:127.0.0.1:{port} </dev/null"

      def http(user, port, path):
          return host.succeed(
              f"sudo -u {user} curl -s -o /dev/null -w '%{{http_code}}' -m 5 http://127.0.0.1:{port}{path} || true"
          ).strip()

      with subtest("the native services run inside the sandbox"):
          for u, account in [("anubis", "anubis"), ("oauth2-proxy", "oauth2-proxy"), ("uptime-kuma", "kuma"), ("navidrome", "navidrome")]:
              user = host.succeed(f"systemctl show -P User {u}").strip()
              assert user == account, f"{u} runs as {user!r}"
              assert host.succeed(f"systemctl show -P ProtectSystem {u}").strip() == "strict"
              assert host.succeed(f"systemctl show -P NoNewPrivileges {u}").strip() == "yes"
              caps = host.succeed(f"grep CapEff /proc/$(systemctl show -P MainPID {u})/status").split()[1]
              assert int(caps, 16) == 0, f"{u} holds capabilities {caps}"

      with subtest("kuma and navidrome took their database from the docker volume"):
          for d, db, account in [("uptime-kuma", "kuma.db", "kuma"), ("navidrome", "navidrome.db", "navidrome")]:
              owner, mode = host.succeed(f"stat -c '%U %a' /var/lib/{d}/{db}").split()
              assert owner == account, f"{db} is owned by {owner!r}"
              assert mode == "600", f"{db} is mode {mode}"
              top = host.succeed(f"stat -c %a /var/lib/{d}").strip()
              assert top == "700", f"/var/lib/{d} is mode {top}"

      with subtest("navidrome reads the library through its bind mount"):
          pid = host.succeed("systemctl show -P MainPID navidrome").strip()
          uid = host.succeed("id -u navidrome").strip()
          host.succeed(
              "chown -R hutao:users /home/hutao && chmod 0700 /home/hutao"
              " && echo ok > /home/hutao/syncthing/Music/track.txt"
              " && chown hutao:users /home/hutao/syncthing/Music/track.txt"
              " && chmod 0644 /home/hutao/syncthing/Music/track.txt"
          )
          out = host.succeed(f"nsenter -t {pid} -m -S {uid} -G {uid} cat /var/lib/navidrome/music/track.txt")
          assert out.strip() == "ok", out

      with subtest("caddy's uid reaches the native services and a container backend"):
          assert http("caddy", "${oauth}", "/ping") == "200"
          assert http("caddy", "${kuma}", "/api/entry-page") == "200"
          assert http("caddy", "${navidrome}", "/ping") == "200"
          code = http("caddy", "${anubis}", "/")
          assert code != "000", "anubis did not answer"
          assert "forgejo-ok" in host.succeed(connect("caddy", "${forgejo}"))

      with subtest("oauth2-proxy's uid reaches forgejo and nothing else"):
          assert "forgejo-ok" in host.succeed(connect("oauth2-proxy", "${forgejo}"))
          before = refused()
          host.fail(connect("oauth2-proxy", "${kuma}"))
          assert refused() > before, "refused, but not by loopback_refused"

      with subtest("another service's uid is refused by the loopback rule"):
          for port in ["${forgejo}", "${anubis}", "${oauth}", "${kuma}", "${navidrome}"]:
              before = refused()
              host.fail(connect("svc-other", port))
              assert refused() > before, f"{port}: refused, but not by loopback_refused"

      with subtest("root is refused too"):
          before = refused()
          host.fail(connect(None, "${forgejo}"))
          assert refused() > before, "refused, but not by loopback_refused"

      with subtest("a port outside the table is untouched"):
          assert "unrelated-ok" in host.succeed(connect("svc-other", "19999"))
    '';
}
