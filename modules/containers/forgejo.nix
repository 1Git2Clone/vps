# ==============================================================================
# Forgejo — git hosting
# ==============================================================================
# Publishes the host's port 22, so clone URLs need no port: ssh reads no SRV
# record, so anything other than 22 has to be spelled out in every remote or
# every client's ~/.ssh/config. The host's own sshd is therefore on 2222 (see
# modules/services.nix), and that is the administrative way in.
#
# The consequence is that forgejo's in-container OpenSSH absorbs the internet's
# routine SSH scanning, which is what the fail2ban forgejo-ssh jail watches.
{ config, pkgs, ... }:

let
  inherit (config.infra) domain proxyNetwork;
  fqdn = "git.${domain}";

  # Post-quantum key exchange only: the hybrid ML-KEM-768 + X25519, OpenSSH
  # 9.9+ (the image ships 10.3). A session recorded today cannot be decrypted
  # later by a quantum computer. A client without it is refused at the
  # handshake ("no matching key exchange method found"), scanners included.
  #
  # Through the image's own hook: its sshd_config template ends in
  # `Include $SSH_INCLUDE_FILE` and sets no KexAlgorithms itself, so this is
  # the only value sshd sees. Mounted outside /data, which is the volume.
  sshdKex = pkgs.writeText "sshd-kex.conf" ''
    KexAlgorithms mlkem768x25519-sha256
  '';
in
{
  virtualisation.oci-containers.containers.forgejo = {
    # 16.0.6, a PATCH release within 16.0 and another security release (the
    # 2026-10-12 one). Its fix that matters here: a fork's pull request could
    # trigger `pull_request_review` and `pull_request_review_comment`
    # workflows without being treated as a fork, so with no approval gate and
    # WITH the repo's secrets. Registration is closed, so only an existing
    # account could open such a fork, but this instance runs Actions on public
    # repos. Alongside it, label metadata readable across repos through the
    # labels API and release-attachment metadata leaking on API tag creation.
    #
    # 16.0.5 before it was a security release too. Its notes carry a Critical
    # fix: a patch applied through the web UI, web cherry-pick or the
    # `/diffpatch` API could make `git apply` rewrite the temporary bare repo's
    # own config, giving remote code execution ON THIS HOST — a variant of the
    # 15.0.6 fix that was missed at the time. Alongside it, a CSRF that could
    # attach an attacker's OpenID identity to a logged-in account, and OpenID
    # sign-in is on here.
    #
    # 16.0.4 before it fixed the same class through template expansion
    # planting a `.git` folder, plus an access-token scope bypass and
    # draft-release attachments readable anonymously on public repos.
    #
    # This repo is public and this instance runs Actions, so "wait and see" was
    # the more expensive option, not the safer one.
    #
    # The standing caution still applies to MINOR and MAJOR bumps: a forgejo
    # upgrade runs irreversible database migrations, and deploy-rs magic
    # rollback reverts the closure, NOT the database. It cannot save a migrated
    # schema. The backup can — restic to B2 covers /var/lib/docker/volumes daily
    # (modules/backups.nix), so forgejo_data has a restore point. Run
    # `systemctl start restic-backups-b2.service` before a bump that crosses a
    # minor, so the restore point is minutes old rather than up to a day.
    #
    # History worth keeping: 16.0.2 is UNPULLABLE. Its tag still resolves on
    # codeberg but a platform manifest inside the index (sha256:398cb21d…) was
    # deleted, so a rebuild from scratch cannot reach it. That is what forced
    # the move to 16.0.3 during the data migration.
    #
    # Bump with: curl -sS 'https://codeberg.org/api/v1/repos/forgejo/forgejo/releases?limit=5'
    # 17.0, not 16.0.7: 16.x went out of support on 2026-10-29. 17.0 renames
    # no settings; its breaks are the deprecated action-run webhook events
    # (the pages hook listens to pushes) and absolute links in rendered files
    # resolving from the repo root. The runner is already 13.2, which 17's
    # job summaries need. Cold restore point: restic snapshot tagged
    # pre-forgejo-17 (2026-11-08), taken with forgejo stopped.
    image = "codeberg.org/forgejo/forgejo:17.0.5@sha256:cc87192575a363d76959d00d45a59d6412e965b48f06d43dca326fbbfaa0a8c5";

    # journald, so the fail2ban jail can read the SSH auth failures at all. The
    # default json-file driver writes to a path containing the container ID and
    # nothing reaches the journal.
    log-driver = "journald";
    # Without a tag the journal identifier is the container ID, which changes on
    # every recreate — and the jail's journalmatch would go stale silently.
    extraOptions = [
      "--log-opt"
      "tag=forgejo"
    ];

    environment = {
      USER_UID = "1000";
      USER_GID = "1000";

      # THE INSTALL WIZARD, CLOSED EXPLICITLY RATHER THAN BY THE VOLUME BEING
      # NON-EMPTY. The image's setup script writes app.ini only when it is
      # absent, and it flips INSTALL_LOCK itself only when SECRET_KEY is set —
      # which it is not here. So an instance whose forgejo_data volume has no
      # app.ini serves /install to whoever asks, and completing that wizard sets
      # the admin account and the database settings.
      #
      # Nothing is exploitable on the running instance, whose volume was
      # populated long ago. The window is a restore or a rebuild onto fresh
      # storage, where git.<domain> is public on 443 with no basic_auth
      # (modules/containers/caddy.nix) and the operator is racing the internet
      # to finish setup. This turns that race into a 500 and no admin account,
      # which is a deploy that visibly failed rather than one that quietly let
      # someone else finish it.
      FORGEJO__security__INSTALL_LOCK = "true";

      # Real client addresses in forgejo's own log and session list, from
      # caddy's X-Forwarded-For (REVERSE_PROXY_LIMIT defaults to one hop). The
      # docker range is caddy's — its proxy-network address is not pinned —
      # and caddy strips X-Real-IP, which this middleware would otherwise
      # prefer. Address only: reverse-proxy AUTHENTICATION is a separate
      # switch and stays off.
      FORGEJO__security__REVERSE_PROXY_TRUSTED_PROXIES = "172.16.0.0/12";

      # Every person enrolls 2FA before the web UI, the API (tokens included),
      # SSH git or the OIDC sign-in work for them. Bot accounts too: enroll
      # once, and their tokens keep working. Orgs and the Actions user are exempt.
      FORGEJO__security__GLOBAL_TWO_FACTOR_REQUIREMENT = "all";

      FORGEJO__service__DISABLE_REGISTRATION = "true";
      FORGEJO__service__REQUIRE_SIGNIN_VIEW = "false";
      FORGEJO__admin__DISABLE_REGULAR_ORG_CREATION = "true";
      FORGEJO__actions__ENABLED = "true";
      FORGEJO__oauth2_client__ENABLE_AUTO_REGISTRATION = "false";
      FORGEJO__openid__ENABLE_OPENID_SIGNIN = "false";
      FORGEJO__openid__ENABLE_OPENID_SIGNUP = "false";

      # Crawlers walking every commit's /archive/ link made Forgejo build a
      # tarball per request: 2 GB to 5 GB of RAM in ~30 minutes (2026-11-07).
      # Releases still carry their own uploaded assets; `git clone` is unaffected.
      FORGEJO__repository__DISABLE_DOWNLOAD_SOURCE_ARCHIVES = "true";

      # WITHOUT THIS, THE PAGES WEBHOOK SILENTLY NEVER FIRES.
      #
      # ALLOWED_HOST_LIST defaults to `external` (Gitea 1.16 and later), which
      # permits public addresses and BLOCKS private ones. The pages receiver is
      # a container on this same network, so every delivery is refused by
      # Forgejo's own policy before a socket is opened.
      #
      # That last part is what makes it nasty to diagnose: everything on the
      # RECEIVING side looks perfect. The socket is listening, the rule matches,
      # and there is no dropped packet, no connection refused and nothing in the
      # receiver's journal, because nothing is ever sent.
      #
      # LOOK AT THE SENDER. Forgejo logs the refusal as an error on its own
      # service, which is the fastest way to identify this:
      #
      #   journalctl -u docker-forgejo | grep -i 'unable to deliver webhook'
      #
      # An earlier version of this comment claimed the hook's settings page was
      # the only trace. That was wrong, and wrong in the direction that costs an
      # hour: it sends you looking at a web form instead of at the log line that
      # names the URL and the reason.
      #
      # THE CONTAINER NAME, not an address. This was `infra.dockerBridgeGateway`
      # while the receiver ran on the host, and that was too wide: the list
      # matches HOSTS, NOT host:port, so allowing 172.17.0.1 allowed a webhook
      # aimed at anything bound there — grafana (3000), syncthing's GUI (8384),
      # tempo (4317/4318) and pgbouncer (6432) all bind 0.0.0.0 and answer on
      # it. Forgejo webhooks can use GET and record the RESPONSE BODY in their
      # delivery history, so it was a read primitive with an exfiltration
      # channel: whoever could create a webhook could read tailnet-only services
      # without being on the tailnet.
      #
      # A name works because the matcher is
      # `MatchHostName(host) || MatchIPAddr(ip)` (modules/hostmatcher) — a name
      # pattern alone is sufficient, and the resolved private IP never has to be
      # allowed. So this permits exactly one destination and 172.17.0.1 stops
      # matching at all.
      FORGEJO__webhook__ALLOWED_HOST_LIST = "pages-hook";

      FORGEJO__server__DOMAIN = fqdn;
      FORGEJO__server__SSH_DOMAIN = fqdn;
      FORGEJO__server__HTTP_PORT = "4242";
      FORGEJO__server__SSH_PORT = "22";
      FORGEJO__server__ROOT_URL = "https://${fqdn}/";

      # Read by the image's s6 openssh setup, not by forgejo; see sshdKex.
      SSH_INCLUDE_FILE = "/etc/ssh/sshd-kex.conf";
    };

    ports = [
      "22:22"
      # Loopback only, for caddy on the host; see infra.loopbackPorts.
      "127.0.0.1:${toString config.infra.loopbackPorts.forgejo}:4242"
    ];

    volumes = [
      "forgejo_data:/data"
      "/etc/localtime:/etc/localtime:ro"
      "${sshdKex}:/etc/ssh/sshd-kex.conf:ro"
    ];

    networks = [ proxyNetwork ];
  };
}
