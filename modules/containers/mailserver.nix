# Mail: simple-nixos-mailserver (Postfix, Dovecot, Rspamd) for one mailbox.
# Webmail is still the roundcube container (rootless) until it is replaced.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (config.infra) domain;
  hostname = "smtp.${domain}";
  me = "ivan@${domain}";

  # Every other address on the domain lands in the one mailbox, tagged:
  # anything@ -> ivan+anything@.
  catchAll = pkgs.writeText "virtual-regexp" ''
    /^(?!(?:postmaster|abuse|ivan)@)([^+@]+)@${lib.escapeRegex domain}$/ ivan+$1@${domain}
  '';

  managesieve = pkgs.writeText "managesieve.php" ''
    <?php
    $config['managesieve_host'] = 'tls://${hostname}:4190';
    $config['managesieve_conn_options'] = [
        'ssl' => [
            'verify_peer' => true,
            'verify_peer_name' => true,
            'peer_name' => '${hostname}',
        ],
    ];
  '';

  apacheRemoteIp = pkgs.writeText "remoteip.conf" ''
    LoadModule remoteip_module /usr/lib/apache2/modules/mod_remoteip.so
    RemoteIPHeader X-Forwarded-For
    # caddy, through pasta's port forward.
    RemoteIPInternalProxy 127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 169.254.0.0/16
    LogFormat "%a %l %u %t \"%r\" %>s %O \"%{Referer}i\" \"%{User-Agent}i\"" combined
    LogFormat "%v:%p %a %l %u %t \"%r\" %>s %O \"%{Referer}i\" \"%{User-Agent}i\"" vhost_combined
  '';

in
{
  sops.secrets = {
    email_ivan_password_hash.owner = "dovecot2";
    email_dkim_private_key.owner = "rspamd";
  };
  sops.templates."roundcube.env" = {
    owner = "webmail";
    content = ''
      ROUNDCUBEMAIL_DES_KEY=${config.sops.placeholder.email_roundcube_des_key}
    '';
  };

  mailserver = {
    enable = true;
    stateVersion = 5;
    fqdn = hostname;
    domains = [ domain ];
    x509.useACMEHost = domain;
    # The firewall is modules/firewall.nix.
    openFirewall = false;
    enableManageSieve = true;
    # 587 (STARTTLS) as well as 465: webmail and existing clients use 587.
    enableSubmission = true;

    accounts.${me} = {
      hashedPasswordFile = config.sops.secrets.email_ivan_password_hash.path;
      aliases = [
        "postmaster@${domain}"
        "abuse@${domain}"
      ];
    };

    # The key DNS already publishes, selector "default".
    dkim.domains.${domain}.selectors.default.keyFile = config.sops.secrets.email_dkim_private_key.path;
  };

  services.postfix.settings.main.virtual_alias_maps = lib.mkAfter [ "pcre:${catchAll}" ];
  # No permit_mynetworks: "the box" includes every service and container. Local
  # sendmail goes through pickup, not smtpd, so it is unaffected.
  services.postfix.settings.main.smtpd_relay_restrictions = lib.mkForce [
    "permit_sasl_authenticated"
    "reject_unauth_destination"
  ];

  virtualisation.oci-containers.containers = {
    webmail = {
      # Pinned by digest because the tag alone does not move a running box:
      # 1.7.5-apache was rebuilt on 2026-10-27 with PHP 8.4.27 (php2shell,
      # CVE-2026-109618/109619), and the host kept the 10-21 pull with 8.4.26.
      #
      # Bump with: curl -sS 'https://hub.docker.com/v2/repositories/roundcube/roundcubemail/tags?page_size=20&ordering=last_updated'
      image = "docker.io/roundcube/roundcubemail:1.7.6-apache@sha256:d23169b8bbb99b5e75adcd502b627d6f29e60833a7053a12e4ff133468c2e5b4";
      # Loopback only, for caddy on the host; see infra.loopbackPorts.
      ports = [ "127.0.0.1:${toString config.infra.loopbackPorts.webmail}:80" ];

      environment = {
        ROUNDCUBEMAIL_DEFAULT_HOST = "ssl://${hostname}";
        ROUNDCUBEMAIL_DEFAULT_PORT = "993";

        ROUNDCUBEMAIL_SMTP_SERVER = "tls://${hostname}";
        ROUNDCUBEMAIL_SMTP_PORT = "587";

        # NOT credentials. "%u" and "%p" are literally those two characters —
        # roundcube's own placeholders, which it replaces at request time with
        # the username and password of whoever is logged in, held only in that
        # user's session. Each person therefore authenticates to submission as
        # themselves. Writing a real account here would make every user send as
        # that one account.
        #
        # These match roundcube's built-in defaults; they are spelled out
        # because submission auth silently failing is what "554 5.7.1 Client
        # host rejected" looks like, and a default you cannot see is a bad thing
        # to depend on for that.
        ROUNDCUBEMAIL_SMTP_USER = "%u";
        ROUNDCUBEMAIL_SMTP_PASSWORD = "%p";

        ROUNDCUBEMAIL_DB_TYPE = "sqlite";
        ROUNDCUBEMAIL_SKIN = "elastic";
        ROUNDCUBEMAIL_PLUGINS = "archive,zipdownload,managesieve,markasjunk,show_additional_headers,hide_blockquote,newmail_notifier";
      };

      environmentFiles = [ config.sops.templates."roundcube.env".path ];

      podman.user = "webmail";
      volumes = [
        "/var/lib/webmail/db:/var/roundcube/db"
        "/var/lib/webmail/config:/var/roundcube/config"
        # Nested inside the mount above; mounted by destination depth.
        "${managesieve}:/var/roundcube/config/managesieve.php:ro"
        "${apacheRemoteIp}:/etc/apache2/conf-enabled/remoteip.conf:ro"
      ];

      # The mail host's name must reach the host, not pasta's copy of its IP.
      extraOptions = [
        "--add-host=${hostname}:host-gateway"
        "--memory=512m"
      ];
    };
  };
}
