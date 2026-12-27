# SearXNG, tailnet-only behind caddy's sign-in gate (no accounts of its own,
# so the limiter and its valkey are off).
{ config, ... }:

{
  sops.templates."searxng.env".content = ''
    SEARXNG_SECRET=${config.sops.placeholder.searxng_secret_key}
  '';

  services.searx = {
    enable = true;
    environmentFile = config.sops.templates."searxng.env".path;
    settings = {
      use_default_settings = true;
      general = {
        instance_name = "hu-tao search";
        donation_url = false;
        contact_url = false;
      };
      search = {
        autocomplete = "duckduckgo";
        formats = [ "html" ];
      };
      server = {
        bind_address = "127.0.0.1";
        port = config.infra.loopbackPorts.searxng;
        base_url = "https://search.${config.infra.domain}/";
        limiter = false;
        image_proxy = true;
      };
    };
  };
}
