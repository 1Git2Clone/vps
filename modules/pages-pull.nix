# Pulls the docs site (hutao/vps's `pages` artifact) from the GitHub mirror's
# Actions into /var/lib/pages, which caddy serves read-only. No Forgejo
# runner, so nothing is published from Forgejo.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (config.infra) domain;

  fqdn = "git.${domain}";
  pagesRoot = "/var/lib/pages";

  # The one repo whose pages are built on GitHub, and where it is served.
  githubRepo = "1Git2Clone/vps";
  githubDest = "hutao/vps";
  tokenFile = config.sops.secrets.pages_github_token.path;
in
{
  systemd.services.pages-pull = {
    description = "Fetch published pages artifacts into the pages volume";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];

    serviceConfig = {
      Type = "oneshot";

      # ponytail: still root; /var/lib/pages is root-owned from the docker days.
      # A DynamicUser= needs a chown of it first.
      User = "root";

      # So root is bounded instead. This unit parses a ZIP fetched over the
      # network with unzip, which is the one place in this module where hostile
      # CONTENT meets a parser, and the mitigation that matters is that a win
      # there reaches nothing worth having. Under these settings a compromised
      # unzip can write to the pages volume and its own PrivateTmp and nothing
      # else — not /var/lib/sops-nix, not /etc, not /home, with no way to gain a capability back.
      PrivateTmp = true;
      ProtectSystem = "strict";
      StateDirectory = "pages";
      StateDirectoryMode = "0755";
      ProtectHome = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      RestrictSUIDSGID = true;
      RestrictNamespaces = true;
      RestrictRealtime = true;
      LockPersonality = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      # curl needs inet + the unix socket that nsswitch/resolved answer on.
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      SystemCallFilter = [ "@system-service" ];
      SystemCallArchitectures = "native";
      # root owns every path this writes, so DAC never needs overriding and the
      # whole bounding set can go. Keeps a setuid binary in the closure from
      # being useful even if RestrictSUIDSGID were ever relaxed.
      CapabilityBoundingSet = [ ];
    };

    path = with pkgs; [
      curl
      jq
      unzip
      coreutils
    ];

    script = ''
      set -euo pipefail

      # Set, not incremented: one bad repo is enough to fail the unit at the
      # end. Whether it was one repo or all of them, the answer is "look at
      # the journal", not a count.
      failed=0

      # publish REPO STAMP URL [CURL ARGS...]: download the artifact zip at URL
      # and swap it in as REPO's site. Call it in a subshell: it stops at the
      # first failure and leaves an EXIT trap behind. STAMP is what the last
      # publish of REPO is remembered by.
      publish() {
        local repo=$1 id=$2 url=$3
        shift 3

        # Skip an unchanged build rather than churning the volume every 5
        # minutes: the id only moves when a new artifact is uploaded.
        # Checked BEFORE downloading anything — the point of this guard is
        # a true no-op on the common path, not just a skipped rename after
        # paying for a fetch-and-discard.
        stamp="${pagesRoot}/.stamp-$(echo "$repo" | tr / _)"
        if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$id" ]; then
          echo "$repo already at artifact $id"
          return 0
        fi

        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT

        curl -fsSL --max-time 120 "$@" "$url" -o "$tmp/pages.zip"
        unzip -q "$tmp/pages.zip" -d "$tmp/out"

        # THE ARTIFACT IS UNTRUSTED CONTENT AND THIS IS WHERE IT STOPS BEING
        # ABLE TO POINT SOMEWHERE ELSE.
        #
        # It was built on the CI runner, the one machine this estate treats as
        # hostile (docs/src/architecture/runner.md). Layers 1-5 there are
        # address-and-path controls; an artifact is the one thing that crosses
        # the boundary carrying CONTENT, and the caddy allow-list has to admit
        # the ArtifactService route for publishing to work at all.
        #
        # Info-ZIP already refuses the two obvious escapes — it strips `../`
        # and "warning: stripped absolute path spec from /x", and it will not
        # write THROUGH a symlink ("checkdir error: exists but is not
        # directory"). What it does do is RESTORE a symlink, target and all,
        # and `cp -a` below then preserves it. Verified on unzip 6.00.
        #
        # That is enough on its own, because caddy's file_server follows a
        # symlink out of its root — verified against caddy 2.11 with a tree
        # containing `leak -> <file outside the root>` and `slash -> /`, both
        # answered 200. The caddy container mounts /etc/caddy/certs, and
        # modules/acme.nix group-owns that directory BY caddy precisely so it
        # can read key.pem. So one `ln -s` in a published artifact reads out
        # the private key for the apex certificate and all its SANs, over
        # https://pages.<domain>/<owner>/<repo>/.
        #
        # A published site is files and directories. A symlink in one has no
        # legitimate use here, so it is deleted rather than resolved or
        # rejected: a rejection would let one malformed artifact wedge a repo's
        # publishing, and this way the rest of the tree still goes live.
        #
        # -type l is the LINK itself, never its target, so this cannot follow
        # a link out of $tmp and delete something real. Covered by
        # checks.pages-pull-strips-symlinks.
        #
        # BROADENED FROM `-type l` to an allow-list of entry types. A
        # published site is regular files and directories; everything else
        # goes. The concrete gap that closed: a zip cannot carry a device
        # node or a socket, but it CAN carry a fifo, and `cp -a` preserves
        # one into the served tree, where caddy's file_server blocks forever
        # on open(2) the first time anyone requests that path. Deleting by
        # what is ALLOWED rather than by what is known-bad also means the
        # next entry type an archive format learns does not get a free pass.
        find "$tmp/out" ! -type f ! -type d -delete

        # Info-ZIP already drops setuid/setgid on extraction, so `a-s` is
        # belt-and-braces against a future extractor that does not. `go-w` is
        # NOT redundant: zip stores a mode, and a world-writable file in the
        # pages volume is one that any process on this host can rewrite after
        # publication, with caddy serving whatever it finds on the next
        # request. Runs AFTER the delete above, so there is no symlink left
        # for chmod -R to follow out of $tmp.
        chmod -R a-s,go-w "$tmp/out"

        # ATOMIC SWAP. caddy serves this read-only and a half-written tree
        # is a half-broken site, so the new content is staged as a sibling
        # and renamed over the old one — rename(2) within a filesystem is
        # atomic.
        dest="${pagesRoot}/$repo"
        staging="$dest.new"
        install -d -m 0755 "$(dirname "$dest")"
        rm -rf "$staging"
        cp -a "$tmp/out" "$staging"
        rm -rf "$dest.old"
        if [ -e "$dest" ]; then mv "$dest" "$dest.old"; fi
        mv "$staging" "$dest"
        rm -rf "$dest.old"

        echo "$id" > "$stamp"
        echo "$repo updated to artifact $id"
      }

      # THE GITHUB MIRROR. ${githubDest}'s CI runs on ${githubRepo} since the
      # Forgejo runner was retired, so its `pages` artifact comes from there.
      # GitHub wants a token even for a public repo's artifacts (sops
      # pages/github_token: fine-grained, that repo only, Actions read-only).
      # Only runs on main publish, so a branch can dispatch pages.yml to test
      # the build without going live. curl does not resend the Authorization
      # header on the redirect to blob storage, which is another host. The
      # token goes in through -K, not argv, so ps never shows it.
      set +e
      (
        set -euo pipefail
        auth() { printf 'header = "Authorization: Bearer %s"\n' "$(cat ${tokenFile})"; }
        api="https://api.github.com/repos/${githubRepo}/actions/artifacts"

        # A fork's pull request can name its branch `main` and upload a
        # `pages` artifact into this repo's runs, so the branch alone proves
        # nothing: the run must come from this repo, and from pages.yml.
        found=$(curl -fsS --max-time 30 -K <(auth) "$api?name=pages&per_page=100" \
          | jq -r '[.artifacts[] | select(.expired != true)
                     | select(.workflow_run.head_branch == "main")
                     | select(.workflow_run.head_repository_id == .workflow_run.repository_id)]
                   | sort_by(.created_at) | last // empty | "\(.id) \(.workflow_run.id)"')
        if [ -z "$found" ]; then
          echo "pages-pull: ${githubRepo} has no live pages artifact from main"
          exit 0
        fi
        read -r id run <<<"$found"
        workflow=$(curl -fsS --max-time 30 -K <(auth) \
          "https://api.github.com/repos/${githubRepo}/actions/runs/$run" | jq -r .path)
        if [ "$workflow" != ".github/workflows/pages.yml" ]; then
          echo "pages-pull: artifact $id came from $workflow, not pages.yml; refusing it" >&2
          exit 1
        fi

        publish "${githubDest}" "github-$id" "$api/$id/zip" -K <(auth)
      )
      rc=$?
      set -e
      if [ "$rc" -ne 0 ]; then
        echo "pages-pull: ${githubRepo} FAILED (exit $rc), see above" >&2
        failed=1
      fi

      # A failed oneshot does not disable its timer — only the unit fails,
      # and OnCalendar fires again next tick regardless — so exiting non-zero
      # here costs nothing but makes `systemctl status`/the journal show red
      # instead of quietly reporting success while a repo is stuck stale.
      if [ "$failed" -ne 0 ]; then
        echo "pages-pull: one or more repos failed this run" >&2
        exit 1
      fi
    '';
  };

  systemd.timers.pages-pull = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # EVERY FIVE MINUTES since the GitHub mirror publishes hutao/vps: no
      # webhook reaches this box from GitHub, so the timer is its only trigger.
      # A tick that finds nothing new is one GitHub request and a few local ones.
      OnCalendar = "*:0/5";
      Persistent = true;
    };
  };
}
