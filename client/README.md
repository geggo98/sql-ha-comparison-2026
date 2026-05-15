# pg-ha-client

CLI fuer alle drei Demo-Stacks. Schreiben, lesen, Failover messen,
synchronous-Replication beobachten, Galera-Brute-Force-Aborts triggern.

> Begriffsdefinitionen (libpq, DSN, `target_session_attrs`, RW/RO, Pool, WAL/LSN,
> BFA, TOI, wsrep, garbd …) →
> [REPORT_HA_2026.md §Kernbegriffe](../REPORT_HA_2026.md#kernbegriffe--glossar).
> Retry-Pattern-Details (Exponential Backoff + Jitter, ProxySQL-Retry-Falle) →
> [REPORT §VI/Retry-Patterns](../REPORT_HA_2026.md#retry-patterns-für-galera-deadlocks).

## Architektur

```mermaid
graph LR
    subgraph cli["pg-ha-client (uv-managed, click)"]
        direction TB
        w["app write — INSERT-Loop, RPS + p95-Latenz"]
        r["app read — SELECT-Loop, zeigt Backend-Node"]
        f["app failover-test — misst Recovery-Zeit"]
        s["app sync-probe — synchronous_commit-Levels"]
        gw["app galera-write / galera-read"]
        gf["app galera-failover-test"]
        gb["app galera-bfa — Brute-Force-Abort + Retry-Histogram"]
    end
    cli -->|"postgresql:// :55400 / :55401"| patroni["Patroni-Demo<br/>(HAProxy als LB)"]
    cli -->|"postgresql:// :6432 app_rw / app_ro"| pgaf["pg_auto_failover-Demo<br/>(pgcat als LB)"]
    cli -->|"mysql:// :33060 / :33070"| galera["Galera-Demo<br/>(HAProxy + clustercheck)"]
```

PG-Kommandos sprechen `src/pg_ha_client/connect.py` (libpq, `connect_timeout`,
`prepare_threshold=None` für pgcat-Kompat). Galera-Kommandos sprechen
`src/pg_ha_client/galera.py` (PyMySQL, Errno-1213/1205-Retry mit exponentiellem
Backoff + Jitter — Pattern wie im Report dokumentiert).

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
uv run app write               --help   # Postgres INSERT-Loop
uv run app read                --help   # Postgres SELECT-Loop
uv run app failover-test       --help   # Downtime-Messung (PG)
uv run app sync-probe          --help   # synchronous_commit-Levels (PG)
uv run app galera-write        --help   # Galera INSERT-Loop, Retry auf 1213/1205
uv run app galera-read         --help   # Galera SELECT-Loop, opt. wsrep_sync_wait
uv run app galera-failover-test --help  # Downtime-Messung (Galera)
uv run app galera-bfa          --help   # Brute-Force-Abort + Retry-Histogram
```

Die `--dsn` Option respektiert `PG_HA_DSN` (PG-Kommandos) bzw. `PG_HA_GALERA_DSN` (Galera-Kommandos).

## Typische DSNs

Begriffe (DSN, `target_session_attrs`, RW/RO, Multi-Host …) →
[REPORT §Kernbegriffe](../REPORT_HA_2026.md#kernbegriffe--glossar) und
[REPORT §Multi-Host JDBC-URLs vs Proxy](../REPORT_HA_2026.md#multi-host-jdbc-urls-vs-proxy).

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

### Galera-Demo (HAProxy + clustercheck)

HAProxy markiert via clustercheck nur den `wsrep_local_state=SYNCED`-Node als
Writer (Single-Writer-Pattern); Reader-Pool ist round-robin auf alle SYNCED-Nodes.

```bash
# Writes (Writer-Frontend, HAProxy filtert via clustercheck-Probe)
uv run app galera-write --dsn "mysql://app:app@localhost:33060/appdb"

# Reads (Reader-Frontend)
uv run app galera-read  --dsn "mysql://app:app@localhost:33070/appdb"

# Reads mit Read-Causality (verhindert Stale Reads, kostet Latenz)
uv run app galera-read  --wsrep-sync-wait --dsn "mysql://app:app@localhost:33070/appdb"

# Direkter Node-Zugriff (für Scenario L / BFA bewusst HAProxy umgehen)
uv run app galera-write --dsn "mysql://app:app@localhost:33061/appdb"   # node1
uv run app galera-write --dsn "mysql://app:app@localhost:33062/appdb"   # node2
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

## Beispiel: Brute-Force-Abort messen (Galera)

```bash
# Galera-Stack hochfahren
cd ../galera && docker compose up -d --build && ./scripts/status.sh

# Hot-Row-Workload auf zwei Nodes parallel
uv run app galera-bfa --duration 30 --workers 8
```

Erwartung: Output zeigt pro Worker `successes / retries (1213) / retries (1205) /
errors`, plus Retry-Histogramm und Throughput nach Retry-Loop. Hintergrund →
[REPORT §IV/BFAs](../REPORT_HA_2026.md#brute-force-aborts-bfas) und
[REPORT §VI/Retry-Patterns](../REPORT_HA_2026.md#retry-patterns-für-galera-deadlocks).
