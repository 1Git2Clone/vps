# ==============================================================================
# Services
# ==============================================================================
{ config, lib, ... }:

{
  # ==============================================================================
  # The tailnet auth key, assembled rather than stored
  # ==============================================================================
  # sops holds the OAuth client secret and nothing else; the two query
  # parameters live HERE, in the clear, on purpose. They are not sensitive and
  # one of them is load-bearing in a way that is invisible when it is wrong:
  #
  #   ephemeral=false     MANDATORY. An OAuth-minted key defaults to
  #                       EPHEMERAL=TRUE, and an ephemeral node is REMOVED FROM
  #                       THE TAILNET when it goes offline. Left at the default,
  #                       this VPS would delete itself from the tailnet on every
  #                       reboot and come back as a new node — new tailnet
  #                       address, so the dozzle/grafana/syncthing A records and
  #                       the `vps` host in the policy file would both point at
  #                       nothing. Buried inside the encrypted blob, that is a
  #                       one-character mistake nobody can review.
  #
  #   preauthorized=true  Only matters if device approval is ever turned on for
  #                       the tailnet. Harmless now, and the difference between
  #                       an unattended rebuild and one that hangs waiting for a
  #                       human to click approve.
  #
  # The file is read by tailscaled-autoconnect, which passes it to
  # `tailscale up --auth-key`.
  sops.templates."tailscale-authkey".content =
    "${config.sops.placeholder.tailscale_oauth_client_secret}?ephemeral=false&preauthorized=true";

  # Lets a socket bind an address the box does not hold yet. sshd binds the
  # tailnet address and endlessh-go the public one, and at boot either can start
  # before tailscaled or the uplink brings its address up; without this the
  # bind fails and the unit with it, long after deploy-rs's rollback window.
  boot.kernel.sysctl."net.ipv4.ip_nonlocal_bind" = 1;

  services = {
    openssh = {
      enable = true;
      # 2222, not 22: forgejo publishes the host's port 22 so that git clone
      # URLs need no port — ssh reads no SRV record, so anything else has to be
      # spelled out in every remote. This is THE administrative way in:
      # Tailscale SSH is off (see below), and deploys, the runner's jump hop
      # and interactive logins all come here.
      #
      # ON THE TAILNET ADDRESS ONLY. The public address has no sshd at all:
      # endlessh-go (modules/tarpit.nix) holds 2222 there instead, so off the
      # tailnet this port trickles an endless banner, and nothing filters
      # either side, each address just has one listener. No IPv6 either; a
      # client trying the tailnet v6 address first is refused and falls back.
      # Locked out of the tailnet means the Hetzner console, where root and
      # hutao have passwords (modules/users.nix).
      ports = [ 2222 ];
      listenAddresses = [ { addr = config.infra.tailnetIPv4; } ];
      settings = {
        PermitRootLogin = "no";
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PubkeyAuthentication = true;
        X11Forwarding = false;
        UsePAM = true;
      };
    };
    tailscale = {
      enable = true;
      authKeyFile = config.sops.templates."tailscale-authkey".path;
      # TAILSCALE SSH IS OFF. With it on, tailscaled owns port 22 on the
      # tailnet address, and since split DNS sends git.<domain> to that address
      # on tailnet devices, `git@git.<domain>` landed on Tailscale SSH instead
      # of forgejo. sshd on 2222 does the job it did, with an ordinary key.
      #
      # extraSetFlags, not merely dropping --ssh from extraUpFlags: `up` only
      # runs on a fresh join (see below), while `tailscale set` runs on every
      # start, so this is what actually turns it off on the running node.
      extraSetFlags = [ "--ssh=false" ];
      extraUpFlags = [
        # MANDATORY WITH AN OAUTH CLIENT SECRET. Tailscale refuses to register a
        # device this way untagged — "you must pass in one or more of those tags
        # to the --advertise-tags flag" — so this is not a hardening option that
        # could be dropped, it is half of the credential.
        #
        # It also closes a gap that tagging by hand left open. tag:vps is what
        # the policy file in tofu/ narrows against, and a VPS rebuilt without it
        # rejoins as an ordinary user-owned device — which `autogroup:self:*`
        # covers on EVERY port. That would be a silent return to the flat
        # tailnet, visible only at the next `tofu plan`, and `deploy .#vps` does
        # not run tofu. Joining tagged makes the narrowing survive a rebuild.
        #
        # SAFE ON A RUNNING NODE. tailscaled-autoconnect only runs `tailscale
        # up` when the backend state is NeedsLogin, NeedsMachineAuth or Stopped;
        # on a node that is already Running it exits without touching anything.
        # So this takes effect on a fresh join and changes nothing today.
        "--advertise-tags=tag:vps"
      ];
    };
    fail2ban = {
      enable = true;

      bantime = "1h";
      maxretry = 5;
      ignoreIP = [
        "127.0.0.1/8"
        "::1"
        "100.64.0.0/10" # tailscale CGNAT

        # Every docker network on this host (the default pool and botSubnet).
        # A banned bridge address cut off every container at once on
        # 2026-09-05, when a jail banned 172.18.0.1. And a banned bridge address is never the attacker:
        # a connection that came through docker's userland proxy (see
        # modules/firewall.nix, PUBLISHED CONTAINER PORTS) shows the gateway as
        # its source. Structurally unbannable beats "the regex won't match it".
        "172.16.0.0/12"
      ];

      jails = {
        DEFAULT.settings.findtime = "10m";

        sshd = {
          enabled = true;
          settings = {
            port = 2222;
            backend = "systemd";
            maxretry = 3;
            findtime = "15m";
            bantime = "2h";
          };
        };
        # NO forgejo-ssh JAIL since 2026-12-27. Port 22 is Forgejo's built-in
        # server now (modules/containers/forgejo.nix): public keys only, so
        # there is no password to guess, and an ML-KEM-only key exchange that
        # nearly every scanner fails before authenticating. The old jail's
        # patterns were OpenSSH log lines, which no longer exist.
      };
    };
  };
  virtualisation.docker.enable = true;
}
