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

  # Formatter / Linter, die per pre-commit gegen die Tracked-Files laufen.
  # Erzeugt .pre-commit-config.yaml (gitignored) beim Betreten der Shell.
  git-hooks.hooks = {
    # Nix (devenv.nix selbst)
    nixpkgs-fmt.enable = true;

    # Python (client/)
    ruff.enable = true;
    ruff-format.enable = true;

    # Markdown - Tabellen-Spalten ausrichten (laesst Fliesstext via prose-wrap=preserve in Ruhe).
    # markdownlint deckt Tabellen-Formatierung nicht ab; Prettier ist hier das Standardwerkzeug.
    prettier = {
      enable = true;
      settings = {
        prose-wrap = "preserve";
        print-width = 120;
      };
      types_or = [ "markdown" ];
    };

    # Markdown
    markdownlint = {
      enable = true;
      settings.configuration = {
        # Lange Tabellenzeilen / Code-Beispiele tolerieren.
        MD013 = false;
        # Mehrfach gleicher Heading (z. B. "Kubernetes Operators" in
        # mehreren Stack-Abschnitten des Reports).
        MD024 = false;
        # Blank-Lines um Fenced Code Blocks - im laufenden Fliesstext
        # bewusst kompakt gehalten.
        MD031 = false;
        # Blank-Lines um Listen - dito.
        MD032 = false;
        # HTML in Markdown erlauben (<br>, <kbd>, ...).
        MD033 = false;
        # Bold als Pseudo-Heading (Report nutzt "**Setup:**" als Label).
        MD036 = false;
        # Fenced Code ohne Sprachangabe (gemischte Pseudo-Code-Blocks).
        MD040 = false;
        # Erste Zeile muss kein H1 sein (Nicht-Standard-Layout in Sub-READMEs).
        MD041 = false;
        # Kompakte Tabellen-Trenner (|---|---|) sind bewusst gewaehlt.
        MD060 = false;
      };
    };

    # YAML (devenv.yaml, docker-compose.yml, Patroni-Config, ...)
    yamllint = {
      enable = true;
      settings.configuration = ''
        extends: relaxed
        rules:
          line-length: disable
          document-start: disable
          truthy: disable
          comments-indentation: disable
          indentation:
            spaces: consistent
            indent-sequences: consistent
      '';
    };

    # Dockerfile
    hadolint = {
      enable = true;
      # DL3008 (apt-get install: pin Versions) verlangen wir hier nicht; ein Demo-Image
      # soll regulaere Security-Updates aus dem Distri-Repository ziehen koennen.
      args = [ "--ignore" "DL3008" ];
    };

    # Shell-Skripte (entrypoint.sh, scripts/*.sh)
    shellcheck.enable = true;
    shfmt.enable = true;
  };
}
