# ==============================================================================
# Uptime Kuma — status page
# ==============================================================================
# A NATIVE HOST SERVICE since 2026-12-27, its own user, the
# shared sandbox (modules/hardening.nix). It listens on 127.0.0.1 only
# (`infra.loopbackPorts.kuma`), a port the firewall lets caddy's uid alone
# open. Its monitors leave like any host process: public names resolve to this
# host's public address, and the tailnet vhosts are probed at
# https://<name>:8443 with its client certificate (`tailnetCidr` in
# modules/containers/caddy.nix), since that address is not a tailnet one.
#
# The --add-host pin for smtp.<domain> went with the container: it existed
# because Docker's embedded DNS shadowed that name with the mailserver's
# bridge address. The host resolver has no such entry.
#
# Reached only through caddy. The public status page is
# status.<domain>. The admin dashboard and login are tailnet-only: caddy
# closes /socket.io/ on the public listener and opens it on the tailnet copy
# of the same name (see the status sites in modules/containers/caddy.nix).
#
# NOTE ON THE ADMIN ACCOUNT: uptime-kuma has no environment variable or config
# file that seeds it — the first visitor to the fresh instance is prompted to
# create the account, and after that the setup route is closed. So unlike
# grafana there is nothing to put in sops here; create the account
# immediately after the first deploy, before anyone else can.
#
# The self-hosted-status-page paradox is that it cannot report the one outage
# that matters most: its own host being down. kuma-check closes that — a timer
# probes the public page and pings healthchecks.io, so silence is the alert.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (config.infra) domain;
  pingUrlFile = config.sops.secrets.kuma_healthcheck_url.path;

  # /api/entry-page rather than the site root: the root answers 302 and only
  # this backend route answers 200 directly, so probing the root would read as
  # a failure forever.
  checkUrl = "https://status.${domain}/api/entry-page";

  kumaCheck = pkgs.writeShellApplication {
    name = "kuma-check";
    runtimeInputs = [ pkgs.curl ];
    text = ''
      # No retry logic by design: one bad probe is a data point, and the next
      # run is five minutes away.
      ping_url=$(cat ${pingUrlFile})
      [ -n "$ping_url" ] || exit 0

      code=$(curl -sS -o /dev/null -m 10 -w '%{http_code}' ${checkUrl} || echo 000)

      case "$code" in
        2??) curl -fsS -m 10 -o /dev/null "$ping_url" ;;
        *) curl -fsS -m 10 -o /dev/null --data-raw "HTTP $code" "$ping_url/fail" ;;
      esac
    '';
  };

  # ONE-TIME MOVE OFF DOCKER, run as root before every start and a no-op once
  # kuma.db exists here. The deploy that adds this unit removes docker-kuma,
  # and switch-to-configuration stops removed units before it starts new ones,
  # so the copy reads a closed database. It must never start empty: a fresh
  # kuma hands its admin account to whoever opens the dashboard first.
  # ponytail: delete when Docker goes; until then it costs one stat.
  migrateFromDocker = pkgs.writeShellScript "kuma-migrate-from-docker" ''
    dst=/var/lib/uptime-kuma
    src=/var/lib/docker/volumes/kuma_data/_data
    [ -e "$dst/kuma.db" ] && exit 0
    if [ ! -e "$src/kuma.db" ]; then
      echo "no kuma.db in $dst or $src; refusing to start an unclaimed kuma" >&2
      exit 1
    fi
    ${pkgs.coreutils}/bin/cp -a "$src/." "$dst/"
    ${pkgs.coreutils}/bin/chown -R kuma:kuma "$dst"
  '';
in
{
  users.users.kuma = {
    isSystemUser = true;
    uid = config.infra.serviceId.kuma;
    group = "kuma";
  };

  # The upstream module for the package, its environment and `ping` on PATH;
  # the serviceConfig is ours, so it starts from the shared sandbox like every
  # other native service rather than from upstream's DynamicUser one.
  services.uptime-kuma = {
    enable = true;
    settings.PORT = toString config.infra.loopbackPorts.kuma;
  };

  systemd = {
    services.uptime-kuma.serviceConfig = lib.mkForce (
      config.infra.hardening
      // {
        ExecStartPre = [ "+${migrateFromDocker}" ];
        ExecStart = "${config.services.uptime-kuma.package}/bin/uptime-kuma-server";
        User = "kuma";
        Group = "kuma";
        StateDirectory = "uptime-kuma";
        Restart = "always";
        RestartSec = 5;
        # The container's ceiling, kept.
        MemoryMax = "512M";
        # Node's JIT writes code it then runs; upstream's module says the same.
        MemoryDenyWriteExecute = false;
        # os.networkInterfaces() lists interfaces over netlink.
        RestrictAddressFamilies = config.infra.hardening.RestrictAddressFamilies ++ [ "AF_NETLINK" ];
      }
    );

    services.kuma-check = {
      description = "Probe the public status page and report to healthchecks.io";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe kumaCheck;
      };
    };

    timers.kuma-check = {
      description = "Probe the public status page every five minutes";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*:0/5";
        Persistent = false;
        RandomizedDelaySec = "30s";
      };
    };
  };
}
