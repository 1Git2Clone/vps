# ==============================================================================
# Navidrome — music server
# ==============================================================================
# services.navidrome as it is (its own user, its own sandbox), on 127.0.0.1:4533
# for caddy, which serves it at music.<domain> on the tailnet listener.
{
  config,
  lib,
  pkgs,
  ...
}:

{
  # Last.fm scrobbling. Each user still authorises their own account under
  # Personal Settings -> "Scrobble to Last.fm". Since 0.65.0 free keys only
  # scrobble, so Last.fm is no longer a metadata agent.
  sops.templates."navidrome.env" = {
    content = ''
      ND_LASTFM_APIKEY=${config.sops.placeholder.navidrome_lastfm_api_key}
      ND_LASTFM_SECRET=${config.sops.placeholder.navidrome_lastfm_secret}
    '';
    restartUnits = [ "navidrome.service" ];
  };

  services.navidrome = {
    enable = true;
    environmentFile = config.sops.templates."navidrome.env".path;
    # Logs into Discord as the USER (a self-bot, accepted on purpose); enabled
    # and configured in the admin UI.
    plugins = [ pkgs.navidromePlugins.discord-rich-presence ];
    # Synced here by syncthing; the module binds it read-only.
    settings.MusicFolder = "/home/hutao/syncthing/Music";
  };

  # The module's ProtectHome=true hides /home before its read-only bind of the
  # library; a tmpfs /home lets the bind through and still shows nothing else.
  systemd.services.navidrome.serviceConfig.ProtectHome = lib.mkForce "tmpfs";
}
