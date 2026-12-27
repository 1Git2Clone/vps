# Grafana: services.grafana on 127.0.0.1:3000, served by caddy at grafana.<domain>.
{ config, ... }:

{
  sops.secrets = {
    grafana_admin_user.owner = "grafana";
    grafana_admin_password.owner = "grafana";
    grafana_secret_key.owner = "grafana";
  };

  services.grafana = {
    enable = true;
    settings = {
      server = {
        http_addr = "127.0.0.1";
        http_port = 3000;
        domain = "grafana.${config.infra.domain}";
        root_url = "https://grafana.${config.infra.domain}/";
      };
      security = {
        admin_user = "$__file{${config.sops.secrets.grafana_admin_user.path}}";
        admin_password = "$__file{${config.sops.secrets.grafana_admin_password.path}}";
        secret_key = "$__file{${config.sops.secrets.grafana_secret_key.path}}";
      };
      users.allow_sign_up = false;
      "auth.anonymous".enabled = false;
    };

    provision = {
      enable = true;
      datasources.settings.datasources = [
        {
          name = "Tempo";
          type = "tempo";
          uid = "tempo";
          url = "http://127.0.0.1:3200";
          isDefault = true;
          jsonData.httpMethod = "GET";
        }
        {
          name = "Prometheus";
          type = "prometheus";
          uid = "prometheus";
          url = "http://127.0.0.1:9090";
        }
      ];
      dashboards.settings.providers = [
        {
          name = "IaC";
          folder = "Provisioned";
          allowUiUpdates = true;
          options.path = ./grafana-dashboards;
        }
      ];
    };
  };
}
