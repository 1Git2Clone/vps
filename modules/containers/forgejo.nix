# Forgejo: services.forgejo. HTTP on 127.0.0.1 for caddy; git over ssh from
# its built-in server on forgejoSshPort, which the firewall redirects 22 to.
# Data keeps the container's layout under /var/lib/forgejo (gitea/, git/, ssh/).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  fqdn = "git.${config.infra.domain}";
  root = "/var/lib/forgejo";
in
{
  users.users.forgejo.uid = config.infra.serviceId.forgejo;

  # The pages webhook URL stored in Forgejo is http://pages-hook:9000/...
  networking.hosts."127.0.0.1" = [ "pages-hook" ];

  services.forgejo = {
    enable = true;
    package = pkgs.forgejo; # the default is the 15.x LTS; we run 17
    stateDir = root;
    customDir = "${root}/gitea";
    repositoryRoot = "${root}/git/repositories";
    database.path = "${root}/gitea/gitea.db";
    lfs = {
      enable = true;
      contentDir = "${root}/git/lfs";
    };

    settings = {
      server = {
        DOMAIN = fqdn;
        ROOT_URL = "https://${fqdn}/";
        APP_DATA_PATH = "${root}/gitea";
        HTTP_ADDR = "127.0.0.1";
        HTTP_PORT = config.infra.loopbackPorts.forgejo;
        OFFLINE_MODE = true;
        SSH_DOMAIN = fqdn;
        SSH_PORT = 22;
        START_SSH_SERVER = true;
        SSH_LISTEN_PORT = config.infra.forgejoSshPort;
        BUILTIN_SSH_SERVER_USER = "git";
        SSH_SERVER_HOST_KEYS = lib.concatMapStringsSep "," (t: "${root}/ssh/ssh_host_${t}_key") [
          "ed25519"
          "ecdsa"
          "rsa"
        ];
        SSH_SERVER_KEY_EXCHANGES = "mlkem768x25519-sha256"; # post-quantum only
      };
      security = {
        INSTALL_LOCK = true;
        REVERSE_PROXY_LIMIT = 1;
        REVERSE_PROXY_TRUSTED_PROXIES = "127.0.0.0/8,::1/128";
        GLOBAL_TWO_FACTOR_REQUIREMENT = "all";
      };
      service = {
        DISABLE_REGISTRATION = true;
        DEFAULT_KEEP_EMAIL_PRIVATE = false;
        DEFAULT_ENABLE_TIMETRACKING = true;
        NO_REPLY_ADDRESS = "noreply.localhost";
      };
      repository = {
        MAX_CREATION_LIMIT = 0;
        DISABLE_DOWNLOAD_SOURCE_ARCHIVES = true; # scrapers, 2026-11-07
      };
      "repository.pull-request".DEFAULT_MERGE_STYLE = "merge";
      "repository.signing".DEFAULT_TRUST_MODEL = "committer";
      session.COOKIE_SECURE = true;
      actions.ENABLED = true;
      admin.DISABLE_REGULAR_ORG_CREATION = true;
      mailer.ENABLED = false;
      openid.ENABLE_OPENID_SIGNIN = false;
      oauth2_client.ENABLE_AUTO_REGISTRATION = false;
      # A host name, not 127.0.0.1; the firewall limits Forgejo's uid to its
      # own port and the hook's on loopback.
      webhook.ALLOWED_HOST_LIST = "pages-hook";
    };
  };
}
