# ==============================================================================
# Navidrome — music server
# ==============================================================================
# A NATIVE HOST SERVICE since 2026-12-27, its own user, the shared sandbox
# (modules/hardening.nix). It listens on 127.0.0.1:4533 only, a port the
# firewall lets caddy's uid alone open, and caddy serves it at music.<domain>
# on the tailnet listener.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.navidrome;
in
{
  # Last.fm. Both halves come from one application registration at
  # https://www.last.fm/api/account/create. The API key is nominally the public
  # half, but the pair is what identifies this instance and the secret signs its
  # requests, so both live in sops and neither reaches the Nix store.
  #
  # This does NOT by itself scrobble anything. The key pair is all the SERVER
  # needs, but each user still has to authorise their own Last.fm account under
  # Personal Settings -> "Scrobble to Last.fm", which is an OAuth round trip
  # navidrome cannot make for them. A deploy that looks clean and scrobbles
  # nothing is almost always this step.
  #
  # Scrobbling only, since 0.65.0: Last.fm left the default `Agents`
  # (now deezer,listenbrainz) because free API keys lost metadata access.
  sops.templates."navidrome.env" = {
    content = ''
      ND_LASTFM_APIKEY=${config.sops.placeholder.navidrome_lastfm_api_key}
      ND_LASTFM_SECRET=${config.sops.placeholder.navidrome_lastfm_secret}
    '';

    # Rotating either value changes only the CONTENT of the rendered env file.
    # Its path is stable, so the unit text is byte-identical and
    # switch-to-configuration finds nothing to restart. sops-nix diffs the
    # rendered file and restarts this unit only when it actually changed, so a
    # no-op deploy still does not interrupt playback.
    restartUnits = [ "navidrome.service" ];
  };

  users.users.navidrome.uid = config.infra.serviceId.navidrome;

  services.navidrome = {
    enable = true;

    # Built from source by nixpkgs and pinned with it. Each plugin only reaches
    # the hosts its manifest lists; enabling one, and its settings, happen in
    # the admin UI and live in the database.
    #
    # discord-rich-presence logs into Discord's gateway as the USER, with a user
    # token pasted into its settings — a self-bot by Discord's rules, accepted
    # on purpose. It forces "dnd" status while a track plays (rpc.go), and since
    # navidrome is tailnet-only its cover-art option uploads covers to uguu.se.
    plugins = [ pkgs.navidromePlugins.discord-rich-presence ];

    settings = {
      Port = config.infra.loopbackPorts.navidrome;
      # Inside its own state directory, where the bind mount below puts the
      # library; on the host it is an empty mount point, so restic skips it.
      # The container's /music needs no migration: navidrome rewrites the
      # default library's path from this setting at every start, and tracks
      # are identified by their tags, not their path.
      MusicFolder = "/var/lib/navidrome/music";
    };
  };

  systemd.services.navidrome.serviceConfig = lib.mkForce (
    config.infra.hardening
    // {
      ExecStart = "${lib.getExe cfg.finalPackage} --configfile ${
        (pkgs.formats.json { }).generate "navidrome.json" cfg.settings
      }";
      ExecStartPre = [
        "+${
          config.infra.copyDockerVolume {
            volume = "navidrome_data";
            stateDir = "navidrome";
            marker = "navidrome.db";
            user = "navidrome";
          }
        }"
      ];
      # An env FILE: the unit is a world-readable store path.
      EnvironmentFile = config.sops.templates."navidrome.env".path;
      User = "navidrome";
      Group = "navidrome";
      StateDirectory = "navidrome";
      StateDirectoryMode = "0700";
      WorkingDirectory = "/var/lib/navidrome";

      # The library stays where syncthing puts it, read-only: it is not this
      # system's data to own, and navidrome has no business writing to it.
      # Mounted as root before the drop to navidrome, so ProtectHome and
      # hutao's 0700 home do not stand in the way; the files' own modes do.
      BindReadOnlyPaths = [ "/home/hutao/syncthing/Music:${cfg.settings.MusicFolder}" ];

      Restart = "always";
      RestartSec = 5;
      # The container's ceiling, kept (scans spike).
      MemoryMax = "512M";
      # Its TagLib runs as WASM under a JIT, which writes code it then runs.
      MemoryDenyWriteExecute = false;
    }
  );
}
