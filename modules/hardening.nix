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
{ lib, ... }:
{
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
