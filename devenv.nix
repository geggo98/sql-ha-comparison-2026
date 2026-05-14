{ pkgs, lib, config, inputs, ... }:

{
  env.PG_HA_ROOT = config.devenv.root;

  packages = with pkgs; [
    git
    uv
    python3
    postgresql_17
    jq
    watch
    bind
    gnused
    gawk
    coreutils
  ];

  enterShell = ''
    echo
    echo "PostgreSQL HA Demo-Workbench"
    echo "----------------------------"
    echo "  patroni/           Patroni + etcd-Quorum + HAProxy + Barman"
    echo "  pg_auto_failover/  pg_auto_failover + pgcat + Barman"
    echo "  client/            Python-CLI (uv run app --help)"
    echo
    echo "Voraussetzung: Docker Desktop (oder kompatibler Daemon) auf dem Host."
    echo "Start: cd <demo> && docker compose up -d --build"
    echo
  '';

  enterTest = ''
    uv --version
    psql --version
    docker version --format '{{.Client.Version}}' || echo "docker daemon nicht erreichbar"
  '';
}
