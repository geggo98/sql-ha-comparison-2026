# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A **demo workbench** that runs two PostgreSQL-17 HA stacks and a MariaDB Galera stack side by side, structured around the same A–I failure scenarios (sanity, switchover, primary crash + measured failover, replica crash, DCS/monitor loss, net partition, sync replication, crash recovery, backup+PITR). The Galera stack adds **J/K/L** for its specific pathologies (Brute-Force-Abort, DDL/TOI blocking, stale reads). The goal is comparison, not production. Documentation and code comments are written in German — match that language when editing existing prose.

`REPORT_HA_2026.md` is the conceptual companion: it contains the theory, recommendations, Jepsen findings, glossary, and version-policy rationale. Demo READMEs are intentionally trimmed and point to specific report sections via inline anchors. **If a README and the report disagree, the report wins** — update the README, not the report.

| Subtree             | Stack                                                                                                                                                                                                                                       |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `patroni/`          | Patroni 4.1 + 3-node etcd quorum + HAProxy (REST-API httpchk) + Barman                                                                                                                                                                      |
| `pg_auto_failover/` | pg_auto_failover 2.2 + Monitor (own PG) + pgcat (RW/RO pools by DB name) + Barman                                                                                                                                                           |
| `galera/`           | MariaDB 11.4 LTS + Galera 4 + garbd witness + HAProxy (clustercheck httpchk on :9200) + mariabackup                                                                                                                                         |
| `barman/`           | Shared Barman 3.x image consumed by the two PG stacks (Galera uses mariabackup; no Barman)                                                                                                                                                  |
| `client/`           | Shared Python CLI (`uv`-managed, `psycopg[binary]`, `PyMySQL`, `click`, `rich`) with PG commands (`write`, `read`, `failover-test`, `sync-probe`) and Galera commands (`galera-write`, `galera-read`, `galera-failover-test`, `galera-bfa`) |

The three docker-compose stacks have **separate networks and disjoint host ports** and can run simultaneously. Compose project names are `pg-ha-patroni`, `pg-ha-pgaf`, `pg-ha-galera`; container names are prefixed accordingly (`pg-ha-patroni-pg1`, `pg-ha-pgaf-node1`, `pg-ha-galera-node1`, …).

## Commands

All commands assume you are inside `devenv shell` from the repo root (provides `uv`, `psql` 17, `jq`, `watch`, formatters). Docker Desktop / compatible daemon required.

```bash
devenv shell                          # enter the host toolchain
cd client && uv sync                  # one-time: create client venv

# Run any stack
cd patroni          && docker compose up -d --build && ./scripts/status.sh
cd pg_auto_failover && docker compose up -d --build && ./scripts/status.sh
cd galera           && docker compose up -d --build && ./scripts/status.sh

# Tear down (volumes + network)
./scripts/reset.sh                    # exists in all three stacks

# Client CLI
uv run app --help                     # from client/

# PG commands
uv run app write   --dsn "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"
uv run app read    --dsn "postgresql://app:app@localhost:55401/appdb?target_session_attrs=any"
uv run app failover-test --duration 180 --dsn "<rw-dsn>"
uv run app sync-probe    --dsn "<rw-dsn>"

# Galera commands
uv run app galera-write --dsn "mysql://app:app@localhost:33060/appdb"
uv run app galera-read  --wsrep-sync-wait --dsn "mysql://app:app@localhost:33070/appdb"
uv run app galera-failover-test --duration 120 --dsn "mysql://app:app@localhost:33060/appdb"
uv run app galera-bfa   --workers 8 --duration 30   # Brute-Force-Abort stress test
```

Tests/lint: there is no test suite. Lint and format are pre-commit hooks managed via `devenv.nix > git-hooks.hooks` (nixpkgs-fmt, ruff, ruff-format, markdownlint, yamllint, hadolint, shellcheck, shfmt). They run on `git commit`; trigger manually via `pre-commit run --all-files` while inside `devenv shell`.

Health check during dev: `devenv test` runs `uv --version && psql --version && docker version …`.

## Architecture notes worth knowing before editing

**Host-port map (collisions matter).** Patroni stack uses `55400` (HAProxy RW), `55401` (HAProxy RO), `57000` (HAProxy stats), `8081-8083` (Patroni REST), `54321-54323` (direct PG), `23791-23793` (etcd). pgaf stack uses `6432` (pgcat), `55430` (monitor PG), `55431-55432` (node1/node2 PG). galera stack uses `33060` (HAProxy RW), `33070` (HAProxy RO), `33080` (HAProxy stats), `33061-33062` (direct MariaDB nodes); wsrep/SST/IST (4567/4444/4568) and clustercheck (9200) are internal-only. PITR restore container exposes `33099`. macOS note: ports 5000/7000 are taken by Apple Control Center, hence the remapping.

**pgcat does not auto-discover failover.** pgcat 1.2 holds a static primary per shard. After any switchover/failover in the `pg_auto_failover/` stack, run `./scripts/reload-pgcat.sh` — it queries the monitor, renders `config/pgcat.toml` from `config/pgcat.toml.tmpl`, and restarts pgcat (~3 s). The Patroni stack does not have this problem because HAProxy routes via Patroni REST `/primary` and `/replica` health checks.

**RW/RO conventions differ between stacks** (client `--dsn` reflects this):

- Patroni: HAProxy splits by **port** — `:55400` RW, `:55401` RO. Either uses `target_session_attrs`.
- pgaf: pgcat splits by **database name** — `app_rw` (primary-only pool) vs `app_ro` (replica-only pool), both on port `6432`. Do not put `target_session_attrs` in these DSNs — pgcat picks the pool from the DB name.
- galera: HAProxy splits by **port** — `:33060` RW (single-writer pattern: `node1` active, `node2` backup), `:33070` RO (round-robin across SYNCED nodes). DSN scheme is `mysql://`. Use the direct-node ports `:33061`/`:33062` _only_ to deliberately bypass HAProxy (BFA reproduction in scenario J).

**Client uses `prepare_threshold=None`.** `client/src/pg_ha_client/connect.py` disables psycopg prepared statements because pgcat's transaction pooling multiplexes server connections across client transactions and prepared statements vanish. Keep this off even when targeting the Patroni stack — the helpers are shared.

**Barman image is shared, configs per stack.** `barman/` builds one image. Per-stack server config lives in each stack's `config/<server>.conf`. Barman uses **streaming-only** (`backup_method = postgres`, no `archive_command`); a physical replication slot named after the server is created on bootstrap. After a failover in the pgaf stack, the slot must be re-created on the new primary (`barman receive-wal --reset --create-slot pgaf-demo`); Patroni declares the `barman` slot in `bootstrap.dcs.slots` so it survives leader changes.

**Patroni knobs.** `config/patroni.yml` runs `failsafe_mode: true`, `synchronous_mode: true`, `synchronous_mode_strict: false` (writes fall back to async if no sync standby), `ttl: 30 / loop_wait: 10` — these dictate the observed ~10–15 s primary-crash failover time.

**Node identity via env vars.** Patroni containers reuse one `docker-compose.yml` anchor (`*pg-base`) and pass per-node identity through `PATRONI_NAME`, `PATRONI_RESTAPI_CONNECT_ADDRESS`, `PATRONI_POSTGRESQL_CONNECT_ADDRESS`. pgaf does the same with `PG_AUTOCTL_NAME`/`HOSTNAME`. The shared `config/patroni.yml` is intentionally identity-free.

**Scripts share helpers.** Every `scripts/*.sh` in each stack sources `scripts/_common.sh` for `dc()` (compose wrapper), `current_leader` / `current_primary` / `current_writer`, and stack-specific status helpers. Keep new scripts in the same pattern (`set -euo pipefail`, `source _common.sh`).

**Galera stack specifics.** MariaDB 11.4 LTS image with a custom Dockerfile that adds `socat` + a Percona-style `clustercheck` HTTP probe on `:9200` (returns 200 only when `wsrep_local_state=4`). HAProxy uses `option httpchk GET /` on that port; the `rw_pool` is single-writer (node1 active, node2 backup) to avoid cross-node BFAs. garbd is a separate container from `debian:bookworm-slim` + `galera-arbitrator-4`, no data volume. node1 bootstraps with `--wsrep-new-cluster`; node2 joins via mariabackup SST. The shared `config/galera.cnf` is identity-free; per-node `wsrep-node-name` / `server-id` come via `command:` overrides. `innodb_flush_log_at_trx_commit=1` is mandatory per Jepsen 2026 — do not change.

**Galera client retry logic.** `client/src/pg_ha_client/galera.py` implements the report's §VI retry pattern: errno 1213 (deadlock/BFA, SQLSTATE 40001) and 1205 (lock wait timeout) are retried with exponential backoff + jitter (`min(base * 2**attempt, cap) + random(0, jitter_max)`). Connection errors (errno 2003/2006/2013/1317/1047) trigger reconnect, not BFA-retry. ProxySQL does _not_ retry 1213/1205 — that's why the client must.

**Out of scope, by design.** No CloudNativePG/Kubernetes, no WAL-G, no TLS in Patroni/pgcat/galera (pgaf has self-signed certs), no ProxySQL for galera (HAProxy chosen for symmetry with patroni stack; ProxySQL would be more idiomatic per the report), no MaxScale (BSL license), no multi-DC latency simulation. Don't add these without explicit ask — the READMEs document them as deliberate omissions.
