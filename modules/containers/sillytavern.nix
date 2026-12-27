# SillyTavern, tailnet-only behind caddy.
{
  lib,
  pkgs,
  config,
  sillytavernExtensions,
  ...
}:

let
  # Copies, not links: extensions may write beside their code.
  seeds = pkgs.runCommand "sillytavern-extension-seeds" { nativeBuildInputs = [ pkgs.jq ]; } (
    lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: src: ''
        mkdir -p "$out/${name}"
        cp -R ${src}/. "$out/${name}/"
        chmod -R u+w "$out/${name}"
        jq '.auto_update = false' "$out/${name}/manifest.json" > "$out/${name}/manifest.json.tmp"
        mv "$out/${name}/manifest.json.tmp" "$out/${name}/manifest.json"
        printf '%s\n' '${src}' > "$out/${name}/.nix-src"
      '') sillytavernExtensions
    )
  );
in
{
  services.sillytavern = {
    enable = true;
    port = config.infra.loopbackPorts.sillytavern;
  };

  # SillyTavern writes its config at start; upstream links it read-only into the store.
  systemd.tmpfiles.settings.sillytavern."/var/lib/SillyTavern/config.yaml" = lib.mkForce {
    C = {
      mode = "0600";
      user = "sillytavern";
      group = "sillytavern";
      argument = config.services.sillytavern.configFile;
    };
  };

  systemd.services.sillytavern = {
    environment = {
      NODE_ENV = "production";
      SILLYTAVERN_ENABLEUSERACCOUNTS = "true";
      SILLYTAVERN_ENABLEFORWARDEDWHITELIST = "false";
      SILLYTAVERN_WHITELISTDOCKERHOSTS = "false";
      # Loopback only, for caddy.
      SILLYTAVERN_LISTEN = "false";
    };
    preStart = "${pkgs.bash}/bin/bash ${../../scripts/seed-sillytavern-extensions.sh} ${seeds} /var/lib/SillyTavern/extensions";
    serviceConfig.MemoryMax = "1G";
  };
}
