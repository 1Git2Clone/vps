# mc-router: the one public door to every Minecraft world, native on the host.
# It reads the hostname from the handshake and proxies to that world's
# loopback port. A login to a sleeping world POSTs to minecraft-scaler and
# holds the player until it is up; 20 minutes after the last player leaves it
# asks to stop it.
#
# Only whitelisted players wake a world: the allowlist is rebuilt from the
# worlds' own whitelist.json at every start, so after `/whitelist add`,
# restart mc-router (the admin page does) before that player can WAKE one.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (config.infra) domain;

  mc-router = pkgs.buildGo127Module rec {
    pname = "mc-router";
    version = "1.50.1";
    src = pkgs.fetchFromGitHub {
      owner = "itzg";
      repo = "mc-router";
      rev = "v${version}";
      hash = "sha256-bOvyY3k7Ku5uvermzpen7a6pvynxP94Mm855gPLWHIg=";
    };
    vendorHash = "sha256-pQN47pNbNahJWCDBq6lt1OW9o1cELxvy+iQSICMbAcc=";
    subPackages = [ "cmd/mc-router" ];
    doCheck = false;
  };

  world = w: "127.0.0.1:${toString config.infra.loopbackPorts."${w}-game"}";

  allowDeny = "/run/mc-router/allow-deny.json";
  whitelists = map (w: "/var/lib/minecraft/${w}/whitelist.json") config.minecraftCap.worlds;

  # An EMPTY allowlist lets everyone through in mc-router (it falls back to the
  # denylist), so the list always carries one entry that matches nobody. No
  # readable whitelist, or a malformed one, then means nobody wakes a world
  # rather than anybody.
  nobody = "00000000-0000-0000-0000-000000000001";
  buildAllowDeny = pkgs.writeShellScript "mc-router-allow-deny" ''
    mkdir -p /run/mc-router
    files=()
    for f in ${lib.escapeShellArgs whitelists}; do
      [ -r "$f" ] && files+=("$f")
    done
    # /dev/null first: with no files, jq -s would read stdin.
    if ! ${pkgs.jq}/bin/jq -s '{global: {allowlist: ([.[][] | {uuid}] | unique) + [{uuid: "${nobody}"}]}}' \
      /dev/null "''${files[@]}" > ${allowDeny}.tmp; then
      echo "mc-router-allow-deny: a whitelist did not parse, nobody can wake a world" >&2
      echo '{"global": {"allowlist": [{"uuid": "${nobody}"}]}}' > ${allowDeny}.tmp
    fi
    chmod 0644 ${allowDeny}.tmp
    mv ${allowDeny}.tmp ${allowDeny}
    echo "mc-router-allow-deny: $(${pkgs.jq}/bin/jq '.global.allowlist | length - 1' ${allowDeny}) players may wake a world"
  '';
in
{
  users.users.mc-router = {
    isSystemUser = true;
    group = "mc-router";
    uid = config.infra.serviceId.mc-router;
  };

  systemd.services.mc-router = {
    wantedBy = [ "multi-user.target" ];
    after = [
      "network.target"
      "minecraft-scaler.service"
    ];
    environment = {
      PORT = "25565";
      MAPPING = lib.concatStringsSep "," [
        "minecraft.${domain}=${world "minecraft"}"
        "mc.${domain}=${world "minecraft"}"
        "mc2.${domain}=${world "minecraft2"}"
        "mc3.${domain}=${world "minecraft3"}"
        "mc4.${domain}=${world "minecraft4"}"
        "mc5.${domain}=${world "minecraft5"}"
      ];
      # Bare-IP joins.
      DEFAULT = world "minecraft";
      AUTO_SCALE_WEBHOOK_URL = "http://127.0.0.1:${toString config.infra.loopbackPorts.minecraft-scaler}/scale";
      AUTO_SCALE_DOWN_AFTER = "20m";
      # A modded world takes well over the 60s default to boot.
      AUTO_SCALE_WEBHOOK_WAKE_TIMEOUT = "3m";
      AUTO_SCALE_ASLEEP_MOTD = "Asleep. Join to wake it up";
      AUTO_SCALE_LOADING_MOTD = "Waking up, join again in a minute";
      AUTO_SCALE_ALLOW_DENY = allowDeny;
    };
    serviceConfig = config.infra.hardening // {
      ExecStartPre = [ "+${buildAllowDeny}" ];
      ExecStart = "${mc-router}/bin/mc-router";
      User = "mc-router";
      Group = "mc-router";
      RuntimeDirectory = "mc-router";
      AmbientCapabilities = "CAP_NET_BIND_SERVICE";
      CapabilityBoundingSet = "CAP_NET_BIND_SERVICE";
      # It shuts down cleanly on SIGINT only.
      KillSignal = "SIGINT";
      Restart = "always";
      RestartSec = 5;
      MemoryMax = "128M";
    };
  };
}
