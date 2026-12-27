# serenity-discord-bot: an outbound Discord gateway client, no listener.
# Edges: postgres through pgbouncer, its redis cache, OTLP traces to tempo.
{ config, pkgs, ... }:

let
  # Bump: gh api repos/1Git2Clone/serenity-discord-bot/commits/main --jq .sha,
  # then fix both hashes from the build errors.
  rev = "ed491fa9871f47a75ed58dba73a16e25d5181c39";

  bot = pkgs.rustPlatform.buildRustPackage {
    pname = "serenity-discord-bot";
    version = builtins.substring 0 7 rev;
    src = pkgs.fetchgit {
      url = "https://github.com/1Git2Clone/serenity-discord-bot";
      inherit rev;
      hash = "sha256-EfTFvQ6wYhTfRWgTBj6L2u2DegZ9VLhN2CKpH3xz7Ew=";
    };
    cargoHash = "sha256-tTNkf3KgbWXHEvBndNUW83mIYQ2p09SDgYRoXbWZycA=";
    buildFeatures = [
      "ai-openrouter"
      "opentelemetry"
      "tokio_console"
    ];
    env = {
      SQLX_OFFLINE = "true";
      # tokio_console needs it; the repo's cargo config sets it, but env wins.
      RUSTFLAGS = "--cfg tokio_unstable";
    };
    doCheck = false;
  };

  # main.rs refuses to start without a dotenv file in its working directory.
  workDir = pkgs.writeTextDir ".env" "";
in
{
  sops.secrets = {
    serenity_bot_token.key = "serenity/bot_token";
    serenity_ai_api_key.key = "serenity/ai_api_key";
  };

  sops.templates."serenity-bot.env".content = ''
    BOT_TOKEN=${config.sops.placeholder.serenity_bot_token}
    AI_API_KEY=${config.sops.placeholder.serenity_ai_api_key}
    DATABASE_URL=postgres://serenity:${config.sops.placeholder.serenity_db_password}@127.0.0.1:6432/serenity_bot
  '';

  # A cache; the bot falls back to Discord without it.
  services.redis.servers.serenity = {
    enable = true;
    port = 0;
    save = [ ];
    appendOnly = false;
    settings = {
      maxmemory = "256mb";
      maxmemory-policy = "allkeys-lru";
    };
  };

  users.users.serenity-bot = {
    isSystemUser = true;
    uid = config.infra.serviceId.serenity-bot;
    group = "serenity-bot";
  };

  systemd.services.serenity-bot = {
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "redis-serenity.service"
      "pgbouncer.service"
    ];
    environment = {
      OTEL_EXPORTER_OTLP_ENDPOINT = "http://127.0.0.1:4317";
      OTEL_SERVICE_NAME = "serenity-discord-bot";
      REDIS_URL = "redis+unix://${config.services.redis.servers.serenity.unixSocket}";
      AI_MODEL = "deepseek/deepseek-v4-flash-0731";
      # deepseek spends ~450 reasoning tokens first; 150 gave empty replies.
      AI_MAX_TOKENS = "1000";
      RUST_LOG = "warn,serenity_discord_bot=warn,serenity=warn,poise=warn,tokio::task=off";
      TOKIO_CONSOLE_BIND = "127.0.0.1:6669";
    };
    serviceConfig = config.infra.hardening // {
      ExecStart = "${bot}/bin/serenity-discord-bot";
      EnvironmentFile = config.sops.templates."serenity-bot.env".path;
      WorkingDirectory = workDir;
      DynamicUser = true; # sandbox; the static user below supplies the fixed uid
      User = "serenity-bot";
      Group = "serenity-bot";
      SupplementaryGroups = [ "redis-serenity" ];
      Restart = "always";
      RestartSec = 5;
      MemoryMax = "2G";
    };
  };
}
