# ==============================================================================
# Uptime Kuma — status page
# ==============================================================================
# A NATIVE HOST SERVICE since 2026-12-27 (services.uptime-kuma). It listens on 127.0.0.1 only
# (`infra.loopbackPorts.kuma`), a port the firewall lets caddy's uid alone
# open. Its monitors leave like any host process: public names resolve to this
# host's public address. Tailnet-only names resolve to the tailnet address, so
# those probes leave from it and caddy sees a tailnet peer.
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
in
{
  # Upstream module, but a fixed uid instead of DynamicUser: the firewall lets
  # only this uid (and root) open the tailnet address.
  users.users.uptime-kuma = {
    isSystemUser = true;
    uid = config.infra.serviceId.uptime-kuma;
    group = "uptime-kuma";
  };
  systemd.services.uptime-kuma.serviceConfig = {
    # DynamicUser stays on for its sandbox; it picks up the static user by name.
    User = "uptime-kuma";
    Group = "uptime-kuma";
  };

  services.uptime-kuma = {
    enable = true;
    settings.PORT = toString config.infra.loopbackPorts.kuma;
  };

  systemd = {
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
