# Network and trust boundaries

Traffic reaches the VPS through three doors, and each service sits behind
exactly one of them.

```mermaid
flowchart TB
    net(("Internet"))
    tailnet(("Tailnet"))

    net --> edge["<b>Door 1</b> · Hetzner edge firewall<br/><code>tofu/modules/hetzner-firewall</code>"]
    edge --> nft["<b>Door 2</b> · host nftables<br/><code>modules/firewall.nix</code>"]
    tailnet --> pol["<b>Door 3</b> · tailnet policy file<br/><code>tofu/tailscale-policy.hujson</code>"]
    pol --> ts["tailscale0<br/>accepted wholesale on input"]

    nft --> inp["input hook"]
    nft --> fwd["prerouting DNAT → forward"]
    ts --> inp

    inp --> hostsvc["host namespace<br/>sshd :2222 · grafana :3000<br/>tempo :4317/4318 · pgbouncer :6432<br/>syncthing GUI :8384<br/>tarpit :222/2022/22222"]
    fwd --> dock["docker networks<br/><code>proxy</code> · <code>botnet</code> · <code>mc</code>"]
    dock --> caddy["caddy"]
    caddy --> pub["public vhosts :443"]
    caddy --> priv["tailnet vhosts :8443"]

    classDef door fill:#2d4a7c,stroke:#16233c,color:#fff
    class edge,nft,pol door
```

## The two firewalls

The edge firewall (`tofu/`) and the host firewall (`modules/firewall.nix`) are
kept deliberately similar: **each is what survives a misconfiguration of the
other.** A port opened at one but not the other is still closed. When something
is unreachable, check both.

## Floods below the edge's radar

Hetzner's edge filters volumetric floods. What it lets through is still enough
to hurt a single box, so `modules/firewall.nix` covers the gap:

- **Spoofed SYN floods vs the conntrack table.** Every accepted SYN to an open
  port is tracked until it times out. With the kernel defaults (262,144
  entries, 120 s per unanswered SYN), about 2,200 spoofed SYNs a second, roughly
  1 Mbit/s, fill the table. After that every new connection is dropped,
  including the tailnet's SSH. The table is now 1,048,576 and the SYN timeouts
  20 s, which puts the threshold at roughly 50,000 a second (~25 Mbit/s). Above
  that, filtering is the edge's job. Check headroom with
  `sysctl net.netfilter.nf_conntrack_count net.netfilter.nf_conntrack_max`.
- **One address, at most 128 open connections** (`conn_per_source`), on both
  hooks. Caddy's zones count requests, not sockets, so nothing else stopped one
  client from parking thousands of slow connections (slowloris). Closed
  connections free their slot at once. `nft list set inet nixos-fw
conn_per_source` shows who is counted.
- **Drop logging is sampled** at 10 lines a second. Junk to a closed port is the
  cheapest flood there is, and an unlimited `log` rule turned each packet into
  a journald write. The counters still count everything. `ct state invalid`
  packets are dropped before the log rule.

Bandwidth spent on large downloads is capped one layer up, in caddy, by one
bucket shared by every client; see
[Access control](access-control.md#rate-limiting-every-site-by-default).

## input vs forward — the single most load-bearing fact

A published container port is **DNAT'd in prerouting and then forwarded** — it
never touches the input hook. Docker writes its own accepts into the
`ip filter` table; in nftables _every_ table's chain runs, and an accept in
docker's table cannot rescue a packet that `table inet nixos-fw` drops. So:

- A service's **published port belongs in the forward allow-list**, not input.
  Getting it backwards yields a port the internet can reach that the firewall
  never authorised.
- **Host-namespace services** (sshd on 2222, grafana, tempo, pgbouncer,
  syncthing, the SSH tarpit, prometheus) are on the **input** hook.
- `networking.nftables.flushRuleset` **must stay false**. The default flushes
  the entire ruleset — including the tables docker owns — on every reload, and
  docker only rebuilds them when `dockerd` starts. The symptom is latent:
  running containers keep working, the _next_ container start fails with
  `iptables: No chain/target/match by that name`, and recovery is
  `systemctl restart docker`.

This boundary is also why fail2ban jails for containerised services set
`chain_hook = forward`, which carries a sharp edge of its own — see
[Failure modes](../operations/recovery.md#the-fail2ban-blast-radius).

## Docker networks

| Network  | Subnet                   | Purpose                                                                                                                                                                                                                                                                                |
| -------- | ------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `proxy`  | `172.18.0.0/16` (pinned) | the containers caddy proxies to, which reach each other here by container name. caddy itself is a host service and reaches them through 127.0.0.1 ports (`infra.loopbackPorts`)                                                                                                        |
| `botnet` | `172.30.0.0/24` (pinned) | the discord bot + its redis, isolated from the proxy. Pinned because `infra.botGateway` (172.30.0.1) is a literal in the bot's `DATABASE_URL`, its OTLP endpoint, and the firewall's input rule                                                                                        |
| `mc`     | `172.31.0.0/24` (pinned) | mc-router (pinned at 172.31.0.2) and the Minecraft worlds behind it, which get addresses from `172.31.0.128/25` so they can never take mc-router's. Pinned because the firewall's input rule and `minecraft-scaler` (on the gateway, 172.31.0.1:25580) admit mc-router's address alone |

`proxy` was pinned (#43) so caddy could sit at a fixed `172.18.0.2`, the
address the tailnet DNAT sent to. caddy left Docker on 2026-12-27 (see
[Caddy runs on the host](#caddy-runs-on-the-host)), and the pin stays so the
network needs no recreation. The subnet is the one docker's pool had already
assigned, so the `172.16.0.0/12` trust settings still cover it, and its gateway
`172.18.0.1` (`infra.proxyGateway`) is where caddy's requests now arrive from.

`modules/containers/default.nix` creates each network as a oneshot systemd unit
that every container on it `requires`, so a container can never start onto a
network that does not exist yet.

`infra.dockerBridgeGateway` (172.17.0.1) is a third address that matters: it is
how a container reaches a service in the **host's** network namespace. caddy
used it for grafana:3000 and syncthing's GUI:8384 while it was a container; it
reaches both on loopback now. It is **observed,
not enforced** — deliberately not pinned with the daemon's `bip` setting, even
though pinning is what `botSubnet`/`botGateway` do for a network this repo
creates itself. `bip` is daemon config, so setting it restarts `docker.service`,
which stops every container. A wrong value here costs one failed container
start and a rollback; pinning it costs a full container restart on every deploy
that touches the line.

The one bridge-to-host rule left for the proxy network is kuma's: it monitors
the tailnet vhosts at `https://<name>:8443` from the proxy bridge.

```nft
iifname "br-*" ip saddr != { 172.30.0.0/24, 172.31.0.0/24 } tcp dport 8443
```

Until 2026-12-27 the same rule also admitted 3000 (grafana) and 8384
(syncthing's GUI), because caddy, a container then, reached both from the
bridge. caddy reaches them on loopback now, so **no container can reach either**.
The bot's and the worlds' subnets are subtracted because they run code from
strangers: the bot ships arbitrary text to a third-party model, and the worlds
run mods off Modrinth. The rest of the proxy bridge is still admitted to 8443,
where caddy aborts any peer that is neither a tailnet address nor kuma's client
certificate.

The rule is **IPv4-only** (`ip saddr`). That is free while docker's bridges
here carry no IPv6, but turning on docker IPv6 would need an `ip6 saddr !=`
sibling or kuma's tailnet monitors go dark over v6.

## Caddy runs on the host

Since 2026-12-27 caddy is a hardened systemd service (`modules/containers/caddy.nix`),
not a container: its own user at the uid the container ran as, `ProtectSystem=strict`,
`CAP_NET_BIND_SERVICE` and nothing else, a syscall filter, and a filesystem view
of exactly the certificates, kuma's public certificate and the pages volume
(bind-mounted read-only). It binds 80, 443 and the tailnet listeners itself, so
nothing sits between it and a client. Docker 29.10 had started rewriting the
source of tailnet traffic DNAT'd into the proxy bridge to `172.18.0.1`, and the
tailnet listener aborts any peer that is not a tailnet address; see the
[postmortem](../history/postmortems/2026-12-27-tailnet-vhosts-aborted.md).

Every backend it proxies to is published on **127.0.0.1 only**, at a port from
one table, `infra.loopbackPorts` (`modules/options.nix`), read by both caddy
and the container. The firewall's output chain makes those ports **caddy's
alone**:

```nft
meta l4proto tcp ct state new ct original ip daddr 127.0.0.1 ct original proto-dst { <loopbackPorts> } meta skuid != <caddy's uid> counter name loopback_refused reject with tcp reset
```

Any other process on the host, root included, is reset, so a compromised host
service cannot walk into forgejo or webmail past Anubis and the sign-in. It
matches the connection's **original** destination, so it holds even if docker
DNATs a loopback connection before this hook. `tests/loopback-isolation.nix`
boots the real `firewall.nix` and proves both sides: caddy's uid gets through,
another service's uid and root are refused by that rule (its counter), and a
port outside the table is untouched.

Containers still reach each other over the shared proxy bridge. Each one gets
that isolation as it moves off Docker.

## Tailscale

The tailnet interface is accepted **wholesale** on the input hook, which is how
the tailnet-only services (grafana, tempo, dozzle, pgbouncer, syncthing GUI)
are kept private — by the _absence_ of an internet rule, not by their bind
address. Several bind `0.0.0.0` and rely entirely on this.

That is also why door 3 is a policy file and not an nftables rule. **nftables
cannot tell tailnet peers apart**: every packet off `tailscale0` looks the same
to it, so "which peers may reach what" is a question this layer is structurally
unable to answer. `tofu/tailscale-policy.hujson` is the layer that can, and it
narrows the VPS to eleven ports for the owner account — 6432 and 4317/4318 are
no longer tailnet-reachable at all. See
[The tailnet policy](tailnet.md).

Tailscale SSH is **off** (`tailscale set --ssh=false`). With it on, tailscaled
owned port 22 on the tailnet address, and once split DNS sent `git.` there on
tailnet devices, git over ssh landed on Tailscale SSH instead of forgejo.
Administration, deploys and the runner's jump hop all use sshd on 2222 with an
ordinary key.

**sshd is on the tailnet address only.** It listens on `<tailnet address>:2222`
and nowhere else; on the public address, 2222 belongs to the tarpit, which
binds the public IPv4 alone. So off the tailnet 2222 trickles an endless
banner, and on it, it logs you in. Nothing filters this: each address simply
has one listener, and no firewall mistake can put sshd on the internet. Both
binds survive a boot where tailscaled is slow, because
`net.ipv4.ip_nonlocal_bind` lets them bind an address the box does not hold
yet. Off the tailnet the way in is the Hetzner console, where root and hutao
have passwords.

Three of those services also answer by name — `dozzle.`, `grafana.` and
`syncthing.` — and that is the same mechanism wearing a hat. Caddy runs a
**second listener** on `infra.tailnetHttpsPort` (8443) carrying those three
vhosts, **plus tailnet copies of `git.` and `status.`** with their admin paths
open (see [split DNS](tailnet.md#split-dns-for-the-half-public-names)). caddy
binds it on every address, and it is kept private by being in neither
allow-list.

What makes the URL portless is a `nat` prerouting chain:

```text
type nat hook prerouting priority -110; policy accept;
iifname tailscale0 tcp dport 443 redirect to :8443
iifname tailscale0 tcp dport 80  redirect to :8880
iifname tailscale0 udp dport 443 redirect to :8443
```

**A plain `redirect`, and caddy sees the client.** caddy is a host service, so
the redirect delivers the connection to caddy's own socket with the client's
source untouched, over IPv4 and IPv6 alike. While caddy was a container this
was a `redirect` to docker-proxy, which reconnected from the bridge gateway, so
every tailnet request read `172.18.0.1` (#43). Then it was a DNAT to caddy's
pinned bridge address, until Docker 29.10 rewrote that source too
(2026-12-27).

The udp line is HTTP/3. The tailnet listener speaks it too, and its sites
advertise `h3=":443"` rather than caddy's default `h3=":8443"`: udp 8443 sent
directly over the tailnet did not get through when measured, while udp 443
through the old redirect did. A browser that learned the public listener's
`h3=":443"` takes the same path once split DNS points `git.` or `status.` at the
tailnet address. Without the udp rule that traffic hung — Forgejo's webpack
chunk loads failed on it — and with docker's rule it would reach the public
listener, whose copies of those names close the admin paths.

**Known quirk, unexplained:** udp 8443 sent directly over the tailnet did not
reach caddy while it was a container, while tcp 8443 direct and udp 443 through
the redirect both did. caddy is on the host now, so docker's DNAT is no longer
in that path; worth re-measuring before relying on `h3=":8443"`.

Two details in those lines do all the work, and they are independent:

- **`iifname tailscale0`** is what keeps this off public traffic. A request
  arriving on the public interface never matches, so it reaches caddy's
  ordinary `:443` listener. This chain cannot affect a public vhost.
- **priority `-110`** is ten ahead of docker's `dstnat` at `-100`. caddy no
  longer publishes through docker, so docker has no rule for 443 to race; the
  priority stays so it never can while docker still runs here.

```mermaid
flowchart TB
    pkt["tcp dport 443"] --> iif{"which interface?"}

    iif -- "public" --> pub443["caddy :443<br/>public vhosts"] --> ok1(["200"])


    iif -- "tailscale0" --> rw["redirect 443 → :8443"]
    rw --> priv["caddy :8443<br/>tailnet vhosts"] --> ok2(["200"])


    classDef good fill:#1f6f43,stroke:#0d3a23,color:#fff
    class ok1,ok2,rw good
```

The names are plain A records to the box's `100.x` address
(`tofu/modules/cloudflare-dns`). A CNAME to the node's MagicDNS name would
avoid that literal — the trap `modules/containers/tempo.nix` documents — but
Tailscale does not publish `<node>.<tailnet>.ts.net` in public DNS (verified
2026-09-17: empty answers from 1.1.1.1, 9.9.9.9 and 8.8.8.8), so it resolves
only on a device whose MagicDNS is active and fails silently on one where it is
not. The literal is the lesser failure: it goes stale only when the machine is
replaced, and it goes stale loudly. The certificate covers the names as
ordinary SANs, because DNS-01 never asks whether a name resolves publicly.

## Why there is no private network

The two machines had a Hetzner private network. It was deleted on 2026-09-19,
and the reasoning is worth keeping because the shape recurs:

- It had **one member**. A private network with a single host is a subnet, not
  a topology.
- **hcloud firewalls do not filter private traffic.** Door 1 simply does not
  exist on that interface.
- The VPS input chain accepts nine ports **with no `iifname` qualifier**, so
  every one of them was reachable from the private interface as readily as from
  the internet.

Together that is a standing bypass of two of the three doors, waiting for a
second member to make it exploitable. The runner reaches the VPS over ordinary
public HTTPS instead, where all three doors apply and Caddy can read the
request. See [CI runner isolation](runner.md).
