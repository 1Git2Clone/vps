# ==============================================================================
# Shared infrastructure facts
# ==============================================================================
# Values that more than one module needs, in one place so they cannot drift.
#
# Everything here is PUBLIC. The Nix store is world-readable, so a secret must
# never become a Nix string — it reaches a container as a file or an env file at
# runtime instead. See modules/secrets.nix.
{ lib, ... }:

let
  worlds = [
    "minecraft"
    "minecraft2"
    "minecraft3"
    "minecraft4"
    "minecraft5"
  ];
in
{
  options.infra = {
    domain = lib.mkOption {
      type = lib.types.str;
      default = "hu-tao.dev";
      description = ''
        Apex domain. The ACME certificate is named after it, and every
        `certSubdomains` entry is a SAN on that one certificate — so the
        certificate name, the path caddy reads and the path DMS reads all
        follow from this single value.
      '';
    };

    certSubdomains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "smtp"
        "git"
        "mail"
        "music"
        "status"
        "search"
        "pages"
        "compress"
        "docs"
        # Tailnet-only vhosts. They belong on the same certificate as the rest
        # because DNS-01 never needs a name to resolve publicly or a port to be
        # reachable — see modules/containers/caddy.nix.
        "auth"
        "dozzle"
        "grafana"
        "admin"
        "sillytavern"
        "syncthing"
      ];
      description = ''
        Subdomains carried as SANs on the apex certificate. Order is
        irrelevant here, unlike certbot: the certificate is named
        `infra.domain` explicitly, so reordering this list cannot silently
        issue a second lineage under a new name.
      '';
    };

    publicIPv4 = lib.mkOption {
      type = lib.types.str;
      default = "167.233.24.58";
      description = ''
        The primary IPv4, as seen from the internet. Owned by tofu — it is an
        `hcloud_primary_ip` with delete protection, deliberately separate from
        the server so an IP handover carries mail reputation to a new box with
        no DNS change. This is a COPY of that value for the things NixOS needs
        it for, not the source of truth; if it ever changes, tofu changes it
        first and this follows.

        Public by definition, so a plain string is right — the reasoning on
        `acmeEmail` applies here too.
      '';
    };

    tailnetIPv4 = lib.mkOption {
      type = lib.types.str;
      default = "100.109.115.12";
      description = ''
        This box's tailscale address. A COPY of tofu's var.tailnet_ipv4, the
        same arrangement as publicIPv4: tofu owns it, this follows. Used by
        the split-DNS resolver in modules/containers/caddy.nix, which answers
        the half-public names with it for tailnet devices.
      '';
    };

    acmeEmail = lib.mkOption {
      type = lib.types.str;
      default = "ivan@hu-tao.dev";
      description = ''
        ACME account contact. A plain string rather than a sops secret because
        `security.acme` needs it at evaluation time — and a registration
        contact address is not a credential.

        ON THIS DOMAIN, NOT hu-tao.org, which is where it used to point. That
        address is Google-hosted (`MX 1 smtp.google.com`) and does receive, so
        this is not a bounce being fixed — it is expiry warnings and CAA
        violation reports arriving at the mailserver this repo actually runs,
        rather than at a mailbox nothing here describes.

        CHANGING THIS REGISTERS A NEW ACME ACCOUNT. lego keys its account
        directory by the contact address, so the next renewal registers afresh
        rather than updating the existing registration. Harmless — issuance is
        unaffected and the old account simply goes unused — but it is a real
        change at Let's Encrypt and not only a string in this file.

        Three places follow it, and only two are NixOS: security.acme's default
        contact, dozzle's admin user record, and — by hand, because it is a
        different tool — var.caa_iodef in tofu/modules/cloudflare-dns. Keep that
        one equal to this.
      '';
    };

    loopbackPorts = lib.mkOption {
      type = lib.types.attrsOf lib.types.port;
      default = {
        anubis = 10080;
        forgejo = 10081;
        kuma = 10082;
        oauth2-proxy = 10083;
        sillytavern = 10084;
        webmail = 10085;
        searxng = 10086;
        admin = 10087;
        # Already on 127.0.0.1:4533 before caddy left docker.
        navidrome = 4533;
        # Minecraft: the worlds' game and RCON ports (rootless podman via
        # pasta) and minecraft-scaler.
        minecraft-scaler = 25580;
        minecraft-rcon = 25575;
        minecraft2-rcon = 25576;
        minecraft3-rcon = 25577;
        minecraft4-rcon = 25578;
        minecraft5-rcon = 25579;
        minecraft-game = 25585;
        minecraft2-game = 25586;
        minecraft3-game = 25587;
        minecraft4-game = 25588;
        minecraft5-game = 25589;
      };
      description = ''
        The host's 127.0.0.1 port for each container caddy proxies to. caddy
        runs on the host (containers/caddy.nix), so it reaches a container
        only through a port the container publishes on loopback; container
        names mean nothing outside the docker network. One table, read by both
        sides, so a container and caddy cannot disagree on a port.

        Published on 127.0.0.1 only: nothing outside the host reaches these,
        whatever the firewall says. The 10080 block is clear of the host's own
        listeners (grafana 3000, tempo 3200/4317/4318, prometheus 9090,
        syncthing 8384, pgbouncer 6432).
      '';
    };

    loopbackClients = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf lib.types.str);
      default = {
        # The sign-in's token exchange and key fetch, which must not hairpin
        # through caddy and Anubis (see containers/oauth2-proxy.nix).
        forgejo = [
          "caddy"
          "oauth2-proxy"
          # Its git hooks call its own internal API on LOCAL_ROOT_URL.
          "forgejo"
        ];
        minecraft-scaler = [
          "mc-router"
          "admin"
        ];
      }
      // lib.genAttrs (map (w: "${w}-game") worlds) (_: [ "mc-router" ])
      // lib.genAttrs (map (w: "${w}-rcon") worlds) (_: [ "admin" ]);
      description = ''
        Which service accounts may open each `loopbackPorts` port, by name
        in `infra.serviceId`. A port not listed here is caddy's alone. The
        firewall's output chain refuses every other uid, root included
        (modules/firewall.nix, tests/loopback-isolation.nix).
      '';
    };

    tailnetHttpsPort = lib.mkOption {
      type = lib.types.port;
      default = 8443;
      description = ''
        Caddy's SECOND https listener, carrying the vhosts that are meant for
        the tailnet alone — grafana, music, search, syncthing, webmail,
        and the admin side of status and git. Two places must agree on it: caddy listens on it, and the
        firewall's prerouting chain redirects tailscale0's port 443 to it,
        which is what lets the URL be `https://dozzle.<domain>` with no port
        in it.

        caddy binds it on every address and it is kept private exactly the
        way grafana:3000 is — by its ABSENCE from the
        firewall's public allow-lists, not by a bind address. Behind that,
        caddy itself refuses every peer that is neither a tailnet address nor
        kuma's client certificate (`tailnetCidr` in containers/caddy.nix).
      '';
    };

    tailnetHttpPort = lib.mkOption {
      type = lib.types.port;
      default = 8880;
      description = ''
        The plain-http half of `tailnetHttpsPort`, serving nothing but a
        redirect to https.

        It exists because a site address with an explicit port makes caddy skip
        the http->https redirect it adds for every other site. Without it a
        browser that still tries http first lands on the PUBLIC :80 listener,
        which has no site for these names and answers 404 — the confusing
        failure, not the obvious one.
      '';
    };

    forgejoSshPort = lib.mkOption {
      type = lib.types.port;
      default = 10022;
      description = ''
        Where Forgejo's built-in SSH server listens. Clone URLs say 22: the
        firewall redirects 22 here, from outside (prerouting) and from this
        host itself (nat output), so the server needs no capability to bind a
        low port. The host's own sshd is on 2222, tailnet only.
      '';
    };

    adminOrg = lib.mkOption {
      type = lib.types.str;
      default = "staff";
      description = ''
        The Forgejo organisation whose members may open admin.<domain>. Its
        teams `readonly`, `invites`, `server-mgmt` and `admin` are the
        page's roles; see admin/identity.go. Membership is managed in Forgejo,
        nowhere here.

        Not "hutao": organisations and users share Forgejo's namespace.
        Not "admin" either: Forgejo reserves that name for its site admin.
      '';
    };

    forgejoLoginEverywhere = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.ints.positive;
      # hutao
      default = [ 1 ];
      description = ''
        Forgejo USER IDS let into EVERY site gated with `forgejoLogin` in
        modules/containers/caddy.nix, and always Admin on the admin page. A
        site's own `forgejoLogin` list adds users for that site only.

        IDs, not usernames: an ID never changes, so a rename neither locks
        anyone out nor lets whoever takes the old name in. Someone's ID is
        the `id` in https://git.<domain>/api/v1/users/<username>.

        Never empty, and that is load-bearing: a site's allowlist reaches
        oauth2-proxy as `?allowed_emails=`, and an EMPTY one there means
        "anyone signed in", which is every Forgejo account. With this list
        always part of it, no gated site can send an empty one.

        IDs are public on git.<domain> already, so listing them here leaks
        nothing but who may use what.
      '';
    };
  };
}
