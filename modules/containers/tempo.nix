# Tempo: services.tempo. OTLP on 0.0.0.0:4317/4318 for the bot (kept private by
# the firewall), queries on 127.0.0.1:3200 for grafana.
{
  services.tempo = {
    enable = true;
    settings = {
      server = {
        http_listen_address = "127.0.0.1";
        http_listen_port = 3200;
      };
      query_frontend.metrics.max_duration = "168h";
      distributor.receivers.otlp.protocols = {
        grpc.endpoint = "0.0.0.0:4317";
        http.endpoint = "0.0.0.0:4318";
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
