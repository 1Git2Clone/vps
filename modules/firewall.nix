# ==============================================================================
# Firewall
# ==============================================================================
# Ported from terraform/modules/hetzner-firewall, which still exists in tofu/
# and remains the outer layer — this is the inner one. The two are kept
# deliberately similar; the edge firewall is what survives a misconfiguration
# here, and this is what survives a misconfiguration there.
#
# FILTER ONLY, NO NAT. Every service binds the address and port it is reached
# on (caddy binds the public and the tailnet address separately, forgejo binds
# 22), and rootless podman uses pasta, so nothing is rewritten or forwarded.
{ config, lib, ... }:
let

  # One rule per loopback port (infra.loopbackPorts): only the uids in
  # infra.loopbackClients may open it, caddy's alone by default.
  loopbackRules = lib.concatStringsSep "\n          " (
    lib.mapAttrsToList (
      name: port:
      let
        clients = config.infra.loopbackClients.${name} or [ "caddy" ];
        uids = lib.concatMapStringsSep ", " (c: toString config.users.users.${c}.uid) clients;
      in
      "meta l4proto tcp ct state new fib daddr type local ct original proto-dst ${toString port} meta skuid != { ${uids} } counter name loopback_refused reject with tcp reset"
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
  # shortcut: SYNPROXY would take spoofed SYNs out of conntrack entirely;
  # revisit if a flood ever outgrows the numbers above.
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

    # DO NOT set this back to true: the flush also wipes the tables tailscale
    # owns. The ruleset below deletes and recreates only its own table.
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

        chain input {
          type filter hook input priority filter; policy drop;

          iifname lo accept
          ct state { established, related } accept
          iifname tailscale0 accept

          # Packets that belong to no connection conntrack can make sense of
          # (a stray ACK, a bad flag combination). Dropped before the log rule
          # below so a flood of them is not a flood of log lines too.
          ct state invalid drop

          # See `conn_per_source`.
          meta nfproto ipv4 ct state new add @conn_per_source { ip saddr ct count over 128 } counter drop

          # The SSH tarpit (modules/tarpit.nix): endlessh-go, not an sshd.
          # 2222 is here because publicly it IS the tarpit; the real sshd
          # listens on the tailnet address only, which `iifname tailscale0
          # accept` above already admits.
          tcp dport { 222, 2022, 2222, 22222 } ct state new accept

          # Tailscale's own transport, so peers can find a direct path instead
          # of falling back to a DERP relay over 443.
          udp dport 41641 ct state new accept

          # Public services. Forgejo's ssh is 22.
          tcp dport {
            22,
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
          # tests/loopback-isolation.nix runs this exact ruleset.
          ${loopbackRules}

          # FORGEJO REACHES NO OTHER LOOPBACK PORT than its own HTTP port
          # (internal API): a webhook's delivery log shows the response body.
          meta l4proto tcp ct state new ct original ip daddr 127.0.0.0/8 meta skuid ${toString config.infra.serviceId.forgejo} ct original proto-dst != ${toString config.infra.loopbackPorts.forgejo} counter name loopback_refused reject with tcp reset
          meta l4proto tcp ct state new ip6 daddr ::1 meta skuid ${toString config.infra.serviceId.forgejo} reject with tcp reset
          # Only root and kuma may open the tailnet address: caddy trusts it as a tailnet peer.
          meta l4proto tcp ct state new ip daddr ${config.infra.tailnetIPv4} meta skuid != { 0, ${toString config.infra.serviceId.uptime-kuma} } counter name loopback_refused reject with tcp reset
          udp dport 443 ip daddr ${config.infra.tailnetIPv4} meta skuid != { 0, ${toString config.infra.serviceId.uptime-kuma} } counter name loopback_refused reject

          oifname lo accept
          ct state { established, related } accept
          oifname tailscale0 accept


          # 443 also carries lego's ACME calls and the tailscale DERP fallback.
          tcp dport { 53, 80, 443 } ct state new accept
          # Only postfix delivers mail; anything else on port 25 is spam from our IP.
          tcp dport 25 meta skuid ${toString config.users.users.postfix.uid} ct state new accept

          # 67 is the DHCP client renewing its lease.
          udp dport { 53, 67, 123, 443, 3478, 41641 } ct state new accept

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

        # Nothing on this host routes: no bridges, no exit node.
        chain forward {
          type filter hook forward priority filter; policy drop;
          counter drop
        }
      }
    '';
  };
  assertions = [
    {
      assertion = lib.all (c: config.users.users.${c}.uid != null) (
        lib.concatLists (lib.attrValues config.infra.loopbackClients)
      );
      message = "Every infra.loopbackClients user needs a fixed uid for the firewall.";
    }
    {
      assertion = !config.networking.nftables.flushRuleset;
      message = ''
        networking.nftables.flushRuleset must stay false: the flush also
        wipes the tables tailscale owns.
      '';
    }
  ];
}
