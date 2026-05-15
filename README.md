# PostgreSQL HA Demo-Workbench

Zwei lauffähige Docker-Compose-Stacks zum direkten Vergleich der HA-Optionen aus
deinem Leitfaden, plus eine gemeinsame Python-CLI zum Stress-Testen.

| Demo | LB | DCS / Coordinator | Failover-Zeit (typ.) | Komplexität |
|---|---|---|---|---|
| [`patroni/`](./patroni/README.md) | HAProxy (REST-API health-checks) | 3-Knoten-etcd-Quorum | ~10-15 s | mittel |
| [`pg_auto_failover/`](./pg_auto_failover/README.md) | pgcat (RW/RO-Pools) | Monitor (eigener PG) | ~15-30 s | niedrig |

Beide Stacks:

- nutzen **PostgreSQL 17** (PG 18 ist GA seit 25.09.2025; AIO-Risiko gemeiden).
- haben **Barman 3.x** als 4. Service für streaming-Backups + PITR-Drill.
- erlauben dieselbe Liste Failure-Szenarien (Primary-Crash, Replica-Crash,
  DCS-Ausfall, Netz-Partition, sync-Replication unter Stress, Backup-Restore).
- werden vom gleichen [`client/`](./client/README.md) bespielt.

## Voraussetzungen

- macOS / Linux mit Docker Desktop (≥ 8 GB RAM zugewiesen).
- [devenv](https://devenv.sh/) für die Host-Tools (`uv`, `psql`, `jq`, `watch`).

## Quickstart

```bash
cd /Users/stefan/tmp/pg-ha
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

Für die pg_auto_failover-Demo analog `cd pg_auto_failover && docker compose up -d --build`.

## Verzeichnis-Layout

```text
.
├── README.md            (diese Datei)
├── devenv.nix           dev-Tools auf dem Host
├── client/              gemeinsame Python-CLI (uv-managed)
├── barman/              shared Barman-Image (Dockerfile + entrypoint + globale conf)
├── patroni/             Patroni-Demo (3x PG + 3x etcd + HAProxy + Barman)
└── pg_auto_failover/    pg_auto_failover-Demo (Monitor + 2x PG + pgcat + Barman)
```

## Warum zwei Demos?

Hier siehst du verschiedene Welten in derselben Form Side-by-Side. Die READMEs in
beiden Demo-Verzeichnissen sind nach **denselben Szenarien (A-I)** strukturiert,
sodass Failover-Zeit, Bedienkomfort und Verhalten unter Last direkt vergleichbar sind.

## Was bewusst nicht enthalten ist

- **CloudNativePG / Kubernetes** — eigener Stack, kommt separat.
- **WAL-G** — nur Barman; der pgBackRest-Schock vom April 2026 hat dich auf
  Barman/WAL-G eingegrenzt, hier gewählt: Barman.
- **TLS** — pg_auto_failover hat self-signed Certs aktiviert; pgcat und Patroni
  laufen plain.
- **Multi-DC / Latency-Simulation** — alles auf einem Docker-Netzwerk.

## Nächste Schritte

1. **Heute:** beide Stacks hochfahren, A-D Szenarien durchspielen.
2. **Diese Woche:** Failover-Zeiten mit `app failover-test` für jeden Stack in einer Tabelle festhalten.
3. **Nächste Woche:** Backup-Drill (Szenario I), PITR mindestens einmal komplett durchgegangen.
4. **Danach:** Entscheidung für eine Variante; NixOS-Modul / Production-Bereitstellung.
