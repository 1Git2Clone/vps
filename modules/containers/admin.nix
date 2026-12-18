# ==============================================================================
# admin — the box's admin page
# ==============================================================================
# One page, one section per thing it administers. The code is in admin/ at
# the top of this repo: Go's standard library only, and vanilla JS, so there
# is nothing to vendor and nothing to update but Go.
#
# WHO GETS IN: members of the Forgejo organisation `infra.adminOrg`, on the
# tailnet (caddy's `forgejoOrg`). WHAT THEY MAY DO is their highest team in
# that org: readonly, invites, server-mgmt or admin (admin/identity.go has
# what each allows). People, teams and passwords are all managed in Forgejo;
# the page has no accounts of its own, and knows people by their Forgejo user
# ID, so a rename changes nothing. The IDs in `forgejoLoginEverywhere` are
# always Admin, so a team mix-up cannot lock its owner out, but they still
# have to be in the org to get past caddy (the org's creator is).
#
# The page believes the X-Auth-Request-* headers only from caddy's address,
# and caddy drops any a client sent. What it keeps, in /var/lib/admin: the
# requests waiting on an approver, the invite counts, and who has used it.
#
# THE MINECRAFT SECTION is scripts/rcon.sh on a web page: pick a world, type a
# command. What it can do, and the reason for each piece:
#
#   * RCON. It is on `mcNetwork` and dials each world as <container>:25575,
#     with the same per-world passwords the worlds take, as an env file. A
#     sleeping world's container does not exist, so its name does not resolve:
#     that is how the page tells "asleep" from "up".
#
#   * WAKE AND SLEEP through minecraft-scaler, exactly as mc-router does, so
#     the cap of two and the backup's hold apply unchanged (a refused start is
#     a 409 the page shows). That is why it has a pinned address,
#     `adminAddress`, which the firewall and the scaler admit next to
#     mc-router's. It cannot start or stop anything but the worlds.
#
#   * RELOAD MC-ROUTER'S ALLOWLIST after a whitelist change, when nobody is on
#     (the restart drops everyone). Like pages-hook, the container only
#     touches a file; a .path unit on the host does the restart as root.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (config.infra) proxyNetwork mcNetwork;

  uid = toString config.infra.serviceId.admin;
  worlds = config.minecraftCap.worlds;

  inherit (config.virtualisation.oci-containers) containers;

  # minecraft is mc1, minecraftN is mcN: the names the docs and rcon.sh use,
  # and each world's pack directory (packs/default.nix).
  shortName = w: if w == "minecraft" then "mc1" else "mc" + lib.removePrefix "minecraft" w;

  # What the Minecraft page shows about a world, all read from config that
  # already exists, so the page cannot drift from what the box runs:
  # hostnames from mc-router's MAPPING ("host=container:port,..."), name and
  # versions from the pack's pack.toml, heap and MOTD from the container.
  routes = map (
    entry:
    let
      parts = lib.splitString "=" entry;
    in
    {
      host = lib.head parts;
      container = lib.head (lib.splitString ":" (lib.last parts));
    }
  ) (lib.splitString "," containers.mc-router.environment.MAPPING);

  worldInfo =
    w:
    let
      pack = builtins.fromTOML (builtins.readFile ../../packs/${shortName w}/pack.toml);
      env = containers.${w}.environment;
    in
    {
      name = shortName w;
      container = w;
      hosts = map (r: r.host) (lib.filter (r: r.container == w) routes);
      pack = pack.name;
      minecraft = pack.versions.minecraft;
      fabric = pack.versions.fabric or "";
      memory = env.MAX_MEMORY;
      motd = env.MOTD;
    };

  # vendorHash = null: there are no modules to vendor. `go test` runs as the
  # build's check phase.
  adminPkg = pkgs.buildGoModule {
    pname = "admin";
    version = "0.1.0";
    src = ../../admin;
    vendorHash = null;
    env.CGO_ENABLED = "0";
  };

  # tag = null names the image by its own hash, so a code change is a new
  # image name and the unit restarts onto it.
  image = pkgs.dockerTools.buildLayeredImage {
    name = "admin";
    config.Entrypoint = [ "${adminPkg}/bin/admin" ];
  };

  triggerDir = "/run/admin";
  stateDir = "/var/lib/admin";
in
{
  # An env file, re-read at every container start; see
  # docs/src/architecture/secrets.md.
  sops.templates."admin.env" = {
    content = lib.concatMapStrings (w: ''
      RCON_PASSWORD_${w}=${config.sops.placeholder."${w}_rcon_password"}
    '') worlds;
    restartUnits = [ "docker-admin.service" ];
  };

  virtualisation.oci-containers.containers.admin = {
    image = "admin:${image.imageTag}";
    imageFile = image;

    environment = {
      WORLDS = builtins.toJSON (map worldInfo worlds);
      LISTEN = ":8080";
      SCALER_URL = "http://${config.infra.mcGateway}:${toString config.infra.mcScalerPort}/scale";
      TRIGGER_FILE = "/trigger/reload-allowlist";
      STATE_FILE = "/state/state.json";
      ORG = config.infra.adminOrg;
      ADMIN_IDS = lib.concatMapStringsSep "," toString config.infra.forgejoLoginEverywhere;
      TRUSTED_PROXY = config.infra.caddyIPv4;
      FORGEJO_URL = "https://git.${config.infra.domain}";
      # Display names and avatars, from public profiles: no token. Straight
      # over the proxy bridge, as oauth2-proxy does, not through caddy and
      # Anubis.
      FORGEJO_API = "http://forgejo:4242";
      SIGN_OUT_URL = "https://auth.${config.infra.domain}/oauth2/sign_out";
    };
    environmentFiles = [ config.sops.templates."admin.env".path ];

    # mcNetwork FIRST: docker applies --ip to the first network only.
    networks = [
      mcNetwork
      proxyNetwork
    ];

    volumes = [
      "${triggerDir}:/trigger"
      "${stateDir}:/state"
    ];

    extraOptions = [
      "--ip=${config.infra.adminAddress}"
      "--user=${uid}:${uid}"
      "--read-only"
      "--cap-drop=ALL"
      "--security-opt=no-new-privileges:true"
    ];
  };

  systemd = {
    # 0700 to the container's uid: the trigger restarts a root unit.
    tmpfiles.rules = [
      "d ${triggerDir} 0700 ${uid} ${uid} -"
      "d ${stateDir} 0700 ${uid} ${uid} -"
    ];

    # The privileged half. PathModified fires on each write-and-close of the file.
    paths.mc-router-reload-allowlist = {
      description = "Restart mc-router when the admin page changed a whitelist";
      wantedBy = [ "multi-user.target" ];
      pathConfig = {
        PathModified = "${triggerDir}/reload-allowlist";
        Unit = "mc-router-reload-allowlist.service";
      };
    };
    services.mc-router-reload-allowlist = {
      description = "Restart mc-router to re-read the worlds' whitelists";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${config.systemd.package}/bin/systemctl restart docker-mc-router.service";
      };
    };
  };
}
