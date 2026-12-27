# ==============================================================================
# Uptime Kuma — status page
# ==============================================================================
# Reached only through caddy. It publishes no port. The public status page is
# status.<domain>. The admin dashboard and login are tailnet-only: caddy
# closes /socket.io/ on the public listener and opens it on the tailnet copy
# of the same name (see the status sites in modules/containers/caddy.nix).
#
# NOTE ON THE ADMIN ACCOUNT: uptime-kuma has no environment variable or config
# file that seeds it — the first visitor to the fresh instance is prompted to
# create the account, and after that the setup route is closed. So unlike
# grafana and dozzle there is nothing to put in sops here; create the account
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
  inherit (config.infra) domain proxyNetwork publicIPv4;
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
  virtualisation.oci-containers.containers.kuma = {
    # Bump with: curl -sS 'https://hub.docker.com/v2/repositories/louislam/uptime-kuma/tags?page_size=20&ordering=last_updated'
    image = "louislam/uptime-kuma:2.5.11@sha256:7554dba313c84e44fee921ef3b5626ba1c711e412e82815e8c957517026112a9";
    # Loopback only, for caddy on the host; see infra.loopbackPorts.
    ports = [ "127.0.0.1:${toString config.infra.loopbackPorts.kuma}:3001" ];
    volumes = [ "kuma_data:/app/data" ];
    networks = [ proxyNetwork ];

    # The SMTP monitor has to leave the box and come back.
    #
    # mailserver.nix sets that container's hostname to smtp.<domain>, which it
    # must — PTR, HELO and the MX target all have to agree (§4). Docker then
    # registers that name on the proxy network's embedded DNS, where it
    # SHADOWS public DNS for every container on the network. kuma is one of
    # them, so its SMTP check was resolving to a bridge address and testing
    # the container directly: never the edge firewall, never host nftables,
    # never the DNAT, never the published port. It would have stayed green
    # through a firewall change that hid the MX from the entire internet.
    #
    # It also produced a four-minute false outage on 2026-09-16. Recreating
    # the mailserver moved it to a new bridge IP, kuma held the old one, and
    # docker had meanwhile handed that address to webmail — which listens on
    # 80, hence ECONNREFUSED rather than a timeout. Real downtime was 16s.
    #
    # Pinning the NAME to the public IP fixes both without touching the
    # monitor: the hostname still matches a certificate SAN, so the monitor
    # keeps verifying the cert under STARTTLS. Setting the monitor's hostname
    # to the literal IP instead would have broken exactly that — the cert
    # carries eight DNS SANs and no IP SAN, so verification would fail and the
    # only way out would be turning TLS checking off.
    extraOptions = [ "--add-host=smtp.${domain}:${publicIPv4}" ];
  };

  systemd.services.kuma-check = {
    description = "Probe the public status page and report to healthchecks.io";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe kumaCheck;
    };
  };

  systemd.timers.kuma-check = {
    description = "Probe the public status page every five minutes";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      Persistent = false;
      RandomizedDelaySec = "30s";
    };
  };
}
