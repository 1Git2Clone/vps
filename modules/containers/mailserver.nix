# ==============================================================================
# Mailserver — docker-mailserver + roundcube
# ==============================================================================
# SMTP/IMAP are published directly on 25/465/587/993: an MX record has to be
# reachable at the host, so none of this can sit behind cloudflared. Only the
# webmail is proxied, at mail.<domain>.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (config.infra) domain proxyNetwork;
  hostname = "smtp.${domain}";

  # DMS resolves its certificate as $SSL_DOMAIN then $HOSTNAME then $DOMAINNAME
  # under SSL_TYPE=letsencrypt, which is what forced the certbot lineage to be
  # called smtp.<domain>. security.acme's layout is not certbot's, so point DMS
  # at the files directly instead and the guessing stops.
  certDir = "/certs";

  # The signing key's public half is published in DNS from tofu/. Losing or
  # replacing this file means republishing DNS, so it is deployed to a stable
  # path and mounted read-only.
  dkimKey = "/var/lib/mailserver/dkim/default.private";
  dkimKeyInContainer = "/etc/opendkim/keys/${domain}/default.private";

  # RFC 5321 §4.5.1 requires postmaster@ to be deliverable, and until now it was
  # not: the domain is a virtual mailbox domain with no alias map at all, so
  # postfix accepted the recipient, handed it to dovecot, and dovecot answered
  # `550 5.1.1 User doesn't exist`. That also silently swallowed this box's own
  # system mail, because POSTMASTER_ADDRESS points /etc/aliases' `root:` at the
  # very address that was bouncing. Found on 2026-09-16 while checking whether
  # an outage had lost any mail; the oldest bounce in the log was 2026-09-13.
  #
  # abuse@ is not required the way postmaster@ is, but RFC 2142 asks for it and
  # it is the address an operator reaches for before reaching for a blocklist.
  #
  # A plain string, not a sops secret, on the same reasoning infra.acmeEmail is
  # written down: a contact address is not a credential. The target is the one
  # real mailbox on the domain.
  mailbox = "ivan";
  aliasTarget = "${mailbox}@${domain}";

  # DMS reads this out of its config volume and compiles it into
  # /etc/postfix/virtual. Declared here rather than created with
  # `setup alias add`, which writes into the dms_config VOLUME — an alias that
  # lives only there is state this repo does not describe, and it does not
  # survive the volume being lost.
  #
  # Mounted nested inside that volume, the same way dozzle's users.yml and
  # roundcube's managesieve.php are: docker orders bind mounts by destination
  # depth, so the volume is mounted first and this file lands on top of it.
  #
  # The trade, stated plainly: the mount is read-only, so `setup alias add` will
  # fail from now on. Aliases are a git change. That is the intent, not a
  # side effect.
  #
  # The real mailbox maps to itself so that postfix stops here for it (and for
  # its +detail addresses) and never consults the catch-all in virtualRegexp.
  # A second mailbox needs the same line.
  virtualAliases = pkgs.writeText "postfix-virtual.cf" ''
    postmaster@${domain} ${aliasTarget}
    abuse@${domain} ${aliasTarget}
    ${aliasTarget} ${aliasTarget}
  '';

  # The catch-all: every other address on the domain becomes a +detail of the
  # real mailbox, so whatever@ arrives as ivan+whatever@. The made-up name is
  # then in the envelope (sieve: envelope :detail "to"), which survives BCC,
  # where a To/Cc header test does not. A plain `@domain` line in
  # virtualAliases would deliver too, but as bare ivan@, the name lost.
  #
  # DMS appends this map AFTER the texthash one (aliases.sh,
  # _add_to_or_update_postfix_main), so the exact aliases above win. The
  # lookahead and the [^+] keep the rule from matching its own output even if
  # that order ever changed, which would otherwise loop ivan+ivan+...
  virtualRegexp = pkgs.writeText "postfix-regexp.cf" ''
    /^(?!(?:postmaster|abuse|${mailbox})@)([^+@]+)@${lib.escapeRegex domain}$/ ${mailbox}+$1@${domain}
  '';

  # DMS runs its own fail2ban (ENABLE_FAIL2BAN below) and its stock
  # [DEFAULT] exempts only 127.0.0.1/8. Roundcube's IMAP logins arrive from a
  # docker address, so six mistyped webmail passwords in a week would ban
  # ROUNDCUBE — webmail down for everyone for a week, and trivially triggered
  # by anyone on the login page. Same for any client whose connection came
  # through docker's userland proxy with the gateway as its source.
  #
  # DMS copies this file to jail.d/user-jail.local at startup, which fail2ban
  # reads after jail.local, so only ignoreip changes: 6 failures a week still
  # buys a week's ban. Mounted nested inside dms_config like virtualAliases,
  # so a hand-made fail2ban-jail.cf in that volume is shadowed by this one.
  #
  # Brute force through webmail is capped before it gets here: caddy's login
  # zone (10 a minute per address) and Roundcube's per-account lockout.
  fail2banJail = pkgs.writeText "fail2ban-jail.cf" ''
    [DEFAULT]
    ignoreip = 127.0.0.1/8 ::1 172.16.0.0/12 100.64.0.0/10
  '';

  # Roundcube's managesieve plugin defaults to a plaintext localhost connection,
  # which is wrong on a container network: the host is the mailserver container
  # and the TLS peer name must match the certificate, not the container name.
  managesieve = pkgs.writeText "managesieve.php" ''
    <?php
    $config['managesieve_host'] = 'tls://mailserver:4190';
    $config['managesieve_conn_options'] = [
        'ssl' => [
            'verify_peer' => true,
            'verify_peer_name' => true,
            'peer_name' => '${hostname}',
        ],
    ];
  '';

  # Apache's only peer is caddy, so without this every access-log line and
  # roundcube's REMOTE_ADDR read 172.18.0.x — the php2shell audit (2026-10-21)
  # could tell scanners from users by user agent alone. caddy overwrites any
  # X-Forwarded-For a client sends (no trusted_proxies), so the header is
  # caddy's word, and only the docker range — the same one fail2banJail
  # exempts — is trusted to give it. webmail publishes no port, so nothing
  # outside a docker network can reach Apache to forge it.
  #
  # The log formats are redefined with %a, the address mod_remoteip rewrote,
  # rather than relying on %h. conf-enabled loads before sites-enabled, whose
  # 000-default.conf is where the image's CustomLog picks up `combined`.
  apacheRemoteIp = pkgs.writeText "remoteip.conf" ''
    LoadModule remoteip_module /usr/lib/apache2/modules/mod_remoteip.so
    RemoteIPHeader X-Forwarded-For
    RemoteIPInternalProxy 172.16.0.0/12
    LogFormat "%a %l %u %t \"%r\" %>s %O \"%{Referer}i\" \"%{User-Agent}i\"" combined
    LogFormat "%v:%p %a %l %u %t \"%r\" %>s %O \"%{Referer}i\" \"%{User-Agent}i\"" vhost_combined
  '';
in
{
  sops.templates."dms.env".content = ''
    POSTMASTER_ADDRESS=${config.sops.placeholder.email_postmaster}
  '';

  # ONLY the des_key. It is the single secret roundcube needs, and a sops
  # template must contain nothing else — anything non-secret in here reads as a
  # credential to whoever opens the file next.
  sops.templates."roundcube.env".content = ''
    ROUNDCUBEMAIL_DES_KEY=${config.sops.placeholder.email_roundcube_des_key}
  '';

  # Same reasoning as dozzle's users file: a rendered secret's real path lives
  # under a generation directory, and docker would pin the old inode. Copying to
  # a stable path is what makes the mount survive a secret rotation.
  systemd.services.mailserver-dkim = {
    description = "Install the DKIM signing key";
    requiredBy = [ "docker-mailserver.service" ];
    before = [ "docker-mailserver.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    # 0600, owned by DMS's opendkim uid — NOT 0644.
    #
    # opendkim enforces RequireSafeKeys (on by default, and not overridden in
    # DMS's opendkim.conf): it REFUSES to load a signing key that is
    # world-readable. A 0644 key produces
    #
    #   opendkim: <id>: error loading key 'default._domainkey.<domain>'
    #
    # and then, because opendkim is a milter on the outbound path, postfix
    # answers submissions with "451 4.7.1 Service unavailable - try again
    # later". Receiving keeps working, so the failure looks like anything
    # except a file mode. The key itself is valid and matches DNS throughout.
    #
    # 102:103 are opendkim's uid:gid inside the DMS image, which has no
    # counterpart on this host — hence numeric. Verify after an image bump with:
    #   docker exec mailserver id opendkim
    #
    # THAT VERIFY STEP IS NOT DECORATIVE. It caught a real break on the
    # 15.1.0 -> 16.0.1 bump: the gid moved 104 -> 102 while the uid stayed put,
    # because v16 rebases onto Debian 13 and the package install order that
    # allocates it changed. Installing the key -g 104 under v16 hands it to a
    # group opendkim is not in, RequireSafeKeys refuses to load it, and
    # submissions get 451 4.7.1 while RECEIVING still works — the exact silent
    # half-failure described above. It moved AGAIN on 16.0.1 -> 17.0.0, 102 ->
    # 103: v17 swaps redis for valkey and the group allocation order shifted
    # with it. Check the IMAGE before deploying it, which
    # needs no running container and no downtime:
    #   docker run --rm --entrypoint id <image> opendkim
    #
    # The mount is read-only, so DMS cannot correct the mode itself the way it
    # does for keys it manages in its own config volume.
    script = ''
      install -d -m 0700 -o root -g root /var/lib/mailserver/dkim
      install -m 0600 -o 102 -g 103 \
        ${config.sops.secrets.email_dkim_private_key.path} ${dkimKey}
    '';
  };

  virtualisation.oci-containers.containers = {
    mailserver = {
      # v17.0.0, a MAJOR, but the breaks are in things this box does not use:
      # no LDAP (accounts are FILE), no Xapian FTS, and DKIM is signed by
      # OpenDKIM from user-patches.sh, not by Rspamd keys from `setup config
      # dkim`. What does land here:
      #
      # - opendkim's gid moved 102 -> 103 — handled in mailserver-dkim above.
      # - Rspamd's redis became valkey. v16 left redis 8 state (RDB 12) in
      #   /var/mail-state/lib-redis that valkey cannot read, so valkey starts
      #   empty and Bayes/greylisting history is relearned. lib-redis is left
      #   untouched; delete it once v17 has run clean for a while.
      #
      # v16.0.1 before it was Debian 12 -> 13 (Postfix 3.10, Dovecot 2.4),
      # safe because dms_config holds no custom dovecot.cf or dhparams — only
      # postfix-accounts.cf, an empty dovecot-quotas.cf and user-patches.sh.
      #
      # Pinned by digest, the tag kept for reading. Since v17 DMS rebuilds
      # releases for Debian security updates and moves 17.0.0 along with them
      # (it was -r0, now -r1). The -rN tags are immutable only by DMS's
      # promise; the registry would let them move, and this container holds
      # the DKIM key. The digest is what the gid above was checked against.
      # Re-check the gid on every bump, -rN included.
      #
      # Bump with: crane ls ghcr.io/docker-mailserver/docker-mailserver | tail
      image = "ghcr.io/docker-mailserver/docker-mailserver:17.0.0-r1@sha256:b9a5f5045b4dae139201281f68f976b7ae7a5f451e3e61aaa935ad6def026bcb";
      inherit hostname;

      environment = {
        SSL_TYPE = "manual";
        SSL_CERT_PATH = "${certDir}/fullchain.pem";
        SSL_KEY_PATH = "${certDir}/key.pem";

        ENABLE_IMAP = "1";
        ENABLE_POP3 = "0";

        ENABLE_RSPAMD = "1";
        # Off. Until 2026-12-27 it was on by DMS's default, and every inbound
        # mail went from postfix's content_filter (smtp-amavis:[127.0.0.1]:10024)
        # through amavisd, a Perl daemon that unpacks attachments with
        # MIME-tools, for no purpose here: SpamAssassin and ClamAV are both
        # off, and Rspamd does the filtering. A parser of strangers'
        # attachments that does nothing is attack surface and nothing else.
        # DMS writes that content_filter only when amavis is on (misc.sh in
        # v17), and changing this recreates the container, so it is gone.
        ENABLE_AMAVIS = "0";
        ENABLE_CLAMAV = "0";
        ENABLE_FAIL2BAN = "1";

        # Dovecot ManageSieve on 4190, for roundcube's managesieve plugin.
        ENABLE_MANAGESIEVE = "1";

        # Nothing on the docker networks is a trusted mail client.
        PERMIT_DOCKER = "none";
      };

      environmentFiles = [ config.sops.templates."dms.env".path ];

      ports = [
        "25:25"
        "465:465"
        "587:587"
        "993:993"
      ];

      volumes = [
        "dms_mail:/var/mail"
        "dms_state:/var/mail-state"
        "dms_logs:/var/log/mail"
        "dms_config:/tmp/docker-mailserver"
        # Nested inside the volume above; see the comment on virtualAliases.
        "${virtualAliases}:/tmp/docker-mailserver/postfix-virtual.cf:ro"
        "${virtualRegexp}:/tmp/docker-mailserver/postfix-regexp.cf:ro"
        "${fail2banJail}:/tmp/docker-mailserver/fail2ban-jail.cf:ro"
        "/var/lib/acme/${domain}:${certDir}:ro"
        "/etc/localtime:/etc/localtime:ro"
        "${dkimKey}:${dkimKeyInContainer}:ro"
      ];

      # DMS runs its own fail2ban, which needs to write iptables rules inside
      # its own network namespace.
      capabilities.NET_ADMIN = true;

      networks = [ proxyNetwork ];
    };

    webmail = {
      # Pinned by digest because the tag alone does not move a running box:
      # 1.7.5-apache was rebuilt on 2026-10-27 with PHP 8.4.27 (php2shell,
      # CVE-2026-109618/109619), and the host kept the 10-21 pull with 8.4.26.
      #
      # Bump with: curl -sS 'https://hub.docker.com/v2/repositories/roundcube/roundcubemail/tags?page_size=20&ordering=last_updated'
      image = "roundcube/roundcubemail:1.7.6-apache@sha256:d23169b8bbb99b5e75adcd502b627d6f29e60833a7053a12e4ff133468c2e5b4";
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

      volumes = [
        "roundcube_db:/var/roundcube/db"
        "roundcube_config:/var/roundcube/config"
        # Nested inside the volume above; docker mounts by destination depth.
        "${managesieve}:/var/roundcube/config/managesieve.php:ro"
        "${apacheRemoteIp}:/etc/apache2/conf-enabled/remoteip.conf:ro"
      ];

      dependsOn = [ "mailserver" ];
      networks = [ proxyNetwork ];
    };
  };

  systemd.services.docker-mailserver = {
    after = [ "acme-${domain}.service" ];
    wants = [ "acme-${domain}.service" ];
  };
}
