# ==============================================================================
# Shared infrastructure facts
# ==============================================================================
# Values that more than one module needs, in one place so they cannot drift.
#
# Everything here is PUBLIC. The Nix store is world-readable, so a secret must
# never become a Nix string — it reaches a container as a file or an env file at
# runtime instead. See modules/secrets.nix.
{ lib, ... }:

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
        "crafts"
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

    pagesVolume = lib.mkOption {
      type = lib.types.str;
      default = "pages_data";
      description = ''
        Docker volume holding the static sites served at `pages.<domain>`.
        Named here because two places must agree on it: caddy mounts it
        read-only, and modules/pages-pull.nix unpacks fetched artifacts into it.

        It was three places while the runner lived on this box — it allowed
        this as the ONE volume a workflow could mount, and a workflow named it
        in `jobs.<id>.container.volumes`. A runner on its own box cannot reach
        it, which is the whole point of the split.
        Being a docker volume also means restic already backs it up, since
        `services.restic` takes /var/lib/docker/volumes wholesale.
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

    runnerIPv4s = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {
        forgejo-runner = "46.225.61.172";
      };
      description = ''
        The CI runners' public IPv4s. Consumed by modules/firewall.nix, which
        emits one `ip daddr <addr> tcp dport 22 ct state new accept` per entry
        into the OUTPUT chain: that chain is policy-drop, so `ssh -J vps
        root@<runner>` -- the runners' only admin path, since they are
        deliberately off the tailnet -- does not leave this box without it.

        KEYED BY HETZNER SERVER NAME, matching tofu's var.runner_ipv4s. An
        attrset rather than a list because an address on its own says nothing
        about which box it belongs to, and a bare list invites being correlated
        by index with some other list — which stays silently wrong when an
        entry is removed from the middle. Rules are emitted in key order, so
        the rendered ruleset does not churn when an entry is added.

        Adding a runner means an entry here AND one in tofu's
        var.runner_ipv4s: the cloud firewall and this ruleset are each what
        survives a misconfiguration of the other, so a rule in one alone is not
        sufficient.

        Bare addresses, not CIDRs. nftables `ip daddr` takes either, and
        keeping the two spellings distinct makes it obvious at a glance which
        list a value was copied from.

        Owned by tofu and copied here, same as publicIPv4: if an address
        changes, tofu changes first and this follows. A runner's address
        changes whenever its box is replaced, which `user_data` being
        replace-forces-new means happens on every identity rotation.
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

    proxyNetwork = lib.mkOption {
      type = lib.types.str;
      default = "proxy";
      description = ''
        Docker network shared by the containers caddy reverse-proxies, which
        reach each other on it by container name (anubis and oauth2-proxy to
        forgejo, for instance). caddy itself left it on 2026-12-27 and runs on
        the host; it reaches these containers through `loopbackPorts`.
      '';
    };

    proxySubnet = lib.mkOption {
      type = lib.types.str;
      default = "172.18.0.0/16";
      description = ''
        Subnet pinned onto `proxyNetwork` at creation, back when caddy had a
        fixed `--ip` on it (#43), which docker only accepts on a network
        created with `--subnet`. The value is the one docker's address pool had already given
        the network, so the docker-range trust settings (`172.16.0.0/12` in
        forgejo, webmail and both fail2bans) still cover it.

        PINNING IT MEANT RECREATING THE NETWORK. The network unit in
        modules/containers/default.nix only creates a missing network, so an
        existing one keeps its old settings. The one-time migration is in
        docs/src/operations/deploying.md.
      '';
    };

    proxyGateway = lib.mkOption {
      type = lib.types.str;
      default = "172.18.0.1";
      description = ''
        The host's address on `proxyNetwork`, and so the address host-side
        traffic arrives from: caddy's requests through a 127.0.0.1-published
        port reach the container from here. admin, oauth2-proxy and
        SillyTavern trust exactly this address as their proxy. Passed to
        `--gateway` explicitly, the same as `botGateway`: with `proxyIpRange` set, docker
        can take the gateway from that range instead of the start of the
        subnet, and 172.18.0.1 is the address the logs and docs already name.
        MUST be inside `proxySubnet` and outside `proxyIpRange`.
      '';
    };

    proxyIpRange = lib.mkOption {
      type = lib.types.str;
      default = "172.18.128.0/17";
      description = ''
        The part of `proxySubnet` docker hands out to containers that do not
        ask for an address. Everything below it, 172.18.0.0-172.18.127.255, is
        free for pinned addresses. Nothing on this network is pinned since caddy
        left it; the range stays so the network needs no recreation.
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
        ];
      };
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
        the tailnet alone — dozzle, grafana, music, search, syncthing, webmail,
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

    cacheProxyPort = lib.mkOption {
      type = lib.types.port;
      default = 34567;
      description = ''
        The Actions cache proxy port, shared by the two things that must agree
        on it and would otherwise only agree by comment: the runner's own
        `cache.proxy_port` (modules/runner/default.nix — job containers reach
        the cache here via ACTIONS_CACHE_URL), and the runner's firewall
        (modules/runner/firewall.nix — an input rule has to admit exactly this
        port from the podman bridges).

        Fixed rather than left at the runner's default (random), because a
        firewall rule cannot name a port the daemon chooses at startup. Same
        number as the VPS runner's cache port, so it means the same thing on
        both boxes.
      '';
    };

    pagesHookPort = lib.mkOption {
      type = lib.types.port;
      default = 9000;
      description = ''
        The port modules/pages-hook.nix listens on INSIDE its container, and the
        port half of the hook's Target URL in Site Administration.

        Not published, and not in any firewall rule. The receiver is a
        container on `proxyNetwork` and Forgejo reaches it as
        `http://pages-hook:<this>/hooks/pages-pull` over that network, so the
        port never exists on the host — which is why there is nothing here for
        modules/firewall.nix to admit.

        It was briefly a host port on `dockerBridgeGateway`, which needed a
        firewall rule AND an ALLOWED_HOST_LIST entry for that address. The
        entry was the problem: Forgejo matches hosts, not host:port, so
        allowing the bridge address allowed a webhook aimed at every other
        service bound to it. See the comment on that setting in
        modules/containers/forgejo.nix.

        Same value as webhook's own default, so nothing has to remember an
        arbitrary number.
      '';
    };

    botNetwork = lib.mkOption {
      type = lib.types.str;
      default = "botnet";
      description = ''
        Docker network for the discord bot and the redis it caches in. Separate
        from `proxyNetwork` because the bot serves nothing and has no business
        being reachable from caddy — it is an outbound gateway client.
      '';
    };

    botSubnet = lib.mkOption {
      type = lib.types.str;
      default = "172.30.0.0/24";
      description = ''
        Subnet pinned onto `botNetwork` at creation, rather than left to
        docker's address pool. Two things depend on it being fixed: the
        firewall's input rule names it as a source, and `botGateway` is a
        literal that would go stale if docker were free to renumber the bridge.
      '';
    };

    botGateway = lib.mkOption {
      type = lib.types.str;
      default = "172.30.0.1";
      description = ''
        The host's address on `botNetwork`, i.e. how a container on it reaches
        services in the host's own network namespace — postgres via pgbouncer,
        and tempo's OTLP receiver.

        MUST be the first usable address of `botSubnet`. It is passed to
        `docker network create --gateway` explicitly rather than relying on
        docker picking the first address, so the two can only disagree if this
        pair is edited inconsistently.
      '';
    };

    mcNetwork = lib.mkOption {
      type = lib.types.str;
      default = "mc";
      description = ''
        Docker network for mc-router and the Minecraft worlds behind it. The
        worlds publish nothing to the internet: mc-router owns 25565 and
        reaches each world by container name on this network.
      '';
    };

    mcSubnet = lib.mkOption {
      type = lib.types.str;
      default = "172.31.0.0/24";
      description = ''
        Subnet pinned onto `mcNetwork`, for the same reason as `botSubnet`:
        the firewall names addresses on it. The worlds run third-party mods,
        so this network gets no host access beyond mc-router's one rule.
      '';
    };

    mcGateway = lib.mkOption {
      type = lib.types.str;
      default = "172.31.0.1";
      description = ''
        The host's address on `mcNetwork`, where minecraft-scaler listens for
        mc-router's scale webhook. MUST be the first usable address of
        `mcSubnet`.
      '';
    };

    mcIpRange = lib.mkOption {
      type = lib.types.str;
      default = "172.31.0.128/25";
      description = ''
        Where docker hands out `mcNetwork` addresses to containers that do
        not ask for one, i.e. the worlds. It must exclude `mcRouterAddress`,
        or whichever world starts before mc-router can take that address,
        which both stops mc-router starting and lets that world reach
        minecraft-scaler. Learned on the first deploy, 2026-10-22.
      '';
    };

    mcRouterAddress = lib.mkOption {
      type = lib.types.str;
      default = "172.31.0.2";
      description = ''
        mc-router's fixed address on `mcNetwork`. Pinned because it is one
        of the two sources allowed to reach minecraft-scaler (with
        `adminAddress`), in both the firewall and the scaler's own
        IPAddressAllow.
      '';
    };

    adminAddress = lib.mkOption {
      type = lib.types.str;
      default = "172.31.0.3";
      description = ''
        The admin page's fixed address on `mcNetwork`, outside `mcIpRange`
        for the same reason as `mcRouterAddress`. It is the only other source
        the firewall and minecraft-scaler admit: its Minecraft section wakes
        and sleeps worlds the way mc-router does. See
        modules/containers/admin.nix.
      '';
    };

    mcScalerPort = lib.mkOption {
      type = lib.types.port;
      default = 25580;
      description = ''
        minecraft-scaler's port on `mcGateway`. Private by its absence from
        the public allow-lists, like grafana's 3000.
      '';
    };

    dockerBridgeGateway = lib.mkOption {
      type = lib.types.str;
      default = "172.17.0.1";
      description = ''
        The host's address on docker's DEFAULT bridge, and the one address a
        job container can reach the host at whichever per-job network it was
        created on, back when this box ran the Actions runner in a container:
        `container.network` was "", so that network differed every run and its
        own gateway could not be named ahead of time.

        That runner is gone and so is the Actions cache proxy it published
        here. What still needs this is CADDY, for the two tailnet vhosts whose backends are in the
        HOST's network namespace rather than on the proxy network: grafana:3000
        and syncthing's GUI:8384. A container on any bridge reaches a local
        address of the host by routing through its own gateway, so this works
        from the proxy network as well.

        OBSERVED, not enforced. `ip -4 -br addr show docker0` reports
        172.17.0.1/16 on this host, which is docker's built-in default.

        Deliberately NOT pinned with the daemon's `bip` setting, even though
        pinning is what `botSubnet`/`botGateway` do for a network this repo
        creates itself. `bip` is daemon config, so setting it restarts
        docker.service, which stops EVERY container — and the Actions runner
        comes back before caddy does, cannot reach https://git.''${domain}/ to
        declare itself, and exits 1. That is what took generation 54 down; see
        the revert of #9. A wrong value here costs one failed container start
        and a rollback. Pinning it costs a full container restart on the box,
        every deploy that touches this line.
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
