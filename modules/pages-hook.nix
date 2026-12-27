# ==============================================================================
# The pages webhook — turning a poll into an event
# ==============================================================================
# modules/pages-pull.nix used to be a five-minute timer and nothing else, and
# the comment there said a webhook "would make it instant again at the price of
# an HTTP receiver on the mail server, which is not a trade worth making for a
# static site". That was wrong, and wrong in a specific way worth recording:
# it assumed the receiver had to be PUBLIC.
#
# Forgejo's webhook delivery never leaves the box: this receiver listens on
# 127.0.0.1 (`infra.loopbackPorts.pages-hook`), a port only Forgejo's uid
# may open (`infra.loopbackClients`). No caddy site, no DNS name, no public
# rule.
#
# A HOST SERVICE again since 2026-12-27, when Forgejo left Docker. It had been
# a container for a security reason that still applies: Forgejo's
# ALLOWED_HOST_LIST matches HOSTS, NOT host:port, and a webhook can GET and
# show the response body in its delivery history. Allowing 127.0.0.1 would
# allow a webhook at every loopback service. So the list names `pages-hook`,
# which /etc/hosts maps to 127.0.0.1 (modules/containers/forgejo.nix), and the
# firewall's output chain lets Forgejo's uid open its own port and this one on
# loopback and nothing else. The stored hook URL is unchanged.

#
# ONE SYSTEM WEBHOOK, NOT ONE PER REPO. Forgejo's /admin/hooks fires for every
# repository on the instance, which is the only shape that preserves what
# pages-pull's discovery bought: adding a pages site is a workflow file in the
# repo that wants one, with nothing to configure here.
#
# THE RECEIVER PARSES NOTHING. Any successful Action Run pokes pages-pull, which
# is already idempotent (a stamp file per repo skips an unchanged artifact) and
# already cheap. Reading the payload would buy a slightly smaller number of
# no-op runs in exchange for coupling this module to Forgejo's ActionPayload
# schema.
#
# THE RECEIVER CANNOT START ANYTHING. Its entire capability is touching one file
# in its 0700 runtime directory; a systemd .path unit on the host watches that
# file and starts pages-pull as root. A network-facing process that can run
# `systemctl start` is root-adjacent, and the indirection costs six lines.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  port = config.infra.loopbackPorts.pages-hook;

  uid = config.infra.serviceId.pages-hook;

  # The unit's RuntimeDirectory. /run, so it is tmpfs: a trigger file cannot
  # survive a reboot, and nothing here is data that should.
  triggerDir = "/run/pages-hook";
  triggerFile = "${triggerDir}/trigger";

  # adnanh/webhook's hook definition. Two things about it are load-bearing:
  #
  # `getenv` rather than the secret itself, with `-template` below. This file is
  # a NIX STORE PATH and the store is world-readable, so a secret written here
  # would be readable by every user on the box. The value arrives at runtime
  # through an env file instead.
  #
  # BACKTICKS, NOT QUOTES, AROUND THE VARIABLE NAME, and this is not cosmetic.
  # `-template` expands the file as a Go template BEFORE parsing it as JSON, so
  # it sees the raw bytes — and builtins.toJSON escapes an inner `"` to `\"`,
  # which the template parser rejects outright:
  #
  #   couldn't load hooks from file! template: hooks:1: unexpected "\" in operand
  #
  # The hook then simply does not exist and every delivery 404s. Go templates
  # take backtick raw strings, which JSON passes through untouched. Found by
  # running it; nothing about the Nix or the JSON looks wrong.
  #
  # X-Hub-Signature-256 of the four signature headers Forgejo sends (also
  # X-Forgejo-Signature, X-Gitea-Signature and the sha1 X-Hub-Signature — see
  # 16.0.4's services/webhook/shared/payloader.go). It carries GitHub's
  # `sha256=` prefix and is the shape webhook's rule is documented against.
  # Measured: webhook accepts the bare-hex Gitea header too, so this is a
  # convention rather than a constraint.
  hooks = pkgs.writeText "pages-hook.json" (
    builtins.toJSON [
      {
        id = "pages-pull";
        execute-command = "${pkgs.coreutils}/bin/touch";
        pass-arguments-to-command = [
          {
            source = "string";
            name = triggerFile;
          }
        ];
        response-message = "queued";
        trigger-rule = {
          match = {
            type = "payload-hmac-sha256";
            secret = "{{ getenv `PAGES_HOOK_SECRET` }}";
            parameter = {
              source = "header";
              name = "X-Hub-Signature-256";
            };
          };
        };
      }
    ]
  );

in
{
  # sops-nix restarts the unit when, and only when, the rendered secret
  # changes, so a no-op deploy does not bounce the listener.
  sops.templates."pages-hook.env" = {
    content = ''
      PAGES_HOOK_SECRET=${config.sops.placeholder.forgejo_system_webhooks_pages_pull_secret}
    '';
    restartUnits = [ "pages-hook.service" ];
  };

  users.users.pages-hook = {
    isSystemUser = true;
    inherit uid;
    group = "pages-hook";
  };

  systemd.services.pages-hook = {
    description = "Receive Forgejo's push webhook and signal pages-pull";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = config.infra.hardening // {
      ExecStart = lib.escapeShellArgs [
        "${pkgs.webhook}/bin/webhook"
        "-hooks"
        "${hooks}"
        "-template"
        "-ip"
        "127.0.0.1"
        "-port"
        (toString port)
        # Without -verbose webhook logs its startup line and then NOTHING per
        # delivery, so a hook that stopped arriving looks like a week with no
        # pushes.
        "-verbose"
        "-nopanic"
      ];
      EnvironmentFile = config.sops.templates."pages-hook.env".path;
      User = "pages-hook";
      Group = "pages-hook";
      # 0700, its own: nothing else has any business writing a trigger that
      # starts a root unit.
      RuntimeDirectory = "pages-hook";
      RuntimeDirectoryMode = "0700";
      RuntimeDirectoryPreserve = true;
      Restart = "always";
      RestartSec = 5;
      MemoryMax = "128M";
    };
  };

  # The privileged half, and the reason the half above needs none. `.path` is a
  # core systemd primitive: it watches the file and starts the unit. Nothing
  # grants the container the ability to start anything.
  systemd.paths.pages-pull-trigger = {
    description = "Start pages-pull when the webhook receiver signals";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      # Modified, not Exists. PathExists re-fires for as long as the file is
      # there, which with a file that is never deleted is a hot loop;
      # PathModified fires on the touch and then waits for the next one.
      PathModified = triggerFile;
      Unit = "pages-pull.service";
    };
  };
}
