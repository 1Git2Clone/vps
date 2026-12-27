{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    simple-nixos-mailserver = {
      url = "gitlab:simple-nixos-mailserver/nixos-mailserver/nixos-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # The circuit breaker. See the `deploy` output below.
    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Checks and applies the packs' options.txt. See packs/mrpack.nix.
    mcopts = {
      url = "git+https://git.hu-tao.dev/hutao/mcopts";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Official SillyTavern UI extensions. Sources are copied into a writable
    # Docker volume, and refreshed only when their lockfile pins change.
    st-promptinspect = {
      url = "github:SillyTavern/Extension-PromptInspector";
      flake = false;
    };
    st-quickpersona = {
      url = "github:SillyTavern/Extension-QuickPersona";
      flake = false;
    };
    st-notebook = {
      url = "github:SillyTavern/Extension-Notebook";
      flake = false;
    };
    st-topbar = {
      url = "github:SillyTavern/Extension-TopInfoBar";
      flake = false;
    };
    st-dice = {
      url = "github:SillyTavern/Extension-Dice";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      disko,
      sops-nix,
      deploy-rs,
      mcopts,
      ...
    }@inputs:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      # Which systems get a dev shell. `system` above is the DEPLOY TARGET; the
      # shell is entered on a workstation, which is routinely a Mac. Every tool
      # in the shell below is available on all four — including nixos-anywhere,
      # nixos-rebuild and deploy-rs — so one list serves them all. Everything
      # that describes the box itself (nixosConfigurations, packages, apps)
      # stays pinned to `system`.
      #
      # These are nixpkgs' four mainstream systems. Listing one costs nothing
      # until someone actually enters that shell — the attribute is lazy and
      # nothing is fetched or built for a system nobody uses — so the list is
      # the full set rather than only the ones known to be in use today.
      devSystems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
        "x86_64-darwin"
      ];

      mkVps =
        extraModules:
        nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            ./configuration.nix
            ./disk-config.nix
            disko.nixosModules.disko
            sops-nix.nixosModules.sops
            inputs.simple-nixos-mailserver.nixosModules.default
            # The packs' options go through mcopts; see packs/mrpack.nix.
            { _module.args.mcopts = mcopts.packages.${system}.default; }
            {
              _module.args.sillytavernExtensions = {
                Extension-PromptInspector = inputs.st-promptinspect;
                Extension-QuickPersona = inputs.st-quickpersona;
                Extension-Notebook = inputs.st-notebook;
                Extension-TopInfoBar = inputs.st-topbar;
                Extension-Dice = inputs.st-dice;
              };
            }
          ]
          ++ extraModules;
        };

      # The local QEMU VM. disk-config.nix targets /dev/vda, which is what
      # virtio gives it.
      vps = mkVps [ ];

      # What tofu installs. Hetzner Cloud presents the root disk as /dev/sda, so
      # the two configurations differ in exactly one line — everything else,
      # including every container, is shared.
      vps-hetzner = mkVps [
        { disko.devices.disk.main.device = "/dev/sda"; }
      ];

      # Every world's modpack, keyed mc1 to mc5. See packs/default.nix.
      mrpacks = import ./packs {
        inherit (pkgs) callPackage;
        mcopts = mcopts.packages.${system}.default;
      };
    in
    {
      nixosConfigurations = {
        inherit vps vps-hetzner;
      };

      # ── Circuit breaker ────────────────────────────────────────────────────
      # `deploy .#vps` activates the new closure, then waits for confirmation
      # over a FRESH connection. If that connection cannot be made — the case
      # where a bad firewall or sshd change has locked you out, which is the
      # failure you genuinely cannot recover from without the Hetzner console —
      # the box rolls itself back to the previous generation unattended.
      #
      # What this does and does not cover, stated plainly so nobody is surprised
      # mid-incident:
      #
      #   lockout (firewall / sshd / networking)  → auto-rollback, this
      #   unbootable kernel or initrd             → GRUB generation menu, 5s timeout
      #   a container fails to start              → NOT auto-rolled back; you
      #                                             still have ssh, so
      #                                             `nixos-rebuild --rollback`
      #
      # The last one is deliberate. deploy-rs confirms reachability, not service
      # health, and a container crashlooping is both visible and recoverable —
      # rolling the whole system back for it would be the wrong reflex.
      # ONE attrset rather than `deploy.nodes.vps` plus a generated sibling:
      # Nix cannot merge an assignment to `deploy.nodes` with an assignment to
      # `deploy.nodes.vps` in the same set, and the runners have to be generated
      # rather than written out.
      deploy.nodes = {
        vps = {
          # The MagicDNS name, not an IP: it survived the primary-IP swap during
          # the migration, so the same command works before and after a cutover.
          #
          # This is the tailnet node name, which is NOT the same thing as
          # networking.hostName — renaming the machine in the tailscale admin
          # console changes it and silently breaks deploys with
          # "Host key verification failed" or a DNS failure. Check with
          # `tailscale status` if a deploy suddenly cannot reach the box.
          hostname = "vps";

          profiles.system = {
            sshUser = "hutao";
            user = "root";
            path = deploy-rs.lib.${system}.activate.nixos self.nixosConfigurations.vps-hetzner;

            # Port 2222 reaches the host's own sshd. The default port is
            # forgejo's, and Tailscale SSH is off (modules/services.nix).
            #
            # One shared connection, so the key's passphrase is asked once
            # rather than per ssh call. The rollback confirmation opts out (the
            # ssh wrapper in the dev shell): it has to prove a NEW connection
            # still gets in, which a connection opened before the activation
            # cannot. That is a second passphrase prompt, inside confirmTimeout.
            sshOpts = [
              "-p"
              "2222"
              "-o"
              "ControlMaster=auto"
              "-o"
              "ControlPath=\${XDG_RUNTIME_DIR}/ssh-cm-%C"
              "-o"
              "ControlPersist=20m"
            ];

            # sudo needs a password (modules/security.nix). deploy-rs asks for
            # it once up front and pipes it to every sudo, the confirmation
            # included, so the agent is never forwarded to the box during a
            # deploy.
            interactiveSudo = true;

            magicRollback = true;
            autoRollback = true;

            # Long enough for every container to be recreated on a config change,
            # short enough that a hung activation is not an outage.
            confirmTimeout = 120;

            # 15 minutes, raised from 300s for the serenity-bot image build.
            #
            # That build runs INSIDE activation: serenity-bot-image.service is a
            # Type=oneshot wanted by multi-user.target, so switch-to-configuration
            # starts it and blocks on a Rust release build. Upstream's Dockerfile
            # has no cargo-chef layer — `COPY . .` then `cargo build` — so EVERY
            # rev bump invalidates the whole build, not just the first one.
            #
            # MEASURED on this host, 2026-09-04, cold cache including the
            # rust:1.94-bullseye and debian:bullseye-slim pulls: 3m28s
            # (cargo itself 3m03s). 900s is ~4x that.
            #
            # An earlier version of this comment guessed "tens of minutes" and set
            # 2100s. That was wrong by an order of magnitude, and the guess is why
            # the number is now written down with a date next to it: 300s would
            # have very nearly worked, at about 17% headroom, which is too thin
            # for a slower network or a loaded box but nowhere near needing 35
            # minutes. Re-measure rather than re-guess if the build grows.
            #
            # Deliberately LONGER than the build unit's own TimeoutStartSec
            # (10min, in modules/containers/serenity-bot.nix). That unit only
            # covers the boot path now, but an overrun there should still read as
            # "serenity-bot-image.service: Start operation timed out" rather than
            # an unexplained rollback. Keep the ordering if either number moves.
            #
            # This timeout is what bounds the build on a DEPLOY, because the build
            # happens in the activation script itself — deliberately, since that
            # is the one phase of a switch where the old container is still
            # serving (see the phase list in modules/containers/serenity-bot.nix).
            # Activation therefore still WAITS for the compile, which is why this
            # number stays where it is; the bot just does not go down for it.
            #
            # The cost is still borne by every deploy, so the durable fix stands:
            # build the image off-box — same architecture, so a native build here
            # and a pushed closure there, not a cross-compile — and ship it as an
            # imageFile so activation only does `docker load`.
            activationTimeout = 900;
          };
        };
      };

      # deployChecks gives two checks, and only one of them was ever meant to be
      # built here. `deploy-activate` references the whole system closure by
      # design, so it is evaluated and never built — that is what the
      # `--no-build` on CI's `nix flake check` is for.
      #
      # `deploy-schema` LOOKS like the cheap one and is not. The check itself is
      # a single command:
      #
      #   check-jsonschema --schemafile interface.json deploy.json
      #
      # but deploy.json carries the activation path as a CONTEXT-BEARING string
      # — `"path": "/nix/store/...-activatable-nixos-system-hu-tao-..."` — and a
      # string with context is a build input. So realising that 200-byte JSON
      # realises the system closure, and deploy-rs with it FROM SOURCE: it
      # `follows` our nixpkgs, so its binary is a cache miss and CI compiles
      # ~200 Rust crates to validate a document it already has.
      #
      # MEASURED on the Forgejo runner, 2026-09-12: 4m43s and still compiling,
      # in a step whose comment claimed "no Rust toolchain and no system
      # closure". The derivation graph is 5367 paths; the same JSON comes out of
      # `nix eval --json .#deploy` in 5.9s.
      #
      # unsafeDiscardStringContext is what cuts the link. The bytes do not
      # change — the path is still spelled out in full and still validated
      # against the schema — but Nix stops treating it as something to build.
      # `unsafe` means one specific thing: the store path in the output is no
      # longer guaranteed to exist. That is correct for a file handed to a
      # schema validator, which reads it as a string. It would NOT be correct
      # for anything that dereferences the path, so do not copy this idiom into
      # a check that actually deploys.
      checks =
        let
          deployJson = pkgs.writeText "deploy.json" (
            builtins.unsafeDiscardStringContext (builtins.toJSON self.deploy)
          );
        in
        nixpkgs.lib.recursiveUpdate
          (builtins.mapAttrs (_system: deployLib: deployLib.deployChecks self.deploy) deploy-rs.lib)
          {
            ${system} =
              # mc<N>-pack: every hard dependency in that world's pack met on
              # both sides. Sandboxed: the jars are the same pinned fetches the
              # pack is built from.
              nixpkgs.lib.mapAttrs' (k: v: nixpkgs.lib.nameValuePair "${k}-pack" v.check) mrpacks
              # mc<N>-options: the -with-options build, which fails on an
              # options.txt Minecraft would throw away (mcopts check).
              // nixpkgs.lib.mapAttrs' (k: v: nixpkgs.lib.nameValuePair "${k}-options" v.withOptions) mrpacks
              // {
                sillytavern-extension-seeding =
                  pkgs.runCommand "sillytavern-extension-seeding"
                    {
                      nativeBuildInputs = [
                        pkgs.bash
                        pkgs.coreutils
                        pkgs.diffutils
                        pkgs.findutils
                      ];
                    }
                    ''
                      bash ${./tests/seed-sillytavern-extensions.sh} ${./scripts/seed-sillytavern-extensions.sh}
                      touch $out
                    '';

                # Same attribute name deployChecks used, so CI's
                # `nix build .#checks.x86_64-linux.deploy-schema` is unchanged.
                deploy-schema = pkgs.runCommand "deploy-schema" { } ''
                  ${pkgs.check-jsonschema}/bin/check-jsonschema \
                    --schemafile ${deploy-rs}/interface.json ${deployJson}
                  touch $out
                '';

                # The guard on the check above, and the reason it is not redundant:
                # a validator that silently does nothing passes forever. If the
                # schemafile path ever goes stale, or check-jsonschema changes how
                # it takes arguments, `deploy-schema` keeps exiting 0 over a
                # document it never read — and we would not find out until a broken
                # deploy.json reached a real deploy.
                #
                # So: feed the SAME invocation a node with no `hostname`, which
                # interface.json marks required, and fail if it is accepted.
                deploy-schema-rejects-bad-input = pkgs.runCommand "deploy-schema-rejects-bad-input" { } ''
                  if ${pkgs.check-jsonschema}/bin/check-jsonschema \
                       --schemafile ${deploy-rs}/interface.json \
                       ${
                         pkgs.writeText "bad-deploy.json" (builtins.toJSON { nodes.vps.profiles.system.path = "/dev/null"; })
                       } >/dev/null 2>&1
                  then
                    echo "schema validation accepted a node with no hostname" >&2
                    exit 1
                  fi
                  touch $out
                '';

                # tests/loopback-isolation.nix: the real firewall.nix lets
                # caddy's uid alone reach the containers' loopback ports.
                # HAND-RUN like the one above (needs /dev/kvm).
                loopback-isolation = import ./tests/loopback-isolation.nix {
                  inherit nixpkgs system;
                };

                # The pages artifact is the ONE thing that crosses from the
                # hostile runner into this host carrying content rather than an
                # address, and modules/pages-pull.nix strips symlinks out of it
                # before caddy is ever pointed at the tree. Without that strip,
                # one `ln -s /etc/caddy/certs/key.pem x` in a published artifact
                # serves the apex certificate's private key at
                # https://pages.<domain>/<owner>/<repo>/x — caddy's file_server
                # follows a symlink out of its root, and modules/acme.nix
                # group-owns the certificate directory BY caddy on purpose.
                #
                # Two halves, and the second is why this is not just another
                # grep-the-text check:
                #
                #   * ORDER — the strip has to sit after the unzip and before the
                #     `cp -a` that copies the tree out of $tmp, or it runs on the
                #     wrong side of the thing it protects. Same shape as
                #     runner-firewall-ordering above, and the same reason: review
                #     cannot see order, and getting it wrong fails silently with
                #     every site still publishing correctly.
                #
                #   * BEHAVIOUR — the exact line is lifted out of the evaluated
                #     unit and EVAL'd against a tree unpacked from a hostile zip
                #     built right here. A retyped copy of the line would prove
                #     nothing about the one that ships; this way, weakening
                #     production's `find` (dropping `-type l`, say, or pointing it
                #     at the wrong directory) fails here.
                #
                # `script` is a plain Nix string — it interpolates only `fqdn` and
                # `pagesRoot`, both ordinary strings — so writing it out drags in
                # no closure, per the deploy-schema lesson above.
                # modules/mirror-sync.nix's one promise: upstream main and tags
                # reach the mirror, and a REWRITTEN upstream main does not. The
                # script is lifted from the evaluated unit and run against local
                # repos standing in for GitHub and Forgejo, so loosening the
                # production push (a `+` or `--force`) fails here.
                mirror-sync-refuses-rewrites =
                  let
                    script = self.nixosConfigurations.vps-hetzner.config.systemd.services.mirror-sync.script;
                    scriptFile = pkgs.writeText "mirror-sync-script.sh" script;
                  in
                  pkgs.runCommand "mirror-sync-refuses-rewrites" { nativeBuildInputs = [ pkgs.git ]; } ''
                    set -euo pipefail
                    export HOME=$PWD GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
                    git config --global init.defaultBranch main

                    git init -q work && cd work
                    git commit -q --allow-empty -m one && git tag v1
                    git init -q --bare ../up/owner/app.git
                    git push -q ../up/owner/app.git main --tags
                    # The mirror already has upstream's first commit and a branch
                    # of its own, like a Forgejo repo with `pages`.
                    git init -q --bare ../dst/app.git
                    git push -q ../dst/app.git main main:pages
                    git commit -q --allow-empty -m two && git tag v2
                    git push -q ../up/owner/app.git main --tags
                    cd ..

                    mkdir creds state && echo token > creds/token
                    run() {
                      MIRRORS=owner/app SRC_BASE=file://$PWD/up DST_BASE=file://$PWD/dst \
                        CREDENTIALS_DIRECTORY=$PWD/creds STATE_DIRECTORY=$PWD/state \
                        bash ${scriptFile}
                    }

                    run
                    [ "$(git -C dst/app.git rev-parse main)" = "$(git -C up/owner/app.git rev-parse main)" ]
                    git -C dst/app.git rev-parse -q --verify refs/tags/v2 >/dev/null
                    [ "$(git -C dst/app.git log -1 --format=%s pages)" = one ]

                    # Upstream throws its history away.
                    before=$(git -C dst/app.git rev-parse main)
                    cd work && git checkout -q --orphan wiped && git commit -q --allow-empty -m wiped
                    git push -q -f ../up/owner/app.git wiped:main && cd ..
                    if run; then
                      echo "mirror-sync-refuses-rewrites: a rewritten upstream main was pushed" >&2
                      exit 1
                    fi
                    [ "$(git -C dst/app.git rev-parse main)" = "$before" ]
                    touch $out
                  '';

                pages-pull-strips-symlinks =
                  let
                    script = self.nixosConfigurations.vps-hetzner.config.systemd.services.pages-pull.script;
                    scriptFile = pkgs.writeText "pages-pull-script.sh" script;
                  in
                  pkgs.runCommand "pages-pull-strips-symlinks"
                    {
                      nativeBuildInputs = [
                        pkgs.zip
                        pkgs.unzip
                      ];
                    }
                    ''
                      set -euo pipefail

                      # Comments in that script quote the commands below, so blank
                      # full-line comments before searching — the same
                      # false-positive runner-firewall-ordering hit.
                      clean=$(mktemp)
                      sed -E 's/^([[:space:]]*)#.*/\1/' ${scriptFile} > "$clean"

                      line() {
                        local pattern=$1 matches count
                        matches=$(grep -nF -- "$pattern" "$clean") || true
                        count=$(printf '%s\n' "$matches" | grep -c . || true)
                        if [ "$count" -ne 1 ]; then
                          echo "pages-pull-strips-symlinks: expected exactly 1 match for: $pattern (got $count)" >&2
                          exit 1
                        fi
                        printf '%s\n' "$matches" | cut -d: -f1
                      }

                      unzip_at=$(line 'unzip -q "$tmp/pages.zip" -d "$tmp/out"')
                      strip_at=$(line 'find "$tmp/out" ! -type f ! -type d -delete')
                      mode_at=$(line 'chmod -R a-s,go-w "$tmp/out"')
                      copy_at=$(line 'cp -a "$tmp/out" "$staging"')

                      if [ "$strip_at" -le "$unzip_at" ] || [ "$strip_at" -ge "$copy_at" ]; then
                        echo "pages-pull-strips-symlinks: the strip (line $strip_at) must sit between the unzip (line $unzip_at) and the cp (line $copy_at)" >&2
                        exit 1
                      fi

                      # The chmod must come AFTER the strip, or chmod -R walks a
                      # tree that still contains symlinks and follows one out of
                      # $tmp — which is the exact escape the strip exists to
                      # close, reintroduced by the line meant to harden it.
                      if [ "$mode_at" -le "$strip_at" ] || [ "$mode_at" -ge "$copy_at" ]; then
                        echo "pages-pull-strips-symlinks: the chmod (line $mode_at) must sit between the strip (line $strip_at) and the cp (line $copy_at)" >&2
                        exit 1
                      fi

                      # A hostile artifact, the shape a rooted runner would
                      # upload: an absolute symlink at the top level, one nested a
                      # directory down, and a real file that must SURVIVE — a
                      # "strip" that emptied the tree would otherwise pass.
                      mkdir -p src/nested
                      echo '<h1>a real page</h1>' > src/index.html
                      ln -s /etc/caddy/certs/key.pem src/leak
                      ln -s / src/nested/slash
                      ( cd src && zip -qry ../pages.zip . )

                      tmp=$PWD/work
                      mkdir -p "$tmp"
                      unzip -q "$tmp/../pages.zip" -d "$tmp/out"

                      # unzip restores symlinks; that is the whole premise.
                      # Assert it here so this check cannot quietly become
                      # vacuous if a future unzip stops doing it — at that point
                      # the strip may be unnecessary, but that is a decision to
                      # take deliberately, not to discover by a green check.
                      test -L "$tmp/out/leak"
                      test -L "$tmp/out/nested/slash"

                      # The entry types a zip cannot carry but the extracted tree
                      # can still acquire, planted directly because the point of
                      # the broadened strip is that it does not enumerate them.
                      # A fifo is the one that matters: cp -a preserves it and
                      # caddy's file_server blocks forever on open(2).
                      mkfifo "$tmp/out/pipe"
                      # Mode bits DO survive a zip, so this is the realistic half:
                      # a world-writable page that anyone on the host could rewrite
                      # after publication, with caddy serving whatever it finds.
                      #
                      # NO setuid/setgid FIXTURE, deliberately. The nix build
                      # sandbox mounts /build nosuid and the kernel refuses both
                      # bits ("install: cannot change permissions"), so a fixture
                      # here fails the check for a reason that has nothing to do
                      # with the code under test. The /6000 assertion below is kept
                      # anyway — it costs nothing and catches the day one appears.
                      install -m 0666 /dev/null "$tmp/out/worldwritable"

                      # PRODUCTION'S OWN LINES, not copies of them.
                      eval "$(sed -n "''${strip_at}p" "$clean")"
                      eval "$(sed -n "''${mode_at}p" "$clean")"

                      if find "$tmp/out" -type l | grep -q .; then
                        echo "pages-pull-strips-symlinks: a symlink survived the strip:" >&2
                        find "$tmp/out" -type l >&2
                        exit 1
                      fi
                      if find "$tmp/out" ! -type f ! -type d | grep -q .; then
                        echo "pages-pull-strips-symlinks: a non-file non-directory entry survived the strip:" >&2
                        find "$tmp/out" ! -type f ! -type d >&2
                        exit 1
                      fi
                      if find "$tmp/out" -perm /6000 | grep -q .; then
                        echo "pages-pull-strips-symlinks: a setuid/setgid bit survived the chmod:" >&2
                        find "$tmp/out" -perm /6000 >&2
                        exit 1
                      fi
                      if find "$tmp/out" -perm /022 | grep -q .; then
                        echo "pages-pull-strips-symlinks: a group/other-writable entry survived the chmod:" >&2
                        find "$tmp/out" -perm /022 >&2
                        exit 1
                      fi
                      if [ ! -f "$tmp/out/index.html" ]; then
                        echo "pages-pull-strips-symlinks: the strip removed real content, not just symlinks" >&2
                        exit 1
                      fi

                      touch $out
                    '';
              };
          };

      devShells = nixpkgs.lib.genAttrs devSystems (
        devSystem:
        let
          pkgs = nixpkgs.legacyPackages.${devSystem};
        in
        {
          default = pkgs.mkShell {
            buildInputs = with pkgs; [
              nixd
              # nixfmt, not nixpkgs-fmt: every .nix file in this repo is formatted
              # with it and the two disagree on multi-argument lambdas, so the wrong
              # one here reformats the whole tree on first use.
              nixfmt-rfc-style
              statix
              sops
              age
              ssh-to-age
              nixos-anywhere
              # The deploy fallback. nixos-rebuild ships with NixOS, so it is NOT on
              # a non-NixOS workstation unless it is here — and the fallback is
              # worthless if it cannot be run on the machine you deploy from.
              nixos-rebuild
              opentofu
              deploy-rs.packages.${devSystem}.default
              # deploy-rs runs `ssh` from PATH with the node's sshOpts on every
              # call, the rollback confirmation included, so this is the only
              # place to tell that one call apart: it removes the canary file.
              # ControlPath=none comes first, and ssh keeps the first value, so
              # it opens a fresh connection instead of reusing the shared one.
              (pkgs.writeShellScriptBin "ssh" ''
                case "$*" in
                  *deploy-rs-canary-*) exec ${pkgs.openssh}/bin/ssh -o ControlPath=none "$@" ;;
                esac
                exec ${pkgs.openssh}/bin/ssh "$@"
              '')
              # The worlds' modpacks are packwiz packs; see packs/mrpack.nix.
              packwiz
              # admin/'s tests start a throwaway Postgres (admin/db_test.go).
              postgresql_18
              # The hook runner. `pre-commit install` once per clone, after which
              # .pre-commit-config.yaml is enforced on every commit; the same file
              # is what CI runs, so the two cannot drift.
              pre-commit
              gitleaks
              markdownlint-cli2
              # The handbook in docs/. mdbook-mermaid is the preprocessor that
              # turns a ```mermaid fence into a rendered diagram; without it
              # the fence ships as a code block. See docs/book.toml.
              mdbook
              mdbook-mermaid
            ];
          };

          # What CI enters. Deliberately NOT the full dev shell: that one pulls
          # nixos-anywhere, nixos-rebuild, opentofu and deploy-rs, none of which a
          # formatting check needs, and all of which CI would download every run.
          ci = pkgs.mkShell {
            MC_JAVA_21 = "${pkgs.jdk21_headless}/bin/java";
            MC_JAVA_25 = "${pkgs.jdk25_headless}/bin/java";
            buildInputs = with pkgs; [
              pre-commit
              nixfmt-rfc-style
              statix
              opentofu # tofu fmt
              git
              gitleaks
              markdownlint-cli2
              packwiz # the packwiz-refresh hook
              python3 # the mod-lists hook (packs/mod-list.py)
              jq # packs/modrinth.sh
              unzip # packs/modrinth.sh
              actionlint
              shellcheck # actionlint's run-block checks, and the shellcheck hook
              jdk21_headless
              jdk25_headless
              mdbook
              mdbook-mermaid
            ];
          };

          # What .forgejo/workflows/renovate.yml enters, and separate from `ci`
          # for the same reason `ci` is separate from `default`: Renovate is a
          # node runtime and a large closure, and ci runs on every push and
          # every pull request. An entry in `ci` would make all of them download
          # it for a job that never calls it.
          #
          # Pinned through this flake rather than run from the registry, so the
          # thing that proposes updates is itself a line in flake.lock —
          # lockFileMaintenance bumps Renovate exactly like everything else.
          renovate = pkgs.mkShell {
            buildInputs = with pkgs; [
              renovate
              # Renovate shells out for lock maintenance rather than editing
              # flake.lock itself, and its git work happens through the git on
              # PATH. Both are in the job's image already; naming them here is
              # what makes `nix develop .#renovate` work off a workstation too.
              nix
              git
              # Same reason as `nix`, for a different manager. RENOVATE_BINARY_SOURCE
              # is `global`, so Renovate never installs a toolchain of its own — it
              # spawns whatever is on PATH. With no pnpm there, every npm-manager
              # repo the bot discovers dies on
              #
              #   spawn pnpm ENOENT  (unhandledRejection, exit 1)
              #
              # and — because the crash happens in the lockfile step, after the
              # branch is pushed — it opens the pull request anyway, with the
              # lockfile untouched and an `artifactErrors` comment on it. hutao/vps
              # has no package.json and was never affected; skavex/skavex is.
              #
              # A pinned major, and the same one as the unit's PATH: see the pnpm
              # comment in modules/renovate.nix for why 11 and why pinned.
              pnpm_11
            ];
          };
        }
      );

      packages.${system} = {
        default = vps.config.system.build.toplevel;

      }
      # ── The worlds' modpacks ─────────────────────────────────────────────────
      #   nix build .#mc1-mrpack   (mc2- to mc5-mrpack)
      #
      # The .mrpack each world's container installs and pages.yml publishes for
      # the players: one build, both consumers. See packs/mrpack.nix.
      // nixpkgs.lib.mapAttrs' (k: v: nixpkgs.lib.nameValuePair "${k}-mrpack" v) mrpacks
      // nixpkgs.lib.mapAttrs' (k: v: nixpkgs.lib.nameValuePair "${k}-server-mods" v.serverMods) mrpacks
      # The same packs with packs/options laid over them, for players who want
      # those settings to start from:  nix build .#mc1-mrpack-with-options
      # Built by .github/workflows/option-packs.yml, published by pages.yml.
      // nixpkgs.lib.mapAttrs' (
        k: v: nixpkgs.lib.nameValuePair "${k}-mrpack-with-options" v.withOptions
      ) mrpacks;

      apps.${system} = {
        # ── The handbook, served locally ───────────────────────────────────────
        #   nix run .#docs
        #
        # Two commands rather than one, and the first is the one that is easy
        # to forget: `mdbook-mermaid install` writes mermaid.min.js and
        # mermaid-init.js next to docs/book.toml, which references them in
        # `additional-js`. Those files are gitignored — 2.6 MB of vendored
        # minified JS whose version is already pinned by this flake.lock — so a
        # fresh clone does not have them and `mdbook build` fails outright on
        # the missing paths.
        #
        # Wrapping it is worth the lines because the failure is confusing in
        # exactly the wrong way: the error names a file nobody wrote, in a
        # directory that looks complete.
        docs = {
          type = "app";
          program = nixpkgs.lib.getExe (
            pkgs.writeShellApplication {
              name = "serve-docs";
              runtimeInputs = with pkgs; [
                mdbook
                mdbook-mermaid
              ];
              text = ''
                cd "''${MDBOOK_ROOT:-.}"
                mdbook-mermaid install docs
                exec mdbook serve docs "$@"
              '';
            }
          );
        };

        # ── Initial install, in one command ────────────────────────────────────
        #   nix run .#install -- root@<ip>
        #
        # This exists because the one genuinely manual step in a NixOS install is
        # unavoidable and easy to forget: the target must hold a decryption key
        # BEFORE its first activation, or sops-install-secrets fails and the
        # machine boots with no credentials — including its own root and user
        # passwords. You cannot bootstrap a secret from nothing.
        #
        # What it does that a bare nixos-anywhere invocation does not:
        #   * checks the age key actually decrypts secrets.yaml first, so the
        #     failure happens here rather than three minutes into an install
        #   * stages it into an extra-files tree at 0600, in a temp dir that is
        #     cleaned up, instead of a hand-made directory that lingers
        #   * selects vps-hetzner, not vps — the wrong one targets /dev/vda and
        #     fails at disko on a Hetzner machine
        install = {
          type = "app";
          program = nixpkgs.lib.getExe (
            pkgs.writeShellApplication {
              name = "install-vps";
              runtimeInputs = with pkgs; [
                nixos-anywhere
                sops
                coreutils
              ];
              text = ''
                target=''${1:-}
                if [ -z "$target" ]; then
                  echo "usage: nix run .#install -- root@<host>" >&2
                  exit 64
                fi

                key="''${SOPS_AGE_KEY_FILE:-$HOME/.sops-nix/key.txt}"
                if [ ! -f "$key" ]; then
                  echo "no age key at $key (set SOPS_AGE_KEY_FILE)" >&2
                  exit 1
                fi

                # Fail here, not mid-install, if this key cannot read the secrets.
                if ! SOPS_AGE_KEY_FILE="$key" sops -d --extract '["email"]["postmaster"]' \
                     secrets.yaml >/dev/null 2>&1; then
                  echo "$key does not decrypt secrets.yaml — the installed host would have no credentials" >&2
                  exit 1
                fi
                echo "age key verified against secrets.yaml"

                stage=$(mktemp -d)
                trap 'rm -rf "$stage"' EXIT
                install -d -m 0755 "$stage/var/lib/sops-nix"
                install -m 0600 "$key" "$stage/var/lib/sops-nix/key.txt"

                exec nixos-anywhere \
                  --flake ".#vps-hetzner" \
                  --target-host "$target" \
                  --extra-files "$stage" \
                  "''${@:2}"
              '';
            }
          );
        };

        default = {
          type = "app";
          program = nixpkgs.lib.getExe (
            pkgs.writeShellApplication {
              name = "run-vm";
              runtimeInputs = with pkgs; [ coreutils ];
              text = ''
                SOPS_KEY_DIR=$(mktemp -d)
                trap 'rm -rf "$SOPS_KEY_DIR"' EXIT
                install -m 0600 "$HOME/.sops-nix/key.txt" "$SOPS_KEY_DIR/key.txt"
                export SOPS_KEY_DIR
                exec ${vps.config.system.build.vmWithDisko}/bin/disko-vm "$@"
              '';
            }
          );
        };
      };
    };
}
