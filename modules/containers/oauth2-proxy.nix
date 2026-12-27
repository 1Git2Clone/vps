# ==============================================================================
# oauth2-proxy — the Forgejo sign-in gate
# ==============================================================================
# A NATIVE HOST SERVICE since 2026-12-27, its own user, the shared sandbox
# (modules/hardening.nix). Listens on 127.0.0.1 only
# (`infra.loopbackPorts.oauth2-proxy`), which the firewall lets caddy's uid
# alone open. Serves auth.<domain> on the tailnet listener, and caddy
# asks it about every request to a site that sets `forgejoLogin` (see
# `forward_auth` in modules/containers/caddy.nix). ONE instance for every gated
# site: one Forgejo OAuth app, one set of secrets, and a session cookie on the
# parent domain, so signing in once covers them all.
#
# WHY: an app with no accounts of its own (searxng) needs a login in front of
# it. caddy's basic_auth was the browser's native password dialog, the one
# login a password manager extension cannot fill. Forgejo's is a normal HTML
# form, and its login rate limit and 2FA come along for free.
#
# WHO GETS IN is decided per site, not here. Any Forgejo account can finish the
# sign-in (sign-up is closed, but the renovate bot is an account), so this
# instance admits every signed-in user (`--email-domain=*`) and each gated site
# sends its own list as `?allowed_emails=` on the check. That list is
# `infra.forgejoLoginEverywhere` plus the site's own, so it is never empty — an
# empty one would mean "any account". See modules/options.nix.
#
# THE FLOW, for a gated site with no session:
#   1. caddy's forward_auth asks /oauth2/auth here and gets 401.
#   2. caddy proxies that same request to /oauth2/start, with the full
#      original URL in X-Auth-Request-Redirect. A `redir` to
#      `auth.<domain>/oauth2/start?rd={uri}` would be shorter, but caddy does
#      not escape `{uri}`, so a search's query would be cut at its first `&`.
#   3. /oauth2/start sets the CSRF cookie on the parent domain and sends the
#      browser to Forgejo's authorize page.
#   4. Forgejo sends it back to auth.<domain>/oauth2/callback, the ONE redirect
#      URI registered on the Forgejo app, which sets the session cookie and
#      returns the browser to the URL from step 2.
# Sign out at https://auth.<domain>/oauth2/sign_out.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (config.infra) domain loopbackPorts;
  forgejo = "http://127.0.0.1:${toString loopbackPorts.forgejo}";

  flags = [
    "--http-address=127.0.0.1:${toString loopbackPorts.oauth2-proxy}"
    # Nothing behind auth.<domain> itself: signed in, it answers 200 empty.
    "--upstream=static://200"
    # X-Forwarded-* believed from loopback only, which is caddy: the
    # firewall lets no other uid open this port.
    "--reverse-proxy=true"
    "--trusted-proxy-ip=127.0.0.1"

    "--redirect-url=https://auth.${domain}/oauth2/callback"
    # The session and CSRF cookies go to every <name>.<domain>, which is
    # what makes one sign-in cover every gated site and lets the callback
    # here read the CSRF cookie /oauth2/start set on the gated site. They
    # are HttpOnly and Secure, so no page script on any name can read them.
    "--cookie-domain=.${domain}"
    # Where the sign-in may send the browser back to. Without it the
    # original URL is "not in whitelist" and every sign-in lands on /.
    "--whitelist-domain=.${domain}"

    "--provider=oidc"
    "--provider-display-name=Forgejo"
    # Must equal the id_token's `iss` exactly, which is Forgejo's ROOT_URL
    # without its trailing slash (its discovery document says so).
    "--oidc-issuer-url=https://git.${domain}"
    # SPLIT ENDPOINTS. The browser goes to the public authorize page; the
    # server-side calls go straight to forgejo's loopback port (the firewall
    # admits this uid to it, `infra.loopbackClients`). Through
    # the public name they would hairpin through caddy and meet Anubis,
    # which challenges a Go HTTP client on any non-tool path — and the
    # token exchange would come back as a challenge, not a token.
    "--skip-oidc-discovery=true"
    "--login-url=https://git.${domain}/login/oauth/authorize"
    "--redeem-url=${forgejo}/login/oauth/access_token"
    "--oidc-jwks-url=${forgejo}/login/oauth/keys"
    "--code-challenge-method=S256"

    # oauth2-proxy only allowlists "emails". This makes the Forgejo user ID
    # (Forgejo's `sub`) the session's email, so a site's `allowed_emails`
    # is a list of IDs, compared exactly (checkAllowedEmails in 7.15.6):
    # stable across renames, unlike usernames. With the claim not literally
    # `email`, email_verified is not consulted at all.
    "--oidc-email-claim=sub"
    # See the header: the per-site list is the gate.
    "--email-domain=*"
    # Forgejo's `groups` claim lists the user's orgs ("org") and teams
    # ("org:team"), which a site can gate on (`?allowed_groups=`) and the
    # admin page reads its roles from. --set-xauthrequest puts the username
    # and groups on the /oauth2/auth answer as X-Auth-Request-*, for caddy
    # to copy to a site that asks (`forgejoOrg` in caddy.nix).
    "--scope=openid email profile groups"
    "--set-xauthrequest=true"
    # Re-ask Forgejo every 5 minutes (with the refresh token), so a team
    # change, or a removal from the org, reaches the admin page within 5
    # minutes instead of at the cookie's end, a week on. A user Forgejo
    # no longer recognises fails the refresh and is signed out.
    "--cookie-refresh=5m"
    # One CSRF cookie per sign-in: a page's parallel requests (favicon
    # included) each start one, and with a shared cookie the last overwrites
    # the rest, so the callback 500s.
    "--cookie-csrf-per-request=true"
    "--cookie-csrf-expire=5m"

    # Straight to Forgejo instead of oauth2-proxy's own "Sign in with"
    # page, which would be one more click with only one button on it.
    "--skip-provider-button=true"
  ];
in
{
  # An env file, not a mounted one: docker re-reads it at every container
  # start, so it never pins a stale sops generation. See
  # docs/src/architecture/secrets.md.
  sops.templates."oauth2-proxy.env".content = ''
    OAUTH2_PROXY_CLIENT_ID=${config.sops.placeholder.oauth2_proxy_client_id}
    OAUTH2_PROXY_CLIENT_SECRET=${config.sops.placeholder.oauth2_proxy_client_secret}
    OAUTH2_PROXY_COOKIE_SECRET=${config.sops.placeholder.oauth2_proxy_cookie_secret}
  '';

  users.users.oauth2-proxy = {
    isSystemUser = true;
    uid = config.infra.serviceId.oauth2-proxy;
    group = "oauth2-proxy";
  };

  systemd.services.oauth2-proxy = {
    description = "oauth2-proxy, the Forgejo sign-in gate";
    wantedBy = [ "multi-user.target" ];
    before = [ "caddy.service" ];

    # Holds its sessions in the cookie, nothing on disk.
    serviceConfig = config.infra.hardening // {
      ExecStart = lib.escapeShellArgs ([ "${pkgs.oauth2-proxy}/bin/oauth2-proxy" ] ++ flags);
      # Read by systemd as root before it drops to the service user.
      EnvironmentFile = config.sops.templates."oauth2-proxy.env".path;
      User = "oauth2-proxy";
      Group = "oauth2-proxy";
      Restart = "always";
      RestartSec = 5;
      MemoryMax = "128M";
    };
  };
}
