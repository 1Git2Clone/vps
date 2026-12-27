<!-- markdownlint-disable-file MD025 -->

# Summary

[Introduction](introduction.md)

# Architecture

- [Hosts and boot](architecture/hosts.md)
- [Network and trust boundaries](architecture/network.md)
- [The tailnet policy](architecture/tailnet.md)
- [CI runner isolation](architecture/runner.md)
- [TLS, DNS and mail](architecture/tls-dns-mail.md)
- [The service stack](architecture/services.md)
- [Access control](architecture/access-control.md)
- [Identity model](architecture/identity.md)
- [Data and backups](architecture/data.md)
- [Secrets](architecture/secrets.md)
- [Observability](architecture/observability.md)

# Minecraft

- [Playing](minecraft/playing.md)
  - [World 1: Gemstones](minecraft/worlds/mc1.md)
  - [World 2: Zombies](minecraft/worlds/mc2.md)
  - [World 3: Vanilla+](minecraft/worlds/mc3.md)
  - [World 4: Gemstones Lite](minecraft/worlds/mc4.md)
  - [World 5: Gemstones Classic](minecraft/worlds/mc5.md)
- [How the servers are set up](minecraft/servers.md)
- [Working on the packs](minecraft/packs.md)

# Operations

- [Deploying](operations/deploying.md)
- [Provisioning a machine](operations/provisioning.md)
- [CI](operations/ci.md)
- [Pages](operations/pages.md)
- [Runbook](operations/runbook.md)
- [Upgrading a service](operations/upgrades.md)
- [Failure modes and recovery](operations/recovery.md)
- [Development](operations/development.md)
- [Rust CLI scripts: living requirements](operations/rust-scripts.md)

# History

- [Migration off Ubuntu](history/migration.md)
- [Postmortems](history/postmortems/index.md)
  - [2026-09-16 — flake update rollback](history/postmortems/2026-09-16-flake-update-rollback.md)
  - [2026-12-27 — tailnet vhosts aborted](history/postmortems/2026-12-27-tailnet-vhosts-aborted.md)
