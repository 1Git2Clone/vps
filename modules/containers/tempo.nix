# Tempo: services.tempo. OTLP on 127.0.0.1:4317/4318 for the bot, queries on
# 127.0.0.1:3200 for grafana.
{ config, ... }:
{
  users.users.tempo = {
    isSystemUser = true;
    uid = config.infra.serviceId.tempo;
    group = "tempo";
  };
  systemd.services.tempo.serviceConfig = {
    # DynamicUser stays on for its sandbox; it picks up the static user by name.
    User = "tempo";
    Group = "tempo";
  };

  services.tempo = {
    enable = true;
    settings = {
      server = {
        http_listen_address = "127.0.0.1";
        http_listen_port = 3200;
        grpc_listen_address = "127.0.0.1";
      };
      query_frontend.metrics.max_duration = "168h";
      distributor.receivers.otlp.protocols = {
        grpc.endpoint = "127.0.0.1:4317";
        http.endpoint = "127.0.0.1:4318";
      };
      live_store = {
        shutdown_marker_dir = "/var/lib/tempo/live-store/shutdown-marker";
        wal.path = "/var/lib/tempo/live-store/traces";
      };
      storage.trace = {
        backend = "local";
        local.path = "/var/lib/tempo/blocks";
        wal.path = "/var/lib/tempo/wal";
      };
    };
  };
}
