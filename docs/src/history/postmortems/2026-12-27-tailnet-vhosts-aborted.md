# 2026-12-27 — every tailnet vhost aborted after a nixpkgs bump

**Impact:** every request a tailnet device made to caddy's tailnet listener was
aborted with no response: dozzle, grafana, syncthing, music, search, webmail,
auth, and the tailnet copies of `git.` and `status.` (which split DNS sends
there). Public sites were unaffected. From deploy 2 (~02:06 EET) until caddy
moved to the host.
**Trigger:** a nixpkgs bump (`chore(flake): bump nixpkgs to 2026-12-23`),
deployed alone. It took Docker 29.9.1 → 29.10.2.
**Root cause:** after the bump, tailnet traffic that `inet nixos-fw
prerouting` DNAT'd to caddy's pinned bridge address (`172.18.0.2`) reached
caddy with source `172.18.0.1`, the bridge gateway. caddy's tailnet listener
aborts every peer that is neither a tailnet address nor kuma's client
certificate, so it aborted all of them. **Docker's change is not identified**:
the 29.10.0–29.10.2 release notes name no NAT change. Our own rule was intact.
**Detected by:** hand, from the laptop. Not by monitoring; see below.

---

## Timeline

All times EET.

| Time   | Event                                                                                                                        |
| ------ | ---------------------------------------------------------------------------------------------------------------------------- |
| ~02:06 | Deploy 2 (nixpkgs bump) activates. Every container restarts. OpenSSH on the box is 10.6.                                     |
| 02:08  | Deploy reported done.                                                                                                        |
| 02:09  | `curl https://git.hu-tao.dev/` from the laptop over the tailnet: `HTTP/2 stream 1 reset`. `hu-tao.dev` answers 200.          |
| 02:10  | `systemctl --failed`: only `pages-pull`. Not explained by this: it reaches `git.` by the public address.                     |
| 02:11  | caddy's log: the laptop's requests arrive from `172.18.0.1`, `status: 0`, duration 0, i.e. aborted by the tailnet check.     |
| 02:12  | `nft list chain inet nixos-fw prerouting`: the DNAT to `172.18.0.2:8443` is loaded; caddy is at `172.18.0.2`; tailscale0 up. |
| 02:13  | Docker 29.9.1 → 29.10.2 found in the bump. Decision: take caddy off Docker rather than work around its NAT a third time.     |

## Why it was not caught

- **Kuma stayed green.** Its tailnet monitors reach `https://<name>:8443` from
  the proxy bridge with a client certificate, so they never take the
  `tailscale0` path that broke. Every tailnet monitor tested a path no tailnet
  user uses.
- **The deploy's own check passed.** deploy-rs confirms the box is reachable
  and units are active; all were.
- **The checklist for deploy 2** was `ssh -V`, `systemctl --failed` and the
  status page. The status page is public.

## What changed

- caddy is a hardened host service (`modules/containers/caddy.nix`): own user
  at the container's uid, `ProtectSystem=strict`, `CAP_NET_BIND_SERVICE` only,
  a syscall filter. The tailnet prerouting is a plain `redirect` to its own
  socket, and nothing sits between it and a client. See
  [Caddy runs on the host](../../architecture/network.md#caddy-runs-on-the-host).
- Its backends are published on 127.0.0.1 (`infra.loopbackPorts`), and the
  firewall's output chain lets caddy's uid alone connect to them.
  `tests/loopback-isolation.nix` proves it on the real ruleset.
- Containers no longer reach grafana's or syncthing's ports at all; the bridge
  rule that existed for caddy is down to kuma's 8443.
- The direction: services leave Docker one at a time, each to its NixOS module
  where one exists and rootless Podman otherwise (`tests/rootless-podman.nix`
  proves that model), until Docker has no tenants.

## Still open

- A monitor on the tailnet path itself. Kuma cannot provide it from a
  container; it needs a probe from a tailnet device.
- What Docker 29.10 changed. Moot once Docker is gone, but it decides whether
  the next container to leave can be urgent or not.
