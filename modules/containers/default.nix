# Containers: rootless podman, one system user per service (pasta networking,
# no bridges, no daemon). Each user's subuid block is fixed, so file ownership
# inside a container maps to a known host uid. Data is bind-mounted from
# /var/lib/<user>/..., never a named volume.
{ config, lib, ... }:

let
  cfg = config.virtualisation.oci-containers;

  # user -> first subuid. Clear of ids.nix's 1000000 block and under the
  # ustar ceiling (2097151).
  rootless = {
    minecraft = 1100000;
    webmail = 1165536;
  };
in
{
  imports = [
    ./anubis.nix
    ./caddy.nix
    ./forgejo.nix
    ./grafana.nix
    ./jar-relay.nix
    ./kuma.nix
    ./mailserver.nix
    ./admin.nix
    ./mc-router.nix
    ./minecraft.nix
    ./navidrome.nix
    ./oauth2-proxy.nix
    ./searxng.nix
    ./serenity-bot.nix
    ./sillytavern.nix
    ./tempo.nix
  ];

  # Every registry image is pinned by digest (a tag is a pointer anyone who can
  # push may move), and every container has a memory ceiling (no swap here).
  assertions =
    lib.mapAttrsToList (name: c: {
      assertion = lib.any (lib.hasPrefix "--memory=") c.extraOptions;
      message = "container ${name} has no --memory limit";
    }) cfg.containers
    ++ lib.mapAttrsToList (name: c: {
      assertion = c.imageFile != null || lib.hasInfix "@sha256:" c.image;
      message = "container ${name} pulls ${c.image} by tag; pin it as <tag>@sha256:<digest>";
    }) cfg.containers;

  virtualisation.oci-containers.backend = "podman";

  users.users = lib.mapAttrs (name: sub: {
    isSystemUser = true;
    group = name;
    uid = config.infra.serviceId.${name};
    home = "/var/lib/${name}";
    createHome = true;
    linger = true;
    subUidRanges = [
      {
        startUid = sub;
        count = 65536;
      }
    ];
    subGidRanges = [
      {
        startGid = sub;
        count = 65536;
      }
    ];
  }) rootless;

  # compose's restart: unless-stopped; the module defaults to on-failure.
  systemd.services = lib.mapAttrs' (
    name: _:
    lib.nameValuePair "podman-${name}" {
      serviceConfig = {
        Restart = lib.mkForce "always";
        RestartSec = 5;
      };
    }
  ) cfg.containers;
}
