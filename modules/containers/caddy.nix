# ==============================================================================
# Caddy — TLS terminator
# ==============================================================================
# Caddy does NOT manage certificates. security.acme issues them and caddy reads
# the directory read-only, which is why the global block is empty and every site
# names its files explicitly: a `tls <cert> <key>` directive turns off
# certificate management for that site.
#
# Upstreams are container names, resolved by docker's embedded DNS on the proxy
# network, so a container can be recreated with a new address and caddy is none
# the wiser. The two exceptions are grafana and syncthing: both live in the
# HOST's network namespace, where docker's DNS cannot reach, so they are named
# by the bridge gateway address instead.
#
# The sites split in two. Everything above the "Tailnet-only" marker answers the
# internet on 443; everything below it answers `tailnetHttpsPort`, which the
# firewall exposes to tailscale0 alone.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (config.infra)
    domain
    dockerBridgeGateway
    pagesVolume
    runnerIPv4s
    proxyNetwork
    tailnetHttpPort
    tailnetHttpsPort
    ;

  # Same number for the uid and the gid, from modules/ids.nix.
  id = toString config.infra.serviceId.caddy;

  # Stock caddy has no rate limiting, so this is a caddy built with the
  # caddy-ratelimit module compiled in — the ONLY departure from the official
  # image. Version tracks nixpkgs' caddy, 2.11.7 since the 2026-10-20 flake
  # update; the official image stopped being the reference at 2.11.4.
  #
  # withPlugins runs xcaddy and vendors the module's Go deps; `hash` is the
  # fixed-output hash of that vendor tree. Set it to lib.fakeHash, build once,
  # and copy the value the error prints.
  #
  # IT IS NOT ONLY CADDY AND THE PLUGIN THAT MOVE IT. xcaddy writes the Go
  # toolchain version into the generated go.mod — the tree here literally says
  # `go 1.26.7` — so a nixpkgs bump that carries a new Go changes this hash with
  # neither version below touching. 2026-09-17 was exactly that: caddy still
  # 2.11.4, the plugin still v0.1.0, and the hash off by a whole tree.
  #
  # Worse, it does not fail where it changed. A fixed-output derivation is
  # content-addressed, so a store that already has the old tree never re-runs
  # the fetch: the flake update of 2026-09-16 deployed clean from a warm store
  # and the mismatch surfaced the next day on a workstation with a cold one.
  # Expect this after a `nix flake update`, not on the machine that ran it.
  #
  # The module contents are still pinned independently of this value —
  # go.sum carries upstream's hashes for caddy and the plugin, and a
  # tampered module fails there regardless of what is written here.
  caddyWithRateLimit = pkgs.caddy.withPlugins {
    plugins = [ "github.com/mholt/caddy-ratelimit@v0.1.0" ];
    hash = "sha256-nYE5/88oJ9Od6ohlzfr3uybPlNnrqnPccmIqyn1Kz7E=";
  };

  # A minimal image around that binary, matching the two things the official
  # image does that caddy depends on: XDG_*_HOME point at the writable tmpfs
  # mounts (a read-only rootfs otherwise sends caddy to $HOME/.local and it
  # exits), and the same entrypoint/args. cacert is for outbound TLS trust —
  # unused today (acme is external, upstreams are plaintext) but cheap
  # insurance against a future directive that dials out.
  caddyImage = pkgs.dockerTools.buildLayeredImage {
    name = "caddy-ratelimit";
    tag = pkgs.caddy.version;
    contents = [ pkgs.cacert ];
    config = {
      Entrypoint = [ "${caddyWithRateLimit}/bin/caddy" ];
      Cmd = [
        "run"
        "--config"
        "/etc/caddy/Caddyfile"
        "--adapter"
        "caddyfile"
      ];
      Env = [
        "XDG_CONFIG_HOME=/config"
        "XDG_DATA_HOME=/data"
      ];
    };
  };

  # The certificate directory as caddy sees it. NixOS names the private key
  # key.pem, NOT privkey.pem as certbot did — pointing at the wrong name here
  # fails the whole config load, so it is at least loud.
  certDir = "/etc/caddy/certs";

  # Where the pages volume is mounted inside this container.
  pagesRoot = "/srv/pages";

  # The craft-projects sites, all on crafts.<domain>: craft-projects/pages
  # uploads one artifact, a SvelteKit site with every app under apps/<name>/.
  # The upstream mirrors themselves have Actions turned off and publish
  # nothing. These are only the crafts that had a home of their own before
  # (see the redirects on pages.<domain>); a new one is a line in that repo's
  # sites.json and nothing here.
  oldCrafts = [
    "photocraft"
    "cadcraft"
    "effectcraft"
    "filmcraft"
    "figcraft"
    "gridcraft"
    "deckcraft"
    "wordcraft"
  ];
  craftRoot = "${pagesRoot}/craft-projects/pages";

  # HSTS, emitted on EVERY site block below — caddy adds nothing of the sort on
  # its own, and until this line every vhost here answered without it
  # (`curl -D - https://git.<domain>/` showed no Strict-Transport-Security on
  # any of the six public names).
  #
  # What it buys is the first request. Every name here is already https-only and
  # caddy already redirects http->https, but that redirect is a plaintext round
  # trip that a network attacker can answer instead — sslstrip against
  # mail.<domain>'s login form, say. After one https visit the browser stops
  # making it.
  #
  # NO `preload`. That is a submission to a list baked into browser binaries,
  # removal takes months, and it would cover the APEX and therefore every
  # subdomain — including ones this caddy does not serve. includeSubDomains here
  # is scoped to the name that sent it (so `git.<domain>` covers
  # `*.git.<domain>`, not its siblings), which costs nothing and is not a
  # commitment anyone else has to honour.
  #
  # On the tailnet sites too: same certificate, same https, and a browser that
  # has pinned dozzle.<domain> is a browser that cannot be walked onto the
  # plaintext listener. The http->https redirect block at the bottom of this
  # file deliberately does NOT carry it — a browser ignores HSTS on a plaintext
  # response, so it would be decoration.
  hsts = ''Strict-Transport-Security "max-age=31536000; includeSubDomains"'';

  # WHAT A CI RUNNER IS ALLOWED TO ASK git.<domain> FOR. Everything else from a
  # runner address gets a 403.
  #
  # MEASURED, NOT GUESSED. Access logging was turned on for this vhost and a
  # real workflow (hutao/compress Pages, run #7) was driven through it on the
  # new runner. Filtered to the runner's address, the complete set was:
  #
  #    36  POST 200  /api/actions/runner.v1.RunnerService/FetchTask
  #    88  POST 200  /api/actions/runner.v1.RunnerService/UpdateLog
  #    80  POST 200  /api/actions/runner.v1.RunnerService/UpdateTask
  #     1  GET  200  /hutao/compress/info/refs
  #     1  POST 200  /hutao/compress/git-upload-pack
  #
  # Nothing else. In particular no /api/v1 and no web UI, which is what makes
  # this worth doing: the runner's real surface is tiny next to what an
  # address-only control has to leave open.
  #
  # ARTIFACT UPLOAD is the one thing that capture could not show, because at the
  # time it was taken no upload had ever issued a request: actions/upload-artifact
  # v4 bundles @actions/artifact v2, which tests GITHUB_SERVER_URL's hostname
  # against GITHUB.COM and *.GHE.COM, decides a Forgejo instance is a self-hosted
  # GitHub Enterprise Server, and throws before opening a socket. Zero requests
  # from the runner is exactly what that looks like from here, and it is why no
  # amount of work at this layer could have fixed it. The publishing workflows now
  # use code.forgejo.org/forgejo/upload-artifact, whose one patch is to drop that
  # check, and the upload route it actually uses is the twirp service below.
  #
  # The two git paths are wildcarded by owner and repo rather than pinned to the
  # repos that publish today: `actions/checkout` runs in every workflow on every
  # repo this runner serves, and pinning them would turn "someone added a repo"
  # into a checkout failure.
  runnerArtifactPath = "/twirp/github.actions.results.api.v1.ArtifactService/*";
  runnerApiPaths = [
    "/api/actions/*"
    # ARTIFACT TRANSFER, AND IT DOES NOT LIVE UNDER /api/. upload-artifact posts to
    # ACTIONS_RESULTS_URL + this twirp service, and Forgejo sets that variable to
    # the instance ROOT, so the path is top-level and the entry above does not
    # cover it. Added on the strength of a probe (POST returns 401 — route exists,
    # wants the job token — rather than 404) and since CONFIRMED by real traffic:
    # hutao/compress artifact 15 and skavex/skavex artifact 14 both uploaded
    # through it, and modules/pages-pull.nix fetched and unpacked both.
    #
    # One wildcard covers download as well as upload — ListArtifacts and
    # GetSignedArtifactURL are methods on the same service — which matters if a
    # workflow ever consumes an artifact rather than only producing one.
    #
    # /api/actions_pipeline/* WAS HERE AND IS DELIBERATELY GONE. It is the v3
    # artifact API, added defensively when the guess was that uploads rode it.
    # They do not: a full run's capture never touched it, and the upload that now
    # works goes to the twirp service instead. An allow-list entry nothing uses is
    # surface, and this is the layer whose whole job is to have less of it.
    runnerArtifactPath
    "/*/*/info/refs"
    "/*/*/git-upload-pack"

    # RELEASES: caelestia-tab's release workflow creates a release (POST
    # .../releases), uploads its zips (POST .../releases/<id>/assets), and its
    # dry run reads the first. The job token, not this list, limits a job to
    # its own repo's releases.
    "/api/v1/repos/*/*/releases"
    "/api/v1/repos/*/*/releases/*/assets"
  ];

  # EVERY SITE IS RATE-LIMITED unless it opts out with `rateLimit = null`.
  # This was opt-in, and exactly one site (search) had opted in, which left
  # every login on music, mail and git open to guessing at whatever speed the
  # service itself allowed. The default has to be the limit.
  #
  # Per-IP zones, plus two shared ones (downloads, anonymous tool traffic):
  #
  #   * SITE-WIDE — a flood brake. `rateLimit` overrides the numbers. Exempt:
  #     private ranges (every docker bridge, so kuma's probes and anything
  #     hairpinning through a bridge gateway), this host's own public address
  #     (renovate and pages-pull reach git.<domain> through it) and the CI
  #     runners (already confined to runnerApiPaths below, and a limit there
  #     only breaks CI). None of those is an attacker, and throttling them is
  #     a self-inflicted outage.
  #
  #   * BASIC AUTH — `basicAuthRateLimit`, for sites that take a password in
  #     an Authorization header rather than a form (git over https, the API).
  #     Exempt like the site-wide zone.
  #
  #   * LOGIN — `loginMatch`, a caddy matcher for the site's login request,
  #     always ANDed with `method POST`. Tight, and exempts NOBODY: nothing on
  #     this host posts to a login form, so a private address here can only be
  #     a real client whose address got masked on the way in, and then a shared
  #     bucket failing closed is the right answer.
  #
  # ponytail: the numbers are knobs set from how each app loads, not from
  # measured traffic. A 429 in normal use means raise that site's `rateLimit`.
  defaultRateLimit = {
    events = 300;
    window = "1m";
  };
  loginRateLimit = {
    events = 10;
    window = "1m";
  };
  rateLimitExempt = [
    "private_ranges"
    config.infra.publicIPv4
  ]
  ++ lib.attrValues runnerIPv4s;
  rateLimitOf = site: site.rateLimit or defaultRateLimit;

  # DOWNLOADS, CAPPED FOR EVERYONE AT ONCE. The paths that answer a small
  # request with a large file — release assets (MBs) and modpacks — are the
  # amplification surface: a botnet spread thin enough to slip under every
  # per-IP zone could still have this host spend its uplink on them. One
  # bucket per site, keyed on a constant rather than the client, caps the
  # total however many addresses ask. Under attack, downloads return 429 for
  # a while and the rest of the site does not notice.
  #
  # Exempt like the site-wide zone, so pages-pull, renovate and CI never
  # share the bucket with the internet.
  #
  # ponytail: counts requests, not bytes. A release asset of hundreds of MB
  # would need a lower number here, or a byte cap upstream.
  downloadRateLimit = {
    # `*/releases/download/*` is caddy's substring form: a `*` in the MIDDLE
    # of a path pattern does not cross `/`, so `/*/*/releases/download/*`
    # missed every `…/download/<tag>/<file>` and capped nothing.
    paths = "*.mrpack */releases/download/*";
    events = 30;
    window = "1m";
  };

  # WHO THE TAILNET LISTENER SERVES. Until this, nothing above the firewall
  # cared: a packet that reached tailnetHttpsPort by any route got every
  # tailnet vhost. Now every request there is one of three things:
  #
  #   * A TAILNET PEER — remote_ip in Tailscale's CGNAT range. Served normally.
  #     Tailnet IPv4 is DNAT'd straight to this container at `infra.caddyIPv4`
  #     (modules/firewall.nix), so caddy sees the real 100.x. Tailnet IPv6
  #     still goes through docker-proxy and is aborted; the tailnet names
  #     have no AAAA, so only a literal v6 address takes that path.
  #
  #   * KUMA, identified by its client certificate. NOT by address: kuma
  #     reaches this listener from the proxy bridge, docker's DNAT skips
  #     bridge-sourced packets (see the input rule in modules/firewall.nix),
  #     so they go through docker-proxy and arrive from the bridge gateway —
  #     the same address as anything else docker-proxy forwards. An address
  #     allow-list for kuma would be an allow-list for all of that.
  #
  #   * ANYONE ELSE — aborted, the connection closed with no response. That
  #     includes searxng, forgejo and navidrome, which share the proxy bridge
  #     and which the firewall's input rule still lets reach this port.
  #
  # KUMA GETS A HEALTH CHECK AND NOTHING ELSE, so its key opens nothing worth
  # stealing: GET/HEAD only, credentials stripped, every path rewritten to the
  # site's `healthPath`, and only the upstream's status code sent back — no
  # body, no headers (handle_response does not copy them). A site with no
  # `healthPath` answers kuma 404. Its monitors therefore can only ever check
  # a 2xx; a keyword monitor on a tailnet site cannot work, by design.
  tailnetCidr = "100.64.0.0/10";
  kumaClientSubject = "CN=kuma-probe";
  kumaClientCert = "/etc/caddy/kuma-client.pem";

  # git.<domain> is served twice — publicly, and on the tailnet listener
  # with the admin paths open — so it is defined once, here.
  gitSite = {
    host = "git.${domain}";
    upstream = "forgejo:4242";

    # A repo page pulls a few dozen assets. Forgejo has no login throttle of
    # its own, so the login zone is the only one there is.
    rateLimit = {
      events = 600;
      window = "1m";
    };
    loginMatch = "path /user/login /user/two_factor* /user/forgot_password /user/sign_up";

    # The logins that are NOT a form: `git clone https://user:pass@...` and
    # /api/v1 with basic auth both send `Authorization: Basic` and never
    # touch /user/login, so the login zone above cannot see them. A git
    # operation is 2-4 requests, so 30 a minute is room for real use and
    # nowhere near a guessing rate. Exempt like the site-wide zone: renovate
    # pushes over https with its token as a basic-auth password, from this
    # host's own address.
    basicAuthRateLimit = {
      events = 30;
      window = "1m";
    };

    # ANONYMOUS TOOL TRAFFIC, CAPPED FOR EVERYONE AT ONCE. Anubis passes the
    # API and git over https unchallenged, so a swarm thin enough to slip
    # under the per-IP zones can walk commits through /api/v1 or ask for
    # clones (a pack built per request) the way it walked /archive/ on
    # 2026-11-07. One shared bucket caps that, public listener only.
    #
    # Requests carrying a token or Bearer header are not counted. Forging
    # one buys nothing: Forgejo answers an unknown token 401 off a hash
    # lookup, before any repo work, and with sign-up off a real token needs
    # an account here. Basic IS counted: it is how git sends a password, and
    # a forged one naming a real user costs Forgejo a password hash, which is
    # exactly what a swarm would pick. Exempt like the site-wide zone, so
    # renovate and CI never share it.
    #
    # ponytail: a knob, not a measurement. It stops unsophisticated
    # pipelines; one holding real tokens spread across accounts is outside it.
    anonToolRateLimit = {
      paths = "/api/* */info/refs */git-upload-pack */git-receive-pack */info/lfs/*";
      events = 120;
      window = "1m";
    };

    # THE LAYER THAT CAN SEE A PATH. Everything else in this split is an
    # address-and-port control: the cloud firewall, the runner's own nftables,
    # and this host's output chain can all say "that box may reach tcp/443
    # here" and nothing finer. But the runner MUST reach 443 on this host —
    # that is how it fetches jobs — so without something reading the request,
    # a rooted CI job gets the entire Forgejo surface: every repo it can see,
    # the whole web UI, the full /api/v1 with whatever its session carries.
    #
    # remote_ip is the TCP peer and never a header. Caddy consults
    # X-Forwarded-For only when `trusted_proxies` is set, which it is not
    # anywhere in this file, and every record in tofu/modules/cloudflare-dns
    # is `proxied = false`, so nothing sits in front of caddy to launder an
    # address. A root-compromised runner can forge any credential it holds; it
    # cannot forge its source address, because Hetzner assigns it and filters
    # spoofed egress upstream. That is why this is keyed on address rather
    # than on a token.
    #
    # This GRANTS NOTHING. It is a pure restriction applied to a set of
    # addresses, so the worst a mistake here can do is break CI — loudly, in a
    # way a workflow run reports — rather than open something up.
    restrictRunners = true;

    # SITE ADMINISTRATION, closed to the internet and served only on the
    # tailnet copy below. /admin is the web admin panel (users, orgs, every
    # repo, instance config, cron, system webhooks); /api/v1/admin/* is its
    # API, 34 endpoints on 16.0.5, every one site-admin only. Nothing here
    # automates against them — the runner registers with a pre-shared token,
    # and the pages system webhook is set once by hand. Personal settings
    # (/user/settings, /api/v1/user/*) and org settings stay public.
    #
    # A stolen password or session can then still read and push what the
    # account owns, but it cannot create users, mint runner tokens or rewrite
    # instance config from outside the tailnet.
    blockedPaths = [
      "/admin"
      "/admin/*"
      "/api/v1/admin"
      "/api/v1/admin/*"
    ];
  };

  sites = [
    {
      # Closed publicly: every path 404s, and roundcube is served only by the
      # tailnet copy further down. The name cannot simply move below the
      # marker — mail.<domain> is also the IMAP/SMTP host, so its public A
      # record has to stay, and keeping this public copy is what puts it in
      # splitDnsHosts. Taken off the internet for PHP CVE-2026-109618/109619
      # (php2shell); roundcube's admin-free login was the whole attack surface.
      host = "mail.${domain}";
      upstream = "webmail:80";
      blockedPaths = [ "*" ];
    }
    gitSite
    {
      host = "status.${domain}";
      upstream = "kuma:3001";

      # The public status page never opens socket.io — kuma 2.5.6 lists
      # /status* and / in noSocketIOPages and loads everything over
      # /api/status-page/* — so /socket.io/ is ONLY the admin login and
      # dashboard. It is closed here, and open on the tailnet copy of this
      # same name further down.
      #
      # A rate limit could not do this job: kuma's login is a message INSIDE
      # an open websocket, so caddy sees one request however many passwords go
      # through it. kuma's own limiter (20 a minute) is then the only layer,
      # and one bad line there is a brute-force hole. Not exposing the socket
      # at all is the layer that cannot be one line away from failing.
      blockedPaths = [ "/socket.io/*" ];
    }
    {
      host = "pages.${domain}";

      # A document root rather than an upstream: the only site here caddy
      # serves itself. Everything under it is fetched by modules/pages-pull.nix
      # — a timer on this host that pulls each repo's published `pages`
      # artifact out of Forgejo and unpacks it — and caddy reads it read-only.
      #
      # It used to be WRITTEN by the Actions job itself, into the one volume the
      # in-container runner allowed a workflow to mount. A runner on its own box
      # cannot reach this volume and must not, so the direction reversed: the
      # job uploads, this host fetches.
      #
      # The layout IS the URL: /srv/pages/<owner>/<repo>/index.html answers
      # pages.<domain>/<owner>/<repo>/. Nothing maps or rewrites, so a page
      # that 404s is a directory that was never written.
      root = pagesRoot;

      # Some of the sites here have a name of their own, below. Their old
      # paths here redirect to it, query string and all, so a link to either
      # form lands on the same page.
      #
      # The crafts keep both their old homes, hutao/<name> (the first four
      # were published from there before moving to the org) and the org's own
      # path, as redirects to their page on crafts.<domain>.
      redirects = [
        {
          from = "/hutao/compress";
          to = "compress.${domain}";
        }
        {
          from = "/hutao/vps/docs";
          to = "docs.${domain}";
        }
      ]
      ++ lib.concatMap (name: [
        {
          from = "/hutao/${name}";
          to = "crafts.${domain}/${name}";
        }
        {
          from = "/craft-projects/pages/${name}";
          to = "crafts.${domain}/${name}";
        }
      ]) oldCrafts;
    }
  ]
  # The sites above and below, each on its own name: the same directory of the
  # same volume, served from the root of a host instead of under
  # /<owner>/<repo>/. Anything built for a prefix (a SvelteKit `paths.base`, an
  # mdBook `site-url`) has to be built for "/" instead, or its links 404 here.
  ++ [
    # All the crafts under one name: craft-projects/pages is a SvelteKit site
    # with a prerendered page per app at /<name>/, an app switcher with the
    # app framed below it from /apps/<name>/.
    {
      host = "crafts.${domain}";
      root = craftRoot;

      # The workflow writes a .br copy beside every text and wasm file, so
      # nothing is compressed per request: PhotoCraft's wasm alone is tens of
      # MiB, and `encode` would compress it again for every visitor.
      precompressed = true;

      # Anything with a hash in its name is cached for good, everything else
      # is revalidated (a 304 against the ETag), so a release shows on the
      # next load. Keyed on the name rather than per app, because the apps'
      # own _headers disagree with their files: FilmCraft's asks for
      # `immutable` on all its .js, though filmcraft_web.js keeps its name
      # across releases, as do EffectCraft's and LightCraft's.
      headers = [
        {
          path = "/*";
          values = {
            "Cache-Control" = "no-cache";
            "X-Content-Type-Options" = "nosniff";
          };
        }
        {
          # SvelteKit's output, and wasm-bindgen's <name>-<16 hex>[_bg].{js,wasm}.
          pathRegexp = ''^/(_app/immutable/|apps/[^/]+/[^/]+-[0-9a-f]{16}(_bg)?\.(js|wasm)$)'';
          values."Cache-Control" = "public, max-age=31536000, immutable";
        }
      ];
    }
    {
      host = "compress.${domain}";
      root = "${pagesRoot}/hutao/compress";

      # compress does its work in the browser with a MULTITHREADED ffmpeg
      # build, and a browser hands out SharedArrayBuffer only to a
      # cross-origin-isolated document. Without these two the page loads and
      # then fails on `SharedArrayBuffer is not defined`.
      #
      # Host-wide now that the host IS the one site: require-corp makes every
      # cross-origin subresource opt in with its own CORP header, which is why
      # this was scoped to a path while compress shared pages.<domain> with
      # other repos. A page added here later has to live with that.
      headers = [
        {
          path = "/*";
          values = {
            "Cross-Origin-Embedder-Policy" = "require-corp";
            "Cross-Origin-Opener-Policy" = "same-origin";
          };
        }
      ];
    }
    {
      host = "docs.${domain}";
      root = "${pagesRoot}/hutao/vps/docs";
    }

    # ---- Tailnet-only, below this line -------------------------------------
    #
    # `tailnet = true` is the ONLY difference: it moves the site off 443 and
    # onto `tailnetHttpsPort`, a listener the firewall never exposes to the
    # internet, and the firewall rewrites tailscale0's 443 onto it so the URL
    # still carries no port. Same certificate as everything above — the names
    # are SANs on it, issued over DNS-01, which needs no public A record.
    #
    # Adding one of these to the PUBLIC set is a one-word mistake with no
    # visible symptom: it would simply start answering the internet.
    {
      host = "music.${domain}";
      upstream = "navidrome:4533";
      tailnet = true;
      healthPath = "/ping";

      # Subsonic clients authenticate on EVERY /rest/ call and a library sync
      # is thousands of them, so the site-wide brake sits high. The Subsonic
      # brute-force fix is navidrome's own (0.64.1 throttles failed logins);
      # this caps the web UI's login.
      rateLimit = {
        events = 1200;
        window = "1m";
      };
      loginMatch = "path /auth/login";
    }
    {
      host = "sillytavern.${domain}";
      upstream = "sillytavern:8000";
      tailnet = true;
      healthPath = "/";
      # Tailnet members reach 443 (tailscale-policy.hujson); this keeps it to you.
      forgejoLogin = [ ];
      # The first load fetches hundreds of separate frontend/extension assets.
      # The default 300/min blocked /api/settings/save during persona setup.
      # Leave room for reloads; the login endpoint has its own tighter limit.
      rateLimit = {
        events = 1200;
        window = "1m";
      };
      loginMatch = "path /api/users/login";
    }
    {
      host = "search.${domain}";
      upstream = "searxng:8080";
      tailnet = true;
      healthPath = "/healthz";

      # searxng has no accounts of its own; see `forgejoLogin` below.
      forgejoLogin = [ ];
    }
    {
      # The sign-in gate itself: Forgejo's one registered callback, and
      # sign-out. See modules/containers/oauth2-proxy.nix.
      host = "auth.${domain}";
      upstream = "oauth2-proxy:4180";
      tailnet = true;
      healthPath = "/ping";
    }
    {
      # The box's admin page. Gated on membership of the Forgejo org
      # instead of a username list; the page reads each member's role from
      # their teams. See admin.nix.
      host = "admin.${domain}";
      upstream = "admin:8080";
      tailnet = true;
      healthPath = "/healthz";
      forgejoOrg = config.infra.adminOrg;
    }
    {
      host = "dozzle.${domain}";
      upstream = "dozzle:8080";
      tailnet = true;
      healthPath = "/healthcheck";
      # Tailnet members reach 443 (tailscale-policy.hujson); this keeps it to you.
      forgejoLogin = [ ];
    }
    {
      # status.<domain> AGAIN, on the tailnet listener and with /socket.io/
      # open: kuma's admin dashboard and login, for tailnet devices only. The
      # public name resolves to the public address, so a tailnet device only
      # lands here if its resolver hands it the tailnet address for this name.
      host = "status.${domain}";
      upstream = "kuma:3001";
      tailnet = true;
      healthPath = "/api/entry-page";
      # Tailnet members reach 443 (tailscale-policy.hujson); this keeps it to you.
      forgejoLogin = [ ];
    }
    {
      # mail.<domain> AGAIN: the only copy that serves roundcube.
      host = "mail.${domain}";
      upstream = "webmail:80";
      tailnet = true;
      # Roundcube has no health route; its login page is the cheapest 200.
      healthPath = "/";
      # Tailnet members reach 443 (tailscale-policy.hujson); this keeps it to you.
      forgejoLogin = [ ];

      # Roundcube's login form posts to `/?_task=login`. Roundcube also locks
      # an account after 3 failures a minute (login_rate_limit), but only per
      # account and only for accounts it has seen; this is per address.
      loginMatch = "query _task=login";
    }
    # git.<domain> AGAIN, on the tailnet listener, with the site-admin paths
    # open. Same limits. No runner restriction: the runner is deliberately off
    # the tailnet (modules/runner/networking.nix), and the tailnet policy
    # grants this host to the owner's account alone.
    (
      builtins.removeAttrs gitSite [
        "blockedPaths"
        "restrictRunners"
      ]
      // {
        tailnet = true;
        healthPath = "/api/healthz";
      }
    )
    {
      host = "grafana.${domain}";

      # A dashboard is one request per panel per refresh.
      rateLimit = {
        events = 1200;
        window = "1m";
      };

      # Not a container name. Grafana runs with --network=host, so it is not on
      # the proxy network and docker's embedded DNS has never heard of it; the
      # route from a container to a host-namespace service is the host's own
      # address on the docker bridge. See `dockerBridgeGateway` in
      # modules/options.nix, and the matching input rule in
      # modules/firewall.nix — without that rule this is a hang, not an error.
      upstream = "${dockerBridgeGateway}:3000";
      tailnet = true;
      healthPath = "/api/health";
      # Tailnet members reach 443 (tailscale-policy.hujson); this keeps it to you.
      forgejoLogin = [ ];
    }
    {
      host = "syncthing.${domain}";

      # A host service, not even a container. Same route as grafana.
      upstream = "${dockerBridgeGateway}:8384";
      tailnet = true;
      healthPath = "/rest/noauth/health";
      # Tailnet members reach 443 (tailscale-policy.hujson); this keeps it to you.
      forgejoLogin = [ ];

      # The GUI polls several REST endpoints every few seconds.
      rateLimit = {
        events = 1200;
        window = "1m";
      };

      # Syncthing rejects any request whose Host header is neither localhost
      # nor a bare address — an anti-DNS-rebinding check, and the reason its
      # GUI answers 403 "Host check error" behind a proxy that forwards the
      # original Host. Rewriting it to the upstream satisfies the check, which
      # is why that upstream must stay an IP literal rather than a name.
      #
      # The alternative is insecureSkipHostcheck, and that lives in the config
      # directory this repo deliberately does not manage (overrideDevices and
      # overrideFolders are both false — see modules/syncthing.nix), so it
      # would be a hand edit no deploy can reproduce.
      rewriteHost = true;
    }
  ];

  anyRateLimit = lib.any (s: rateLimitOf s != null || s ? loginMatch) sites;

  tailnetSites = lib.filter (s: s.tailnet or false) sites;

  # status.<domain> is served on both listeners, and rate-limit zones are
  # named per site, so the tailnet copy's zones carry a suffix.
  zoneName = site: site.host + lib.optionalString (site.tailnet or false) "-tailnet";

  # HALF-PUBLIC NAMES: served on both listeners, public and tailnet. The
  # tailnet-only names (dozzle, grafana, music, …) need nothing special —
  # their public A record already points at the tailnet address, which only
  # the tailnet can reach. These cannot: the internet must keep getting the
  # public address. So tailnet devices are handed the tailnet address by
  # Tailscale split DNS (tofu/tailscale.tf), which asks the resolver below.
  #
  # Computed, not listed: give a site a tailnet copy and its name joins.
  # tofu's var.split_dns_subdomains must agree with this list.
  splitDnsHosts = lib.intersectLists (map (s: s.host) tailnetSites) (
    map (s: s.host) (lib.filter (s: !(s.tailnet or false)) sites)
  );
  inherit (config.infra) tailnetIPv4;

  # Tabs and this exact shape are what `caddy fmt` produces, so `caddy validate`
  # on the generated file is clean rather than warning about formatting every
  # time someone checks it.
  caddyfile = pkgs.writeText "Caddyfile" (
    lib.concatStringsSep "\n" (
      [
        "# Generated by Nix — edit modules/containers/caddy.nix"
        "{"
        "\t# Certificates come from security.acme on the host."
        "\t# See the `tls` directive on each site below."
        "\tadmin off"
      ]
      # rate_limit is an HTTP handler from a plugin and has no default
      # position, so caddy refuses it without an `order`. Before basic_auth is
      # early enough to run ahead of forward_auth and every handle, so a flood
      # is braked before it costs anything. Emitted only when a site actually
      # uses it, which with the opt-out default is whenever any site has not
      # opted out.
      ++ lib.optionals anyRateLimit [
        "\torder rate_limit before basic_auth"
      ]
      ++ [
        "}"
      ]
      ++ lib.concatMap (
        site:
        [
          ""
          "${site.host}${lib.optionalString (site.tailnet or false) ":${toString tailnetHttpsPort}"} {"
        ]
        # verify_if_given: a client with no certificate (every browser) is
        # unaffected; one that offers a certificate must offer kuma's, or the
        # handshake fails. The pool is that one self-signed cert, so any
        # certificate that verifies IS kuma's.
        ++ (
          if site.tailnet or false then
            [
              "\ttls ${certDir}/fullchain.pem ${certDir}/key.pem {"
              "\t\tclient_auth {"
              "\t\t\tmode verify_if_given"
              "\t\t\ttrust_pool file ${kumaClientCert}"
              "\t\t}"
              "\t}"
            ]
          else
            [ "\ttls ${certDir}/fullchain.pem ${certDir}/key.pem" ]
        )
        ++ [
          "\theader ${hsts}"
          # THE ONE PLACE THE REAL CLIENT ADDRESS IS RECORDED. Every upstream's
          # peer is caddy, so their own logs read 172.18.0.x — the php2shell
          # audit (2026-10-21) could only tell users from scanners by user
          # agent. To the journal (`journalctl -u docker-caddy`), JSON, with
          # Authorization and Cookie redacted by caddy's default.
          "\tlog"
          # Caddy is the only source of client-identity headers. It overwrites
          # X-Forwarded-For itself; these it would pass through from the client,
          # and upstreams that trust caddy believe them: forgejo's proxy
          # middleware prefers X-Real-IP over X-Forwarded-For, navidrome
          # prefers True-Client-IP, and Remote-User is navidrome's header login.
          "\trequest_header -X-Real-IP"
          "\trequest_header -True-Client-IP"
          "\trequest_header -Remote-User"
        ]
        # HTTP/3 ON THE TAILNET, ADVERTISED ON 443. caddy fills Alt-Svc from
        # the LISTENER's port, so the tailnet sites would say h3=":8443". udp
        # 8443 sent directly over the tailnet does not get through — measured
        # after the deploy that published it, while tcp 8443 direct and udp
        # 443 redirected by the firewall both did — and a browser following
        # that advertisement hung exactly as before. 443 is also the port
        # every tailnet client already uses for these names, so the
        # advertisement names the path that works.
        ++ lib.optionals (site.tailnet or false) [
          "\theader Alt-Svc \"h3=\\\":443\\\"; ma=2592000\""
        ]
        # Zones keyed on {remote_host} — the client IP — so one address's flood
        # cannot exhaust the budget for everyone. Zone names start with the
        # host, so every site keeps separate counters. See `defaultRateLimit`
        # for what each zone is for and who is exempt.
        ++ lib.optionals (rateLimitOf site != null || site ? loginMatch) (
          [ "\trate_limit {" ]
          ++ lib.optionals (rateLimitOf site != null) [
            "\t\tzone ${zoneName site} {"
            "\t\t\tmatch {"
            "\t\t\t\tnot remote_ip ${lib.concatStringsSep " " rateLimitExempt}"
            "\t\t\t}"
            "\t\t\tkey {remote_host}"
            "\t\t\tevents ${toString (rateLimitOf site).events}"
            "\t\t\twindow ${(rateLimitOf site).window}"
            "\t\t}"
          ]
          ++ lib.optionals (site ? basicAuthRateLimit) [
            "\t\tzone ${zoneName site}-basic {"
            "\t\t\tmatch {"
            "\t\t\t\theader Authorization \"Basic *\""
            "\t\t\t\tnot remote_ip ${lib.concatStringsSep " " rateLimitExempt}"
            "\t\t\t}"
            "\t\t\tkey {remote_host}"
            "\t\t\tevents ${toString site.basicAuthRateLimit.events}"
            "\t\t\twindow ${site.basicAuthRateLimit.window}"
            "\t\t}"
          ]
          ++ lib.optionals (site ? anonToolRateLimit && !(site.tailnet or false)) [
            "\t\tzone ${zoneName site}-anon-tools {"
            "\t\t\tmatch {"
            "\t\t\t\tpath ${site.anonToolRateLimit.paths}"
            "\t\t\t\tnot header Authorization \"token *\""
            "\t\t\t\tnot header Authorization \"Bearer *\""
            "\t\t\t\tnot remote_ip ${lib.concatStringsSep " " rateLimitExempt}"
            "\t\t\t}"
            "\t\t\tkey everyone"
            "\t\t\tevents ${toString site.anonToolRateLimit.events}"
            "\t\t\twindow ${site.anonToolRateLimit.window}"
            "\t\t}"
          ]
          ++ lib.optionals (!(site.tailnet or false)) [
            "\t\tzone ${zoneName site}-downloads {"
            "\t\t\tmatch {"
            "\t\t\t\tpath ${downloadRateLimit.paths}"
            "\t\t\t\tnot remote_ip ${lib.concatStringsSep " " rateLimitExempt}"
            "\t\t\t}"
            "\t\t\tkey everyone"
            "\t\t\tevents ${toString downloadRateLimit.events}"
            "\t\t\twindow ${downloadRateLimit.window}"
            "\t\t}"
          ]
          ++ lib.optionals (site ? loginMatch) [
            "\t\tzone ${zoneName site}-login {"
            "\t\t\tmatch {"
            "\t\t\t\tmethod POST"
            "\t\t\t\t${site.loginMatch}"
            "\t\t\t}"
            "\t\t\tkey {remote_host}"
            "\t\t\tevents ${toString loginRateLimit.events}"
            "\t\t\twindow ${loginRateLimit.window}"
            "\t\t}"
          ]
          ++ [ "\t}" ]
        )
        # ANUBIS, on every public site (modules/containers/anubis.nix). Its
        # challenge page lives under /.within.website/ on each host, proxied
        # through a named-matcher `handle` emitted ahead of the others, so it is
        # tried before `@blocked` and the runner handles. Everything else asks
        # Anubis first: forward_auth sorts before every handle, after
        # rate_limit, so a flood is braked before it costs a check. A 401 is
        # "challenge this one"; a 403 (DENY) is passed back as it is.
        #
        # Exempt exactly like the rate limit: kuma, renovate, pages-pull and the
        # CI runners are not browsers and must never see a challenge. git and
        # API clients from anywhere else pass on their own: Anubis's stock
        # policy only weighs browser user agents.
        #
        # X-Real-Ip is what Anubis keys its challenge on, and it refuses a
        # request without one.
        #
        # ponytail: `{uri}` goes into `redir=` unescaped, so a challenged URL
        # loses its query string after the first `&` (Anubis's own documented
        # Caddy config does the same). Only the very first page a visitor lands
        # on is affected.
        ++ lib.optionals (!(site.tailnet or false)) [
          "\t@anubisPage path /.within.website/*"
          "\thandle @anubisPage {"
          "\t\treverse_proxy anubis:8923 {"
          "\t\t\theader_up X-Real-Ip {remote_host}"
          "\t\t}"
          "\t}"
          "\t@anubis {"
          "\t\tnot path /.within.website/*"
          "\t\tnot remote_ip ${lib.concatStringsSep " " rateLimitExempt}"
          "\t}"
          "\tforward_auth @anubis anubis:8923 {"
          "\t\turi /.within.website/x/cmd/anubis/api/check"
          "\t\theader_up X-Real-Ip {remote_host}"
          "\t\t@challenge status 401"
          "\t\thandle_response @challenge {"
          "\t\t\tredir * /.within.website/?redir={uri} 307"
          "\t\t}"
          "\t}"
        ]
        # The gate, see `tailnetCidr`. `handle` sorts before `abort`, and both
        # before the bare reverse_proxy below, so kuma is diverted first, then
        # everyone who is neither kuma nor a tailnet peer is cut off.
        ++ lib.optionals (site.tailnet or false) (
          [
            "\t@kuma vars {tls_client_subject} \"${kumaClientSubject}\""
            "\t@outsider {"
            "\t\tnot remote_ip ${tailnetCidr}"
            "\t\tnot vars {tls_client_subject} \"${kumaClientSubject}\""
            "\t}"
            "\thandle @kuma {"
          ]
          ++ (
            if site ? healthPath then
              [
                "\t\t@kumaWrite not method GET HEAD"
                "\t\trespond @kumaWrite 405"
                "\t\trequest_header -Authorization"
                "\t\trequest_header -Cookie"
                # The trailing `?` drops the query string as well as the path.
                "\t\trewrite * ${site.healthPath}?"
                "\t\treverse_proxy ${site.upstream} {"
              ]
              ++ lib.optional (site.rewriteHost or false) "\t\t\theader_up Host {upstream_hostport}"
              ++ [
                # The empty body is not optional: a lone argument is a BODY,
                # so `respond {rp.status_code}` answers 200 with the code as
                # text, and every monitor stays green through any outage.
                "\t\t\thandle_response {"
                "\t\t\t\trespond \"\" {rp.status_code}"
                "\t\t\t}"
                "\t\t}"
              ]
            else
              [ "\t\trespond 404" ]
          )
          ++ [
            "\t}"
            "\tabort @outsider"
          ]
        )
        # FORGEJO SIGN-IN, on a site that sets `forgejoLogin` (a list of extra
        # Forgejo user IDs, `[ ]` for none). The flow and the reasons are in
        # modules/containers/oauth2-proxy.nix; this is caddy's half.
        #
        # Asked of TAILNET PEERS ONLY, and it has to be said: forward_auth
        # sorts before `handle` and `abort`, so unscoped it would send kuma to
        # Forgejo instead of its health check, and answer an outsider with a
        # sign-in redirect before the gate above aborts them.
        #
        # The allowlist is infra.forgejoLoginEverywhere plus the site's own,
        # so never empty — an empty `allowed_emails` admits any account.
        # Not signed in is 401, sent on to /oauth2/start; signed in but not
        # listed is 403, passed back as it is. https:// is literal because
        # every tailnet URL is 443, whatever port this listener has.
        #
        # A site that sets `forgejoOrg` instead admits the members of that
        # Forgejo organisation (`allowed_groups`; Forgejo puts a user's orgs
        # in the groups claim), and gets who they are and their teams as
        # X-Auth-Request-* headers. copy_headers deletes any copy the client
        # sent first, so the site can believe them when they come from caddy.
        ++ lib.optionals (site ? forgejoLogin || site ? forgejoOrg) (
          [
            "\t@forgejoLogin remote_ip ${tailnetCidr}"
            "\tforward_auth @forgejoLogin oauth2-proxy:4180 {"
          ]
          ++ (
            if site ? forgejoOrg then
              [
                "\t\turi /oauth2/auth?allowed_groups=${site.forgejoOrg}"
                "\t\tcopy_headers X-Auth-Request-User X-Auth-Request-Preferred-Username X-Auth-Request-Groups"
              ]
            else
              [
                "\t\turi /oauth2/auth?allowed_emails=${
                  lib.concatMapStringsSep "," toString (
                    lib.unique (config.infra.forgejoLoginEverywhere ++ site.forgejoLogin)
                  )
                }"
              ]
          )
          ++ [
            "\t\t@signIn status 401"
            "\t\thandle_response @signIn {"
            "\t\t\trewrite * /oauth2/start"
            "\t\t\treverse_proxy oauth2-proxy:4180 {"
            "\t\t\t\theader_up X-Auth-Request-Redirect https://{host}{http.request.orig_uri}"
            "\t\t\t}"
            "\t\t}"
            "\t}"
          ]
        )
        # Response headers, each entry scoped to a path or a path regexp. In a
        # `route` they run in the order written, so a later entry overrides an
        # earlier one; outside one caddy sorts them by path and the catch-all
        # `/*` would win. `header` is an ordered handler with a default
        # position, so unlike rate_limit it needs no `order` line.
        ++ lib.optionals (site ? headers) (
          lib.concatLists (
            lib.imap0 (
              i: h: lib.optional (h ? pathRegexp) "\t@headers${toString i} path_regexp ${h.pathRegexp}"
            ) site.headers
          )
          ++ [ "\troute {" ]
          ++ lib.concatLists (
            lib.imap0 (
              i: h:
              [ "\t\theader ${if h ? pathRegexp then "@headers${toString i}" else h.path} {" ]
              ++ lib.mapAttrsToList (name: value: "\t\t\t${name} \"${value}\"") h.values
              ++ [ "\t\t}" ]
            ) site.headers
          )
          ++ [ "\t}" ]
        )
        # A `handle` of its own, NOT a bare `respond`: caddy orders `handle`
        # before `respond`, so on git.<domain> — whose upstream sits inside
        # handle blocks for restrictRunners — a bare respond would never run
        # and block nothing. Emitted before those handles, and named-matcher
        # handles keep their written order, so this one is tried first. 404
        # rather than 403: nothing to see here.
        ++ lib.optionals (site ? blockedPaths) [
          "\t@blocked path ${lib.concatStringsSep " " site.blockedPaths}"
          "\thandle @blocked {"
          "\t\trespond 404"
          "\t}"
        ]
        # A prefix that moved to a host of its own. `handle_path` strips the
        # prefix, so `{uri}` inside it is the rest of the path plus the query;
        # the bare prefix, which that does not match, is its own `redir`.
        # 308 rather than 301 so a POST would survive, and neither is a
        # reason to keep the old site around.
        ++ lib.concatMap (r: [
          "\tredir ${r.from} https://${r.to}/ 308"
          "\thandle_path ${r.from}/* {"
          "\t\tredir * https://${r.to}{uri} 308"
          "\t}"
        ]) (site.redirects or [ ])
        ++ (
          if site ? root then
            [ "\troot * ${site.root}" ]
            # No `browse`: a missing index.html is a 404, not a listing of
            # whatever else the workflow put there.
            ++ (
              if site.precompressed or false then
                [
                  "\tfile_server {"
                  "\t\tprecompressed br"
                  "\t}"
                ]
              else
                [ "\tfile_server" ]
            )
          else if site.rewriteHost or false then
            [
              "\treverse_proxy ${site.upstream} {"
              "\t\theader_up Host {upstream_hostport}"
              "\t}"
            ]
          else if site.restrictRunners or false then
            # `handle` blocks are mutually exclusive and evaluated in order, so
            # the trailing bare `handle` is what every non-runner client falls
            # through to. A plain `reverse_proxy` outside a handle would run for
            # runner requests too and defeat the whole thing.
            [
              "\t@runner remote_ip ${lib.concatStringsSep " " (lib.attrValues runnerIPv4s)}"
              "\thandle @runner {"
              "\t\t@runner_api {"
              "\t\t\tpath ${lib.concatStringsSep " " runnerApiPaths}"
              # Nothing else a runner needs is a DELETE, PATCH or PUT, so none
              # of them get through even if a path entry matches more than meant.
              "\t\t\tmethod GET POST"
              "\t\t}"
              "\t\thandle @runner_api {"
              "\t\t\treverse_proxy ${site.upstream}"
              "\t\t}"
              # The one PUT: upload-artifact sends the file itself to the signed
              # URL CreateArtifact returns, a PUT under the same twirp service.
              # The GET/POST-only matcher above 403'd it (photocraft's pages
              # run, 2026-10-09), after the CreateArtifact POST had passed.
              "\t\t@runner_upload {"
              "\t\t\tpath ${runnerArtifactPath}"
              "\t\t\tmethod PUT"
              "\t\t}"
              "\t\thandle @runner_upload {"
              "\t\t\treverse_proxy ${site.upstream}"
              "\t\t}"
              "\t\trespond \"not permitted from a CI runner\" 403"
              "\t}"
              "\thandle {"
              "\t\treverse_proxy ${site.upstream}"
              "\t}"
            ]
          else
            [ "\treverse_proxy ${site.upstream}" ]
        )
        ++ [ "}" ]
      ) sites
      # One block for all of them: a site address with an explicit port gets no
      # automatic http->https redirect from caddy, and a 404 from the public :80
      # listener is a worse answer than a redirect. See `tailnetHttpPort`.
      ++ lib.optionals (tailnetSites != [ ]) [
        ""
        "${lib.concatMapStringsSep ", " (s: "http://${s.host}:${toString tailnetHttpPort}") tailnetSites} {"
        "\tredir https://{host}{uri}"
        "}"
      ]
    )
    + "\n"
  );
in
{
  # The sign-in is scoped to tailnet peers (see `forgejoLogin` above), so on a
  # PUBLIC site every non-tailnet visitor would skip it entirely. auth.<domain>
  # is tailnet-only as well. Gating a public site means moving both first.
  assertions = map (site: {
    assertion = site.tailnet or false;
    message = "caddy: ${site.host} sets forgejoLogin or forgejoOrg but is not a tailnet site; the sign-in only covers tailnet peers.";
  }) (lib.filter (site: site ? forgejoLogin || site ? forgejoOrg) sites);

  virtualisation.oci-containers.containers.caddy = {
    # Built locally rather than pulled — caddy 2.11.4 plus the rate-limit
    # module. imageFile loads the tarball; image just names what it loaded.
    image = "caddy-ratelimit:${pkgs.caddy.version}";
    imageFile = caddyImage;

    ports = [
      "80:80"
      "443:443"
      # HTTP/3. The nftables input chain has to allow udp 443 for this to be
      # more than decoration.
      "443:443/udp"

      # The tailnet listeners. Published on 0.0.0.0 like everything else and
      # kept private the same way dozzle:8080 always has been — neither port is
      # in the firewall's public allow-lists, so only `iifname tailscale0
      # accept` reaches them. If that ever slips, the https one still aborts
      # every peer that is neither tailnet nor kuma; see `tailnetCidr`.
      "${toString tailnetHttpPort}:${toString tailnetHttpPort}"
      "${toString tailnetHttpsPort}:${toString tailnetHttpsPort}"
      # HTTP/3 on the tailnet listener. The firewall redirects tailscale0's
      # udp 443 here, and the tailnet sites advertise `h3=":443"` (see the
      # Alt-Svc override above), so every tailnet client takes that path —
      # including a browser still holding the public listener's `h3=":443"`.
      # Kept private like its tcp twin: in neither allow-list.
      "${toString tailnetHttpsPort}:${toString tailnetHttpsPort}/udp"
    ];

    volumes = [
      "${caddyfile}:/etc/caddy/Caddyfile:ro"
      "/var/lib/acme/${domain}:${certDir}:ro"
      # Read-only, and written only by workflow jobs. Docker creates the volume
      # empty on first start, so every pages URL 404s until something publishes.
      "${pagesVolume}:${pagesRoot}:ro"
      # Only the public half; the key never enters this container.
      "/var/lib/kuma-client-cert/cert.pem:${kumaClientCert}:ro"
    ];

    networks = [ proxyNetwork ];

    extraOptions = [
      # A fixed address, so the firewall can DNAT tailnet 80/443 straight to
      # caddy and keep the client's address (#43). See `infra.caddyIPv4`.
      "--ip=${config.infra.caddyIPv4}"

      # Not root. The certificate directory is group-owned by `caddy` (see
      # modules/acme.nix), so this account reads exactly those files and
      # nothing else on the host.
      "--user=${id}:${id}"

      "--read-only"
      "--security-opt=no-new-privileges:true"

      # NET_BIND_SERVICE is NOT for binding: docker sets
      # net.ipv4.ip_unprivileged_port_start=0, so any uid may bind 80 and 443.
      # It is here because /usr/bin/caddy carries a file capability, and the
      # kernel refuses to exec such a binary when the bounding set is empty —
      # `--cap-drop=ALL` alone fails with "exec: operation not permitted"
      # before caddy runs at all.
      "--cap-drop=ALL"
      "--cap-add=NET_BIND_SERVICE"

      # /data and /config were named volumes, which a non-root container cannot
      # write because docker creates them root-owned. They are ephemeral here
      # instead: with certificates supplied by acme and the admin API off, that
      # storage holds OCSP staples and an autosave, both re-derived on start.
      # uid/gid rather than mode=1777, so nothing in the container is
      # world-writable.
      "--tmpfs=/tmp:rw,noexec,nosuid,nodev,size=16m,uid=${id},gid=${id},mode=0700"
      "--tmpfs=/data:rw,nosuid,nodev,size=16m,uid=${id},gid=${id},mode=0700"
      "--tmpfs=/config:rw,nosuid,nodev,size=4m,uid=${id},gid=${id},mode=0700"
    ];
  };

  # THE SPLIT-DNS RESOLVER. Answers exactly the half-public names with the
  # tailnet address and nothing else: any other name is outside its zone and
  # gets REFUSED, and an AAAA for these names is an empty answer (neither has
  # a public AAAA either). Bound to the tailnet address alone, so the internet
  # cannot even reach it; the input chain would drop 53 anyway. The tailnet
  # policy has to allow 53 to this host (tofu/tailscale-policy.hujson).
  #
  # IF IT IS DOWN, tailnet devices most likely cannot resolve these two names
  # at all: split DNS sends them ONLY here, and Tailscale documents no
  # fallback. The internet is unaffected, and both names are served by this
  # same box anyway, so the case that matters is CoreDNS alone failing —
  # Restart=on-failure (from the upstream module) covers it. Deploy this
  # before `tofu apply` points the tailnet at it.
  services.coredns = {
    enable = true;
    config = ''
      ${lib.concatStringsSep " " splitDnsHosts} {
        bind ${tailnetIPv4}
        hosts {
          ${tailnetIPv4} ${lib.concatStringsSep " " splitDnsHosts}
          ttl 300
        }
      }
    '';
  };

  # The address exists only once tailscaled has brought tailscale0 up, and a
  # bind to an absent address fails. Wait for it rather than crash-looping
  # through boot. 60 seconds, under systemd's default 90-second start timeout,
  # which counts ExecStartPre. Matched as "inet <addr>/" so 100.109.115.120
  # cannot satisfy a wait for 100.109.115.12.
  systemd.services.coredns = {
    after = [ "tailscaled.service" ];
    wants = [ "tailscaled.service" ];
    serviceConfig.ExecStartPre = "${pkgs.writeShellScript "wait-for-tailnet-address" ''
      for _ in {1..60}; do
        ${pkgs.iproute2}/bin/ip -4 addr show dev tailscale0 2>/dev/null \
          | ${pkgs.gnugrep}/bin/grep -qF "inet ${tailnetIPv4}/" && exit 0
        ${pkgs.coreutils}/bin/sleep 1
      done
      echo "tailscale0 never got ${tailnetIPv4}" >&2
      exit 1
    ''}";
  };

  systemd.services = {
    # KUMA'S CLIENT CERTIFICATE, the one identity the tailnet listener accepts
    # from off the tailnet (see `tailnetCidr`). Generated here once rather than
    # kept in sops: nothing but kuma needs the key, and kuma keeps its own copy
    # in its monitor settings, so there is no second place it must match.
    #
    # Self-signed and used as its own trust root. clientAuth EKU because Go
    # refuses a client certificate without it.
    #
    # TO PUT IT IN KUMA: each tailnet monitor, Authentication method mTLS, with
    #   sudo cat /var/lib/kuma-client-cert/{cert,key}.pem
    # as Cert and Key and Cert also as CA. A monitor without it is aborted.
    #
    # ponytail: ten years and no rotation. Rotate by deleting the directory,
    # `systemctl restart kuma-client-cert docker-caddy`, then re-pasting into kuma.
    kuma-client-cert = {
      description = "Generate kuma's client certificate for caddy's tailnet listener";
      requiredBy = [ "docker-caddy.service" ];
      before = [ "docker-caddy.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        StateDirectory = "kuma-client-cert";
        StateDirectoryMode = "0755";
        UMask = "0077";
      };
      script = ''
        cd /var/lib/kuma-client-cert
        [ -s cert.pem ] && [ -s key.pem ] && exit 0
        ${pkgs.openssl}/bin/openssl req -x509 -nodes -days 3650 \
          -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
          -subj "/${kumaClientSubject}" \
          -addext "basicConstraints=critical,CA:FALSE" \
          -addext "extendedKeyUsage=clientAuth" \
          -keyout key.pem -out cert.pem
        # The cert is public and caddy's uid must read it; the key stays 0600.
        chmod 0644 cert.pem
      '';
    };

    # acme writes the certificate before anything can serve it. Without this a
    # first boot starts caddy against an empty directory and it exits.
    docker-caddy = {
      after = [ "acme-${domain}.service" ];
      wants = [ "acme-${domain}.service" ];
    };
  };
}
