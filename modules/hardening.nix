# ==============================================================================
# The sandbox every native service starts from
# ==============================================================================
# Services leave Docker one at a time (docs/src/architecture/network.md,
# "Caddy runs on the host"), each to its own systemd unit under its own user.
# This is the serviceConfig they all start from, so the sandbox is written
# once and a unit that loosens it does so visibly, by overriding a key next to
# the reason.
#
# What it takes away: every capability, writes anywhere but the unit's own
# State/Cache/Runtime directories, /home, devices, kernel tunables and
# modules, other namespaces, setuid, W^X violations, and every syscall outside
# @system-service. What it leaves: IPv4, IPv6 and Unix sockets.
{ lib, pkgs, ... }:
{
  # ONE-TIME MOVE OFF DOCKER, for a service whose data was a named volume.
  # Use as `ExecStartPre = [ "+${copyDockerVolume { ... }}" ]` with
  # `StateDirectoryMode = "0700"`. Root, before every start; a no-op once
  # `marker` exists in the state directory. The deploy that adds the unit
  # removes the container, and switch-to-configuration stops removed units
  # before it starts new ones, so the copy reads closed files.
  #
  # NO MODES ARE PRESERVED. A volume's files were written by a container,
  # often as root and world-readable; under this unit's UMask (0077) every
  # copy comes out owner-only before the chown hands it over.
  #
  # Refuses to start with no marker in either place: some apps hand their
  # admin account to the first visitor of an empty instance.
  # ponytail: delete when Docker goes; until then it costs one stat.
  options.infra.copyDockerVolume = lib.mkOption {
    type = lib.types.functionTo lib.types.package;
    readOnly = true;
    description = "Script that copies a docker volume into a state directory once.";
    default =
      {
        volume,
        stateDir,
        marker,
        user,
      }:
      pkgs.writeShellScript "copy-docker-volume-${volume}" ''
        dst=/var/lib/${stateDir}
        src=/var/lib/docker/volumes/${volume}/_data
        [ -e "$dst/${marker}" ] && exit 0
        if [ ! -e "$src/${marker}" ]; then
          echo "no ${marker} in $dst or $src; refusing to start empty" >&2
          exit 1
        fi
        ${pkgs.coreutils}/bin/cp -R --preserve=timestamps "$src/." "$dst/"
        ${pkgs.coreutils}/bin/chown -R ${user}:${user} "$dst"
      '';
  };

  options.infra.hardening = lib.mkOption {
    type = lib.types.attrs;
    readOnly = true;
    description = "Baseline serviceConfig for every native service; merge with `//`.";
    default = {
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      ProtectProc = "invisible";
      ProcSubset = "pid";
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      RemoveIPC = true;
      UMask = "0077";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      SystemCallArchitectures = "native";
      SystemCallFilter = [
        "@system-service"
        "~@privileged"
        "~@resources"
      ];
    };
  };
}
