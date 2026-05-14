# pg-ha-client

CLI fuer beide Demo-Stacks. Schreiben, lesen, Failover messen, synchronous-Replication
beobachten.

## Architektur

```mermaid
graph LR
    subgraph cli["pg-ha-client (uv-managed, click)"]
        direction TB
        w["app write — INSERT-Loop, RPS + p95-Latenz"]
        r["app read — SELECT-Loop, zeigt Backend-Node"]
        f["app failover-test — misst Recovery-Zeit"]
        s["app sync-probe — synchronous_commit-Levels"]
    end
    cli -->|"DSN → :55400 / :55401"| patroni["Patroni-Demo<br/>(HAProxy als LB)"]
    cli -->|"DSN → :6432 app_rw / app_ro"| pgaf["pg_auto_failover-Demo<br/>(pgcat als LB)"]
```

Alle vier Subkommandos sprechen denselben `connect`-Helfer
(`src/pg_ha_client/connect.py`) an: libpq-DSN, `connect_timeout`-Default,
automatischer Reconnect, `prepare_threshold=None` (siehe [Glossar](#glossar)).

## Setup

Voraussetzung ist [devenv](https://devenv.sh/getting-started/) — es stellt
`uv`, `python3`, `psql`, `jq` und `watch` bereit.

```bash
# im Repo-Wurzelverzeichnis pg-ha/
devenv shell
cd client
uv sync             # legt .venv an und installiert psycopg, click, rich
```

## Subkommandos

```bash
uv run app --help
uv run app write   --help
uv run app read    --help
uv run app failover-test --help
uv run app sync-probe    --help
```

Die `--dsn` Option respektiert die Umgebungsvariable `PG_HA_DSN`.

## Typische DSNs

Begriffe (DSN, `target_session_attrs`, RW/RO, Multi-Host …) sind im
[Glossar](#glossar) am Ende erklaert.

### Patroni-Demo (HAProxy als LB)

```bash
# Writes (RW-Frontend, HAProxy filtert via /primary REST-Check)
export PG_HA_DSN="postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"

# Reads (RO-Frontend, /replica REST-Check)
uv run app read --dsn "postgresql://app:app@localhost:55401/appdb?target_session_attrs=any"
```

Alternativ kann libpq selbst Failover machen (kein HAProxy noetig):

```bash
uv run app write --dsn "postgresql://app:app@localhost:54321,localhost:54322,localhost:54323/appdb?target_session_attrs=read-write&connect_timeout=2"
```

### pg_auto_failover-Demo (pgcat als LB)

pgcat unterscheidet RW/RO ueber den Datenbanknamen im DSN (`app_rw` / `app_ro`),
nicht ueber den Port — beide Pools hoeren auf `6432`.

```bash
# Writes (RW-Pool)
uv run app write --dsn "postgresql://app:app@localhost:6432/app_rw"

# Reads (RO-Pool)
uv run app read --dsn "postgresql://app:app@localhost:6432/app_ro"

# Direct libpq multi-host failover (ohne pgcat)
uv run app write --dsn "postgresql://app:app@localhost:55431,localhost:55432/appdb?target_session_attrs=read-write&connect_timeout=2"
```

## Beispiel: Failover messen

Terminal 1:

```bash
uv run app failover-test --duration 180 \
  --dsn "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"
```

Terminal 2 (Demo-Verzeichnis):

```bash
./scripts/kill-primary.sh   # tut auf den aktuellen Leader-Container ein docker kill
```

Erwartete Ausgabe in Terminal 1: `Failure ... Recovered nach 8.4s -> jetzt 172.20.0.X:5432`.

## Glossar

| Begriff | Bedeutung |
|---|---|
| **libpq** | Offizielle PostgreSQL-C-Client-Bibliothek. `psycopg` (der Treiber dieser CLI) baut darauf auf, daher gelten alle libpq-Verbindungsoptionen. |
| **DSN** | *Data Source Name* — der Verbindungsstring, z. B. `postgresql://app:app@host:5432/db?param=wert`. |
| **Multi-Host-DSN** | Mehrere `host:port`-Paare im DSN (`host=h1,h2,h3`). libpq probiert sie der Reihe nach durch — damit kann der Client ohne LB selbst ein Failover finden. |
| **`target_session_attrs`** | libpq-Parameter, der filtert, *welcher* der Multi-Hosts genommen wird: `read-write` = nur ein Knoten, der schreiben kann (Primary), `any` = beliebiger erreichbarer Knoten, `read-only` = bevorzugt Replica. |
| **RW- / RO-Endpoint** | Read-Write- bzw. Read-Only-Zugang. Writes muessen auf den Primary, Reads duerfen auch auf eine Replica. In der Patroni-Demo sind das zwei HAProxy-Ports, in der pg_auto_failover-Demo zwei pgcat-Pools. |
| **LB** | Load Balancer. Hier: HAProxy (Patroni-Demo) bzw. pgcat (pg_auto_failover-Demo). Verteilt Verbindungen und kennt die Rolle der Backends. |
| **REST-Check / httpchk** | HAProxy fragt Patronis REST-API (`GET /primary` bzw. `/replica`) ab, um zu entscheiden, welches Backend gerade Primary/Replica ist. |
| **Pool** | pgcat-Begriff: eine benannte Server-Gruppe. Aus Client-Sicht ist der Pool-Name der „Datenbankname" im DSN (`app_rw`, `app_ro`). |
| **Prepared Statement** | Server-seitig vorbereitete Query. Diese CLI deaktiviert sie (`prepare_threshold=None`), weil pgcats Transaction-Pooling Server-Verbindungen zwischen Client-Transaktionen multiplext und vorbereitete Statements dann „verschwinden". |
| **WAL / LSN** | *Write-Ahead Log* — die Änderungs-Sequenz von PostgreSQL. Die *Log Sequence Number* ist die Position darin; `failover-test` und `sync-probe` zeigen darauf basierende Lag-Werte. |
