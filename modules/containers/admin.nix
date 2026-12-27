# ==============================================================================
# admin — the box's admin page
# ==============================================================================
# One page, one section per thing it administers. The code is in admin/ at
# the top of this repo: Go's standard library plus one module, the pgx
# Postgres driver, and vanilla JS.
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
# and caddy drops any a client sent.
#
# WHAT IT KEEPS is in the host's Postgres (modules/postgres.nix), database
# `admin`, tables in admin/schema.sql: the requests waiting on an approver,
# the invite counts, who has used it, and the AUDIT LOG, every command,
# request, decision and role change with who and the server's answer, kept
# for good. The page connects as `admin_page`, with a password, over the
# socket mounted read-only into the container (no TCP, no pgbouncer, no
# firewall rule), and that role owns nothing: on the audit log it may only
# INSERT and SELECT. A change with more rights than that breaks the log's
# hash chain, which the page checks hourly and on /audit; /healthz then
# answers 503, so kuma alerts. The chain is an HMAC keyed with
# admin/audit_key, which only root can read, so the postgres superuser
# cannot recompute it after an edit; and /var/lib/admin/audit-anchor (the
# page's own 0700 directory) holds the newest entry, so deleting entries off
# the end shows too. Root can still do anything; against that there are the
# copies elsewhere: each entry's hash in the service log, and the nightly
# pg_dump's dated copies of the whole chain in B2.
#
# EACH ENTRY SAYS who (Forgejo user), from where (tailnet IP, the device and
# its Tailscale owner, its public address: admin-tailnet-snapshot below),
# what (module, action), on what (target), before and after for a change,
# and how it went. A person's first action from a device is its own "new
# device" entry. ROLES are granted and revoked on the page's Roles page,
# through Forgejo's API with admin/forgejo_token, so the log says who
# changed whose; a change made in Forgejo directly is noticed within a
# minute and logged as such, by an unknown hand.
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

  # vendorHash pins admin/go.sum's modules; change it when they change (the
  # build prints the new one). `go test` runs as the build's check phase.
  adminPkg = pkgs.buildGoModule {
    pname = "admin";
    version = "0.1.0";
    src = ../../admin;
    vendorHash = "sha256-N0P3M3oBJce5vT9H06Nh3I/Yq48OeQynxjeEOt2ZrE8=";
    env.CGO_ENABLED = "0";
    # The tests start a throwaway cluster (admin/db_test.go): the same major
    # version as the box's.
    nativeCheckInputs = [ config.services.postgresql.package ];
  };

  # tag = null names the image by its own hash, so a code change is a new
  # image name and the unit restarts onto it.
  image = pkgs.dockerTools.buildLayeredImage {
    name = "admin";
    config.Entrypoint = [ "${adminPkg}/bin/admin" ];
  };

  triggerDir = "/run/admin";
  stateDir = "/var/lib/admin";
  db = "admin";
  role = "admin_page";
in
{
  sops.secrets = {
    # owner postgres: the setup unit below reads it, as serenity's does.
    admin_db_password = {
      key = "admin/db_password";
      owner = "postgres";
      mode = "0400";
    };
    # Root-only, unlike the password: postgres must not be able to read it.
    admin_audit_key = {
      key = "admin/audit_key";
    };
    # An owner of infra.adminOrg, scope write:organization: the Roles page
    # adds and removes team members with it (admin/roles.go).
    admin_forgejo_token = {
      key = "admin/forgejo_token";
    };
  };

  # An env file, re-read at every container start; see
  # docs/src/architecture/secrets.md.
  sops.templates."admin.env" = {
    content =
      lib.concatMapStrings (w: ''
        RCON_PASSWORD_${w}=${config.sops.placeholder."${w}_rcon_password"}
      '') worlds
      + ''
        PGPASSWORD=${config.sops.placeholder.admin_db_password}
        AUDIT_KEY=${config.sops.placeholder.admin_audit_key}
        FORGEJO_TOKEN=${config.sops.placeholder.admin_forgejo_token}
      '';
    restartUnits = [ "docker-admin.service" ];
  };

  virtualisation.oci-containers.containers.admin = {
    image = "admin:${image.imageTag}";
    # Loopback only, for caddy on the host; see infra.loopbackPorts.
    ports = [ "127.0.0.1:${toString config.infra.loopbackPorts.admin}:8080" ];
    imageFile = image;

    environment = {
      WORLDS = builtins.toJSON (map worldInfo worlds);
      LISTEN = ":8080";
      SCALER_URL = "http://${config.infra.mcGateway}:${toString config.infra.mcScalerPort}/scale";
      TRIGGER_FILE = "/trigger/reload-allowlist";
      PGHOST = "/run/postgresql";
      PGDATABASE = db;
      PGUSER = role;
      # Before Postgres the page kept a JSON file; imported once, then renamed.
      OLD_STATE_FILE = "/state/state.json";
      AUDIT_ANCHOR = "/state/audit-anchor";
      # Written by admin-tailnet-snapshot below.
      TAILNET_FILE = "/trigger/tailnet.json";
      ORG = config.infra.adminOrg;
      ADMIN_IDS = lib.concatMapStringsSep "," toString config.infra.forgejoLoginEverywhere;
      TRUSTED_PROXY = config.infra.proxyGateway;
      FORGEJO_URL = "https://git.${config.infra.domain}";
      # Display names and avatars, from public profiles: no token. Through
      # caddy since Forgejo left the proxy bridge; a bridge address is a
      # private range, so Anubis and the rate limit pass it.
      FORGEJO_API = "https://git.${config.infra.domain}";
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
      # The socket only; pg_hba below makes it SCRAM for this role.
      "/run/postgresql:/run/postgresql:ro"
    ];

    extraOptions = [
      "--ip=${config.infra.adminAddress}"
      "--user=${uid}:${uid}"
      "--read-only"
      "--cap-drop=ALL"
      "--security-opt=no-new-privileges:true"
    ];
  };

  services.postgresql = {
    ensureDatabases = [ db ];
    ensureUsers = [ { name = role; } ];
    authentication = ''
      local ${db} ${role} scram-sha-256
    '';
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

    # WHERE A REQUEST CAME FROM, for the audit log. The page sees a tailnet
    # IP; this says which device that is, its Tailscale owner, and its public
    # address (or relay). As a file the page reads, every 30s, rather than
    # Tailscale's socket in the container: the socket could reconfigure the
    # box's networking, and the page needs four fields. Root writes it 0644
    # into the page's 0700 directory, so only the page reads it.
    timers.admin-tailnet-snapshot = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "10s";
        OnUnitActiveSec = "30s";
        AccuracySec = "1s";
      };
    };

    services = {
      admin-tailnet-snapshot = {
        description = "Write the tailnet's devices for the admin page's audit log";
        after = [ "tailscaled.service" ];
        path = [
          config.services.tailscale.package
          pkgs.jq
        ];
        serviceConfig.Type = "oneshot";
        script = ''
          tailscale status --json | jq '. as $s
            | [$s.Self, ($s.Peer // {} | .[])]
            | map({
                ips: .TailscaleIPs,
                name: (.DNSName | split(".")[0]),
                owner: ($s.User[(.UserID | tostring)].LoginName // ""),
                addr: .CurAddr,
                relay: .Relay
              })' > ${triggerDir}/tailnet.json.tmp
          chmod 0644 ${triggerDir}/tailnet.json.tmp
          mv ${triggerDir}/tailnet.json.tmp ${triggerDir}/tailnet.json
        '';
      };

      # The role's password and the schema, on every boot, as
      # postgresql-serenity-setup does (modules/postgres.nix has why: ensureUsers
      # sets no password, and SQL over stdin so :'pw' is quoted). schema.sql is
      # idempotent and holds the GRANTs that make the audit log append-only.
      postgresql-admin-setup = {
        description = "Set the ${role} role password and the ${db} schema";
        wantedBy = [ "multi-user.target" ];
        # postgresql-setup, not just postgresql: that is the unit that runs
        # ensureDatabases/ensureUsers, so before it the role does not exist
        # ("role admin_page does not exist", the first deploy of this).
        after = [ "postgresql-setup.service" ];
        requires = [ "postgresql-setup.service" ];
        path = [ config.services.postgresql.package ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "postgres";
          Group = "postgres";
        };
        script = ''
          printf '%s\n' "ALTER ROLE ${role} WITH PASSWORD :'pw';" \
            | psql -v ON_ERROR_STOP=1 -v pw="$(cat ${config.sops.secrets.admin_db_password.path})"
          psql -v ON_ERROR_STOP=1 -d ${db} -f ${../../admin/schema.sql}
        '';
      };
      docker-admin = {
        after = [ "postgresql-admin-setup.service" ];
        requires = [ "postgresql-admin-setup.service" ];
      };

      mc-router-reload-allowlist = {
        description = "Restart mc-router to re-read the worlds' whitelists";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${config.systemd.package}/bin/systemctl restart docker-mc-router.service";
        };
      };
    };
  };
}
