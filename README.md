# HA Demo-Workbench (PostgreSQL + MariaDB Galera)

Drei lauffähige Docker-Compose-Stacks zum direkten Vergleich, plus eine
gemeinsame Python-CLI zum Stress-Testen.

> Konzept, Empfehlungen, Jepsen-Befunde und Hintergrund-Glossar →
> [REPORT_HA_2026.md](./REPORT_HA_2026.md). Bei Widersprüchen zwischen Demo-READMEs
> und Report gilt der Report.

| Demo                                                | LB                               | DCS / Coordinator                  | Failover-Zeit (typ.)        | Komplexität |
| --------------------------------------------------- | -------------------------------- | ---------------------------------- | --------------------------- | ----------- |
| [`patroni/`](./patroni/README.md)                   | HAProxy (REST-API health-checks) | 3-Knoten-etcd-Quorum               | ~10-15 s                    | mittel      |
| [`pg_auto_failover/`](./pg_auto_failover/README.md) | pgcat (RW/RO-Pools)              | Monitor (eigener PG)               | ~15-30 s                    | niedrig     |
| [`galera/`](./galera/README.md)                     | HAProxy + clustercheck           | wsrep peer-to-peer + garbd-Witness | ~3-10 s (HAProxy-Detection) | mittel      |

Alle drei Stacks:

- werden vom gleichen [`client/`](./client/README.md) bespielt (Postgres- und
  Galera-Subkommandos).
- erlauben **Szenarien A–I** (Sanity, Switchover, Primary-Crash, Replica-Crash,
  DCS/Witness-Ausfall, Netz-Partition, Sync-Replication, Crash-Recovery,
  Backup+PITR).
- Galera ergänzt **Szenarien J–L** (Brute-Force-Abort, DDL/TOI-Blockade,
  Stale-Reads mit `wsrep_sync_wait`) — die Pathologien, die Postgres nicht hat.

Die beiden Postgres-Stacks nutzen **PostgreSQL 17** + **Barman 3.x** für
streaming-Backups; Galera nutzt **MariaDB 11.4 LTS** + **mariabackup**
(Versionsbegründung → [Report §II](./REPORT_HA_2026.md#postgresql-versions-status-mai-2026)
und [Report §III](./REPORT_HA_2026.md#teil-iii--mariadb--percona-xtradb-cluster-galera)).

## Voraussetzungen

- macOS / Linux mit Docker Desktop (≥ 8 GB RAM zugewiesen).
- [devenv](https://devenv.sh/) für die Host-Tools (`uv`, `psql`, `jq`, `watch`).

## Quickstart

```bash
# im Repo-Wurzelverzeichnis (dort wo diese README liegt)
devenv shell                  # uv, psql, jq, ... auf den PATH
cd client && uv sync && cd .. # virtualenv des Clients

# Patroni-Demo
cd patroni
docker compose up -d --build
./scripts/status.sh

# In einem zweiten Terminal: Workload
cd ../client
uv run app write --duration 60 \
    --dsn "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"

# Failover ausloesen
cd ../patroni
./scripts/kill-primary.sh
```

Für die pg_auto_failover-Demo analog `cd pg_auto_failover && docker compose up -d --build`,
für Galera `cd galera && docker compose up -d --build`.

## Verzeichnis-Layout

```text
.
├── README.md            (diese Datei)
├── REPORT_HA_2026.md    Konzept / Empfehlungen / Jepsen / Quellen
├── CLAUDE.md            Hinweise für Claude-Code-Agenten
├── devenv.nix           dev-Tools auf dem Host
├── client/              gemeinsame Python-CLI (uv-managed)
├── barman/              shared Barman-Image (für die PG-Stacks)
├── patroni/             Patroni-Demo (3x PG + 3x etcd + HAProxy + Barman)
├── pg_auto_failover/    pg_auto_failover-Demo (Monitor + 2x PG + pgcat + Barman)
└── galera/              Galera-Demo (2x MariaDB + garbd-Witness + HAProxy)
```

## Warum drei Demos?

Verschiedene Welten in derselben Form Side-by-Side: zwei Postgres-Stacks mit
unterschiedlichen Failover-Coordinatoren plus ein Galera-Stack mit
peer-to-peer-Replikation. Die READMEs sind alle nach **denselben Szenarien**
strukturiert (A–I für alle drei, J–L Galera-only), damit Failover-Zeit,
Bedienkomfort und Verhalten unter Last direkt vergleichbar sind.

Hintergrund zur Entscheidung „welcher Stack für welchen Use Case" →
[REPORT §VII Empfehlungen](./REPORT_HA_2026.md#teil-vii--empfehlungen).

## Was bewusst nicht enthalten ist

- **CloudNativePG / Kubernetes** — eigener Stack, kommt separat
  (→ [Report §II/Kubernetes Operators](./REPORT_HA_2026.md#kubernetes-operators)).
- **WAL-G** — nur Barman; pgBackRest ist seit 04/2026 unmaintained
  (→ [Report §II/Backups](./REPORT_HA_2026.md#backups--der-pgbackrest-schock-von-april-2026)).
- **ProxySQL / MaxScale** für Galera — wir nehmen HAProxy für Symmetrie zu den
  PG-Stacks; ProxySQL wäre für Production idiomatischer
  (→ [Report §III/Read-Write-Routing](./REPORT_HA_2026.md#readwrite-routing)).
- **TLS** — pg_auto_failover hat self-signed Certs aktiviert; Patroni, pgcat und
  Galera laufen plain.
- **Multi-DC / Latency-Simulation** — alles auf einem Docker-Netzwerk.

## Nächste Schritte

1. **Heute:** alle drei Stacks hochfahren, A–D Szenarien durchspielen.
2. **Diese Woche:** Failover-Zeiten mit `app failover-test` (bzw.
   `app galera-failover-test`) in einer Tabelle festhalten.
3. **Nächste Woche:** Backup-Drill (Szenario I), PITR mindestens einmal komplett
   durchgegangen — explizit auch für Galera, das ist deutlich hakeliger
   (→ [Report §V/Backup-Operations](./REPORT_HA_2026.md#backup-operations)).
4. **Danach:** Galera-Szenarien J (BFA), K (DDL/TOI), L (Stale-Read) — die
   Postgres-freien Pathologien. Anschließend Entscheidung für eine Variante,
   NixOS-Modul / Production-Bereitstellung.
