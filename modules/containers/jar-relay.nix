# ==============================================================================
# jar-relay — Blunder Café's tip jars
# ==============================================================================
# A NATIVE HOST SERVICE, its own user, the shared sandbox. The Roblox game
# (rblx-chess) lets players tip each other by buying one of the jar owner's own
# game passes, and a game server cannot call roblox.com itself, so it asks this:
#
#   GET /passes/<userId>   header x-relay-secret   ->   [{"id": 123}, ...]
#   GET /health                                    ->   ok
#
# It only LISTS candidate pass ids. The game server reads every pass back from
# Roblox and keeps the ones the user made and has on sale, so a wrong answer
# here can never put someone else's pass in a jar. The shared secret only keeps
# strangers from using it as a free Roblox proxy (it refuses to start with one
# under 32 characters); the same value is the game's `jar_relay` secret in
# Creator Hub.
#
# On relay.<domain>, WITHOUT Anubis (`anubis = false` in caddy.nix): every
# caller is a Roblox game server's HttpService, which would fail a challenge.
# Outbound: games.roblox.com and apis.roblox.com, cached 5 minutes, at most
# four requests at a time.
{ config, jarRelay, ... }:

{
  sops.secrets.jar_relay_secret.key = "jar_relay/secret";
  sops.templates."jar-relay.env".content = ''
    RELAY_SECRET=${config.sops.placeholder.jar_relay_secret}
  '';

  users.users.jar-relay = {
    isSystemUser = true;
    uid = config.infra.serviceId.jar-relay;
    group = "jar-relay";
  };

  systemd.services.jar-relay = {
    description = "jar-relay, the game pass lister for Blunder Café's tip jars";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    before = [ "caddy.service" ];
    environment = {
      BIND = "127.0.0.1";
      PORT = toString config.infra.loopbackPorts.jar-relay;
    };
    serviceConfig = config.infra.hardening // {
      ExecStart = "${jarRelay}/bin/jar-relay";
      EnvironmentFile = config.sops.templates."jar-relay.env".path;
      DynamicUser = true; # sandbox; the static user above supplies the fixed uid
      User = "jar-relay";
      Group = "jar-relay";
      Restart = "always";
      RestartSec = 5;
      MemoryMax = "128M";
    };
  };
}
