# ==============================================================================
# Firewall
# ==============================================================================
# Ported from terraform/modules/hetzner-firewall, which still exists in tofu/
# and remains the outer layer — this is the inner one. The two are kept
# deliberately similar; the edge firewall is what survives a misconfiguration
# here, and this is what survives a misconfiguration there.
#
# THE FORWARD CHAIN IS WHERE CONTAINER TRAFFIC LIVES. A published container port
# is DNAT'd in prerouting and then *forwarded* — it never touches the input
# chain. Docker writes its own accepts into the `ip filter` table, which is a
# different table from this one, and in nftables every table's chain runs: an
# accept over there cannot rescue a packet this table drops. So with a
# policy-drop forward chain and no rules, every container is unreachable and has
# no egress either.
#
# The consequence to keep in mind when adding a service: a published port needs
# to be in the forward allow-list below, not the input one. Getting that backwards
# gives you a container the internet can reach but the firewall never authorised.
{ config, lib, ... }:
let
  # One accept per runner, each carrying its own indentation: a multi-line Nix
  # interpolation only indents its FIRST line, and this lands inside a chain
  # body. Same technique as the label list in modules/runner/identity.nix.
  #
  # Generated rather than hand-written so adding a runner is one entry in
  # infra.runnerIPv4s and one in tofu's var.runner_ipv4s. An empty list emits
  # NOTHING, which is the safe direction in a policy-drop chain — the failure
  # mode of a hand-maintained `ip daddr { ... }` set is an empty set, and nft
  # rejects that outright rather than at review time.
  # The separator carries the indentation, and the FIRST line's comes from the
  # placeholder's own position in the ruleset below. Nix strips the common
  # leading whitespace of an indented string, so a placeholder written at column
  # 0 would reset that strip for the entire ruleset — it does not just misplace
  # this one rule, it re-indents all 226 lines. Verified by diffing the rendered
  # ruleset against the previous revision: byte-identical for one runner.
  runnerSshRules = lib.concatMapStringsSep "\n    " (
    addr: "ip daddr ${addr} tcp dport 22 ct state new accept"
  ) (lib.attrValues config.infra.runnerIPv4s);

  # One rule per loopback port (infra.loopbackPorts): only the uids in
  # infra.loopbackClients may open it, caddy's alone by default. Same
  # indentation technique as runnerSshRules above.
  loopbackRules = lib.concatStringsSep "\n          " (
    lib.mapAttrsToList (
      name: port:
      let
        clients = config.infra.loopbackClients.${name} or [ "caddy" ];
        uids = lib.concatMapStringsSep ", " (c: toString config.infra.serviceId.${c}) clients;
      in
      "meta l4proto tcp ct state new ct original ip daddr 127.0.0.1 ct original proto-dst ${toString port} meta skuid != { ${uids} } counter name loopback_refused reject with tcp reset"
    ) config.infra.loopbackPorts
  );
in

{
  # THE CONNTRACK TABLE IS THE CHEAPEST THING TO EXHAUST ON THIS BOX. Every SYN
  # this ruleset accepts to an open port becomes a tracked connection, and a
  # spoofed one never completes, so it sits there until it times out. With the
  # kernel's defaults (262144 entries, 120 s for an unanswered SYN) about
  # 2,200 spoofed SYNs a second — roughly 1 Mbit/s, under most edge detection
  # thresholds — fill the table, and from then on the kernel drops EVERY new
  # connection: web, mail, minecraft, and the tailnet's ssh with them.
  #
  # Four times the table (an entry is ~320 bytes, so ~330 MB at worst on a
  # 15 GB box) and a sixth of the timeout put that at ~50,000 SYNs a second,
  # ~25 Mbit/s: past that, the flood is Hetzner's edge's to filter, not ours.
  #
  # nf_conntrack_max is only writable once the module is loaded, and
  # systemd-sysctl runs early, hence loading it explicitly.
  #
  # ponytail: SYNPROXY would take spoofed SYNs out of conntrack entirely, but
  # it does not compose with docker's DNAT of the published ports on this
  # same host. Revisit if a flood ever outgrows the numbers above.
  boot.kernelModules = [ "nf_conntrack" ];
  boot.kernel.sysctl = {
    "net.netfilter.nf_conntrack_max" = 1048576;
    "net.netfilter.nf_conntrack_tcp_timeout_syn_sent" = 20;
    "net.netfilter.nf_conntrack_tcp_timeout_syn_recv" = 20;
    # A path that silently drops full-size packets (no ICMP back) stalls a TCP
    # stream at the same byte every time until one side resets it. A player in
    # Malaysia lost world 1 at ~1.75 MB on every join until this was on;
    # probing shrinks the segment size after the stall instead.
    "net.ipv4.tcp_mtu_probing" = 1;
  };

  networking.nftables = {
    enable = true;

    # DO NOT set this back to true.
    #
    # The default flushes the ENTIRE nftables ruleset before loading, which
    # includes the tables docker owns. Docker only builds those when dockerd
    # starts, so after any reload of this unit — i.e. after any deploy that
    # touches the firewall — creating a container fails with:
    #
    #   Unable to enable DNAT rule: iptables -t nat -A DOCKER ...
    #   iptables: No chain/target/match by that name
    #
    # Running containers keep working, because their rules are already
    # programmed. It only breaks the NEXT container start, which is why it can
    # sit latent for several deploys and then take out mail the one time a
    # container is restarted. Recovery is `systemctl restart docker`.
    #
    # With flushing off, the ruleset below deletes and recreates only its own
    # table and leaves docker's alone.
    flushRuleset = false;

    ruleset = ''
      # Idempotent replace of just this table: create-if-missing, then delete,
      # then define. Without the no-op create, `delete` fails on a first load
      # and the whole ruleset is rejected.
      table inet nixos-fw { }
      delete table inet nixos-fw

      table inet nixos-fw {
        # ONE ADDRESS, AT MOST 128 OPEN CONNECTIONS. Nothing else on this
        # host counts connections: caddy's zones count requests, and a client
        # that opens thousands of sockets and trickles a header down each
        # (slowloris) costs a file descriptor and a goroutine per socket for
        # a minute at a time. A browser holds a handful, a mail server or a
        # git client fewer, so 128 is far past any one honest client, even
        # several behind one NAT. It also stops one bot from parking
        # thousands of sockets on the tarpit.
        #
        # This only bites addresses that complete handshakes, i.e. real ones.
        # Spoofed SYN floods are the conntrack sizing above this ruleset.
        #
        # IPv4 only: the public sites have no AAAA and the host no global v6.
        # Connections refused by the loopback default-deny in `output`.
        counter loopback_refused { }

        set conn_per_source {
          type ipv4_addr
          flags dynamic
          size 65535
        }

        # THE TAILNET'S PORT 443, MOVED ONTO CADDY'S SECOND LISTENER.
        #
        # dozzle, grafana and syncthing are ordinary caddy vhosts, but served on
        # `tailnetHttpsPort` instead of 443 — and that port appears in neither
        # allow-list below, so the internet cannot reach it while
        # `iifname tailscale0 accept` can. Rewriting the port here is what lets
        # the URL stay `https://dozzle.<domain>` with nothing after it.
        #
        # A PLAIN `redirect`, because caddy is a host service (since
        # 2026-12-27, see containers/caddy.nix): the packet is delivered to
        # caddy's own socket with the client's source untouched, IPv4 and IPv6
        # alike. Until then caddy was a container, and this chain had to DNAT
        # to its pinned bridge address to dodge docker-proxy (#43). Docker
        # 29.10 then started rewriting that source to 172.18.0.1 anyway, and
        # caddy's tailnet check aborted every tailnet request.
        #
        # The side effect, stated plainly: a tailnet client cannot reach the
        # PUBLIC sites through this host's tailnet address. It never could
        # usefully — those names resolve to the public IP, so that traffic
        # arrives on enp1s0 and never passes through here.
        #
        # -110, ahead of docker's dstnat chain, so docker can never claim
        # these ports first while it still runs here.
        chain prerouting {
          type nat hook prerouting priority -110; policy accept;

          # HTTP/3 takes the same turn as tcp. Without it, a browser holding
          # the public listener's `Alt-Svc: h3=":443"` sends QUIC to udp 443
          # at the tailnet address and lands on the PUBLIC listener — the copy
          # of git./status. with the admin paths closed.
          iifname tailscale0 tcp dport 443 redirect to :${toString config.infra.tailnetHttpsPort}
          iifname tailscale0 tcp dport 80 redirect to :${toString config.infra.tailnetHttpPort}
          iifname tailscale0 udp dport 443 redirect to :${toString config.infra.tailnetHttpsPort}

          # Git over ssh: Forgejo's built-in server, unprivileged on
          # forgejoSshPort, on 22 for every client (modules/options.nix).
          tcp dport 22 redirect to :${toString config.infra.forgejoSshPort}
        }

        # The same turn for this host's own connections to its public names
        # (kuma's ssh monitor), which never pass prerouting.
        chain nat-output {
          type nat hook output priority -110; policy accept;
          fib daddr type local tcp dport 22 redirect to :${toString config.infra.forgejoSshPort}
        }

        chain input {
          type filter hook input priority filter; policy drop;

          iifname lo accept
          ct state { established, related } accept
          iifname tailscale0 accept

          # Packets that belong to no connection conntrack can make sense of
          # (a stray ACK, a bad flag combination). Dropped before the log rule
          # below so a flood of them is not a flood of log lines too.
          ct state invalid drop

          # See `conn_per_source`. Container-to-host traffic arrives on a
          # bridge and is matched by its own rules further down, never here.
          iifname != "docker0" iifname != "br-*" meta nfproto ipv4 ct state new add @conn_per_source { ip saddr ct count over 128 } counter drop

          # The SSH tarpit (modules/tarpit.nix): endlessh-go, not an sshd.
          # 2222 is here because publicly it IS the tarpit; the real sshd
          # listens on the tailnet address only, which `iifname tailscale0
          # accept` above already admits.
          tcp dport { 222, 2022, 2222, 22222 } ct state new accept

          # Tailscale's own transport, so peers can find a direct path instead
          # of falling back to a DERP relay over 443.
          udp dport 41641 ct state new accept

          # PUBLISHED CONTAINER PORTS.
          #
          # These are here because the original assumption behind this ruleset —
          # "a published container port is DNAT'd and forwarded, so it never
          # touches input" — is FALSE on this host. Docker 29 manages nftables
          # natively and runs a userland proxy bound to the host port, so a
          # large share of external traffic to a published port arrives here as
          # ordinary input with the host's own address as destination:
          #
          #   IN=enp1s0 SRC=<client> DST=167.233.24.58 DPT=443 SYN  -> dropped
          #
          # The symptom is the nastiest kind: it half works. Some connections
          # take the DNAT path and succeed, others land on input and are dropped,
          # so the service looks up from one client and dead from another, and
          # forgejo's ssh on 22 never worked at all. Check with:
          #   nft list chain inet nixos-fw input | grep DROP_in
          #   journalctl -k | grep DROP_in | grep -oE 'DPT=[0-9]+' | sort | uniq -c
          #
          # This list therefore mirrors the forward chain, plus 80 and 443,
          # which caddy, a host service, takes on input alone. Anything a
          # container publishes to the internet must appear in BOTH.
          #
          # WHAT THIS DOES NOT DO: mask PUBLIC IPv4 client addresses. Measured
          # 2026-09-24 (#30): caddy's per-IP rate limit counted a public
          # client's real address on 330 of 330 requests (exactly 300 through,
          # then 429), and docker-mailserver's fail2ban logs and bans real
          # public addresses — six banned by its postfix jail at the time.
          #
          # docker-proxy DOES mask an address whenever it carries the
          # connection: it reconnects to the container from the bridge
          # gateway, 172.18.0.1. That happens to IPv6 clients on the public
          # ports (see "Client addresses" in
          # docs/src/architecture/access-control.md), and it happened to every
          # tailnet request while prerouting used `redirect` (#43).
          tcp dport {
            ${toString config.infra.forgejoSshPort},
            25,
            80,
            443,
            465,
            587,
            993,
            25565
          } ct state new accept

          # HTTP/3, caddy's 443/udp.
          udp dport 443 ct state new accept

          # THE DISCORD BOT REACHING THE HOST. Input, not forward: a container
          # talking to a service in the host's own netns is addressing the host
          # itself, so it arrives at this hook rather than being forwarded.
          #
          # 6432 is pgbouncer (postgres itself never leaves the unix socket and
          # loopback) and 4317 is tempo's OTLP receiver. Both bind 0.0.0.0 and
          # are kept private by their ABSENCE from the public lists above — this
          # rule is what makes them reachable from the bot's network alone.
          #
          # Without it the failure is the half-broken shape this file warns
          # about twice over: postgres healthy, pgbouncer healthy, systemctl
          # clean, and the bot unable to connect. Check with:
          #   journalctl -k | grep DROP_in | grep -oE 'DPT=(6432|4317)'
          iifname "br-*" ip saddr ${config.infra.botSubnet} tcp dport {
            4317,
            6432
          } ct state new accept

          # MC-ROUTER AND THE ADMIN PAGE CALLING minecraft-scaler, the same
          # input-hook shape as the bot's rule. Their own addresses only, not
          # mcSubnet: the worlds share that network and run third-party mods,
          # and a world that could POST here could start or stop the others.
          iifname "br-*" ip saddr { ${config.infra.mcRouterAddress}, ${config.infra.adminAddress} } tcp dport ${toString config.infra.mcScalerPort} ct state new accept

          # SAMPLED, NOT EVERY PACKET. Junk to a closed port is the cheapest
          # flood there is, and an unlimited log rule turns each packet into a
          # kernel log line and a journald write. 10 a second is plenty to
          # diagnose with (the greps in the comments above still work); the
          # counter still counts all of them.
          limit rate 10/second burst 50 packets log prefix "DROP_in: "
          counter drop
        }

        chain output {
          type filter hook output priority filter; policy drop;

          # THE LOOPBACK PORTS ARE CADDY'S ALONE, unless listed. Each backend
          # caddy proxies to listens on 127.0.0.1 (infra.loopbackPorts), and
          # only the uids in infra.loopbackClients may open one, caddy's by
          # default; any other process on the host, root included, gets a
          # reset. So a compromised
          # host service cannot walk into forgejo or webmail behind caddy's
          # back, past Anubis and the sign-in.
          #
          # Matched on the ORIGINAL destination: if docker ever DNATs a
          # loopback connection in its nat output chain, the packet's own
          # daddr and dport are already the container's by this hook.
          #
          # tests/loopback-isolation.nix runs this exact ruleset.
          ${loopbackRules}

          # FORGEJO REACHES NO OTHER LOOPBACK PORT. Its webhook allow-list
          # matches host names, not ports, so `pages-hook` (127.0.0.1) would
          # also name grafana, prometheus or syncthing's GUI on their ports,
          # and a webhook's delivery log shows the response body. Its own HTTP
          # port (internal API) and the pages hook are all it needs.
          meta l4proto tcp ct state new ct original ip daddr 127.0.0.0/8 meta skuid ${toString config.infra.serviceId.forgejo} ct original proto-dst != { ${toString config.infra.loopbackPorts.forgejo}, ${toString config.infra.loopbackPorts.pages-hook} } counter name loopback_refused reject with tcp reset
          meta l4proto tcp ct state new ip6 daddr ::1 meta skuid ${toString config.infra.serviceId.forgejo} reject with tcp reset

          oifname lo accept
          ct state { established, related } accept
          oifname tailscale0 accept

          # The host talking to its OWN containers. Docker's userland proxy
          # accepts a published port on the host and then opens a SECOND,
          # host-originated connection to the container across the bridge —
          # which leaves through this chain, not forward.
          #
          # This is the other half of the bug that made forgejo's ssh look
          # dead: the client's SYN reached the proxy fine, then the proxy's
          # onward connection to the container on port 22 was dropped here, so
          # the TCP handshake completed and the banner never arrived
          # ("timed out during banner exchange"). 443 and 25 worked only
          # because they happen to be in the list below; 993, 465, 587 and
          # 25565 were silently broken the same way.
          oifname { "docker0", "br-*" } accept

          # 443 also carries lego's ACME calls and the tailscale DERP fallback.
          tcp dport { 25, 53, 80, 443, 7844 } ct state new accept

          # THE CI RUNNERS' ADMIN PATH, and the only reason this box originates
          # ssh at all. `ssh -J vps root@<runner>` makes the VPS open a
          # host-originated connection on 22, which this policy-drop chain
          # would otherwise swallow — the matching cloud rule in
          # tofu/modules/hetzner-firewall is necessary and NOT sufficient.
          #
          # Scoped to those addresses, one rule each, from infra.runnerIPv4s.
          # The runners are not on the tailnet (see
          # docs/superpowers/specs/2026-09-18-ci-runner-host-design.md — the
          # input chain below accepts iifname tailscale0 unconditionally, so a
          # runner there would reach every port on this box), which makes this
          # jump the permanent admin path rather than install scaffolding.
          ${runnerSshRules}
          # 67 is the DHCP client renewing its lease.
          udp dport { 53, 67, 123, 443, 3478, 7844, 41641 } ct state new accept

          # See the input chain: this is IPv6's link layer, not a courtesy.
          icmpv6 type {
            destination-unreachable,
            packet-too-big,
            time-exceeded,
            parameter-problem,
            nd-router-solicit,
            nd-neighbor-solicit,
            nd-neighbor-advert,
            echo-request
          } accept
          icmp type echo-request accept

          limit rate 10/second burst 50 packets log prefix "DROP_out: "
          counter drop
        }

        chain forward {
          type filter hook forward priority filter; policy drop;

          ct state { established, related } accept

          # Container egress, and container-to-container across the proxy
          # network. Traffic arriving from the internet has iifname eth0 and is
          # NOT matched by these, so they cannot open a published port.
          iifname "docker0" accept
          iifname "br-*" accept

          # The tailnet reaches every published port: dozzle on 8080 is
          # tailnet-only precisely because it is absent from the list below.
          iifname tailscale0 accept

          ct state invalid drop

          # See `conn_per_source`. Published ports reached by docker's DNAT
          # are counted here; the ones its userland proxy carries, in input.
          meta nfproto ipv4 ct state new add @conn_per_source { ip saddr ct count over 128 } counter drop

          # From anywhere else, the published container ports that are meant
          # to be public. DNAT has already happened, but these services all map
          # host port to the same container port, so the destination port
          # still reads true. 80 and 443 are not here: caddy is a host service,
          # so they arrive on input.
          #   25    smtp          465  smtps
          #   587   submission    993  imaps
          #   25565 mc-router, in front of every minecraft world
          tcp dport {
            25,
            465,
            587,
            993,
            25565
          } ct state new accept

          limit rate 10/second burst 50 packets log prefix "DROP_fwd: "
          counter drop
        }
      }
    '';
  };
  assertions = [
    {
      assertion = !config.networking.nftables.flushRuleset;
      message = ''
        networking.nftables.flushRuleset must stay false. The flush wipes the
        tables docker owns, and docker only rebuilds them when dockerd starts —
        running containers survive, and the NEXT container start fails with
        "iptables: No chain/target/match by that name". See the comment above.
      '';
    }
  ];
}
