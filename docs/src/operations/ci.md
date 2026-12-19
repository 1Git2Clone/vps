# CI

Every workflow runs on the GitHub mirror,
[1Git2Clone/vps](https://github.com/1Git2Clone/vps). The Forgejo runner was
retired on 2026-12-19, and **every workflow is disabled for this repo on
Forgejo** (Actions → each workflow → Disable): with no `.forgejo/workflows`,
Forgejo falls back to `.github/workflows`, and with no runner those jobs would
wait in its queue forever. Disabling goes by file name, so a new workflow file
needs disabling there too, or Actions turned off under Settings → Units.

| File                                 | Jobs                                                           |
| ------------------------------------ | -------------------------------------------------------------- |
| `.github/workflows/ci.yml`           | two: `lint` and `evaluate`                                     |
| `.github/workflows/option-packs.yml` | build, boot, then upload affected options packs                |
| `.github/workflows/pages.yml`        | one: `pages`, builds this book and the modpacks [^p]           |
| `.github/workflows/modrinth.yml`     | one: `publish`, uploads changed packs to Modrinth, `main` only |
| `.github/workflows/mods.yml`         | one: `outdated`, daily, red when a mod has a newer build [^m]  |

The **Option packs** workflow builds the affected `-with-options`
packs, then runs **Boot the built options packs** before uploading the
`option-packs` artifact. `packs/startup.sh` consumes the build step's output
paths; it does not build another set of packs. It installs each pack's Fabric
loader and server-side mods in a temporary directory,
then waits up to five minutes for Minecraft's `Done` line. It uses the same
Java major versions as the deployed images (21 for world 2, 25 for the others)
and stops the server as soon as startup succeeds. This catches mod interactions
that the dependency checker cannot. It runs the Fabric server directly rather
than starting the itzg container. It skips mc1's Dlaw Discord integration
because that mod waits for a real bot token and a Discord connection during initialization;
CI has no Discord credential. The rest of mc1's server mods still boot together.
The options packs contain the plain packs' mods plus client option overrides.
The server boot exercises those mods; it does not load or validate client settings.
The Option packs workflow runs on relevant pull requests, pushes to `main`,
and manual dispatches. Concurrency is scoped to the branch so a pull request
cannot cancel the main branch's pack build.

`packs/changed_worlds.py` selects the worlds from the Git diff:

| Changed paths | Worlds built, booted, and uploaded |
| --- | --- |
| `packs/mcN/**` | Only world N; changes to multiple worlds select their union |
| Shared files under `packs/**`, including all of `packs/options/**` | All four |
| `options/**`, `flake.nix`, `flake.lock`, `tests/mrpack-*.py`, either options-pack workflow | All four |
| Unrelated files | None; the workflow's path filters skip the run |
| Manual run, new branch, or unavailable base commit | All four |

Pushes compare the full before/after range, including every pushed commit.
Pull requests compare from the merge base, excluding changes made only on the
target branch. Renames count both the old and new paths, and deletions count
the removed path. A partial run's `option-packs` artifact contains **only its
selected worlds**; Pages still builds and publishes the complete set.

For a local comparison:

```sh
python3 -I packs/changed_worlds.py BASE HEAD
python3 -I packs/changed_worlds.py BASE HEAD --pull-request
```

## What a CI run does

Forgejo is the source of truth. Its push mirror carries every push, branches
included, to GitHub, where the workflows run.

```mermaid
flowchart LR
    change[Push to Forgejo] --> mirror[GitHub mirror]
    mirror --> github[GitHub CI]
    github --> verdict[Checks pass or report a failure]
```

The checks cover different failure classes:

| Check | What it catches |
| --- | --- |
| Pre-commit hooks | Formatting, lint, generated mod lists, pack dependency and resource-pack checks |
| Full-history gitleaks | Secrets accidentally committed in repository history |
| NixOS evaluation | Invalid options, missing module arguments, and evaluation errors |
| Explicit Nix checks | Deploy schema, runner firewall ordering, runner secret isolation, and safe artifact extraction |
| Minecraft startup (Option packs workflow) | Server-side Fabric or mod failures before the server reaches `Done` |

The NixOS systems are evaluated, not built or booted in CI. The Minecraft test
does boot a server process, but it uses the pinned server mod jars from the pack
build (apart from the Dlaw exclusion above) and a temporary flat world. It does
not exercise the itzg container's pack installation, the live server's
configuration and world data, or a client joining. Those boundaries are
deliberate: CI jobs have no container engine socket and must not be able to
launch privileged sibling containers.

## Run the Minecraft startup check locally

Build all four options packs and their matching server-mod outputs, then run
the same boot command as the Option packs workflow:

```sh
mkdir -p _pack-builds
for world in mc1 mc2 mc3 mc4 mc5; do
  nix build --out-link "_pack-builds/$world" ".#$world-mrpack-with-options"
  nix build --out-link "_pack-builds/$world-server-mods" ".#$world-mrpack-with-options.serverMods"
done
nix develop .#ci -c packs/startup.sh _pack-builds
```

`startup.sh BUILD_OUTPUT_DIRECTORY [WORLD ...]` expects the selected worlds'
pack files or symlinks, each paired with an `mc<N>-server-mods` directory or
symlink. Without world arguments it tests all four. For example,
`packs/startup.sh _pack-builds mc2` tests only world 2. Missing inputs fail
the check instead of triggering another build.

To run one world, first build its pack and the matching server-mod directory,
then pass both outputs to `packs/startup.py`. Its CLI is:

```text
python3 -I packs/startup.py [-h] pack server_mods
```

`pack` is the built `.mrpack`; `server_mods` is its matching Nix output
directory. `-h` or `--help` prints this usage. The script exits nonzero if
either input is invalid, Fabric installation fails, the server exits before
`Done`, or startup exceeds five minutes.

For example, run world 4:

```sh
nix develop .#ci
pack=$(nix build --no-link --print-out-paths .#mc4-mrpack-with-options)
mods=$(nix build --no-link --print-out-paths .#mc4-mrpack-with-options.serverMods)
python3 -I packs/startup.py "$pack" "$mods"
```

The first run needs network access for the pinned Modrinth jars, Fabric's
installer, and Minecraft's server files. On success, the log contains
`server reached Done`, prefixed by the input pack's filename. A failed startup exits
nonzero and includes the server log tail when it times out.

The output-reader and world-selection regression tests use small Python child
processes and temporary Git repositories. They need neither Java nor network
access. Pre-commit and CI run them; to run them directly:

```sh
python3 -I -m unittest discover -s packs -p 'test_*.py'
```

[^m]: See [Staying current](../minecraft/packs.md#staying-current).

[^p]: It only uploads an artifact. The VPS fetches the newest one built on
    `main`; see [Pages](pages.md#hutaovps-comes-from-github).

| Check    | What                                                                                                                                                                                                                                         |
| -------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| lint     | `pre-commit run --all-files`, then gitleaks across the full history                                                                                                                                                                          |
| evaluate | evaluates all three `nixosConfigurations`, then `nix flake check --no-build`, then builds `deploy-schema` and its guard, `runner-firewall-ordering`, `runner-has-no-secrets`, `pages-pull-strips-symlinks`                                   |

**The mirror is push-only.** Commit here and let it flow across; anything
edited on GitHub is overwritten by the next sync, and CI can lag a push until
Forgejo's mirror job runs (_Synchronize Now_ in the repo's mirror settings).

To try a workflow on a branch before merging, push the branch and dispatch it:
`gh workflow run pages.yml -R 1Git2Clone/vps --ref <branch>`. Pages builds but
does not go live from a branch, and Modrinth refuses to run off `main`.

## System evaluation and pack startup

CI evaluates the NixOS system configurations rather than building
their multi-gigabyte closures. This catches what actually breaks the configs —
a typo'd option, a missing module argument, an infinite recursion — without
asking a runner to realise a whole system closure. The Option packs workflow
build the modpacks and boot their Fabric servers, which exercises the real
server-side mods without building or starting the NixOS hosts.

`--no-build` is load-bearing. deploy-rs's `deploy-activate` check references
the system closure, so a plain `nix flake check` builds the whole system, and
since deploy-rs `follows` our nixpkgs its binary is a cache miss and is
compiled from source.

Five checks and one package are built rather than evaluated, and each for a reason:

| Check                        | Why it must build                                                                                                                                                                                                                                                                                       |
| ---------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `deploy-schema`              | validates `deploy.json` against deploy-rs's schema — the config is otherwise only exercised by a real deploy. `deploy-schema-rejects-bad-input` is its guard: feed the validator a node with no `hostname` and fail if that is accepted, so a validator that silently reads nothing cannot pass forever |
| `runner-firewall-ordering`   | greps the evaluated nftables ruleset for rule order. A check that is only evaluated never runs its builder, so its failure branch would be inert                                                                                                                                                        |
| `runner-has-no-secrets`      | same reason — it catches the runner growing a `sops-install-secrets` unit, which a copy-pasted module import would do                                                                                                                                                                                   |
| `pages-pull-strips-symlinks` | asserts the symlink strip and chmod sit between unzip and copy, then runs those exact lines against a hostile zip — evaluating it would never run the builder                                                                                                                                           |
| `mc<N>-pack`                 | every hard dependency in a world's modpack, on both sides. Run by the `lint` job's pre-commit hook rather than named here; it fetches the packs' jars (~300 MB for mc3) into a job container that starts empty                                                                                          |

`runner-firewall` — the real two-node VM test with real packets — is **not** in
CI. It needs `/dev/kvm`, which GitHub's hosted runners do not offer; qemu's
TCG software emulation was measured at roughly 5× slower just to boot two
minimal nodes. It stays hand-run on a machine with KVM:

```sh
nix build .#checks.x86_64-linux.runner-firewall -L
```

`minecraft-cap` is hand-run for the same reason. It boots the Minecraft
running-worlds cap and `minecraft-scaler` against three stand-in worlds:

```sh
nix build .#checks.x86_64-linux.minecraft-cap -L
```

## Known gaps

- Each job starts with an empty nix store; nothing is cached between runs.
- The artifact pull has no size cap (`--max-time` bounds time, not bytes).
