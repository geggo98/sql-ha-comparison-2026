# pg_auto_failover-Demo (PostgreSQL 17 + Monitor + pgcat + Barman)

pg_auto_failover 2.2 + Monitor (eigener PG mit `pgautofailover`-Extension) +
pgcat + Barman 3.x.

> Architektur, Monitor-SPOF-Designbegründung, State Machine, Microsoft-Maintenance-Status →
> [REPORT_HA_2026.md §pg_auto_failover 2.2](../REPORT_HA_2026.md#pg_auto_failover-22--die-simple-alternative).

## Topologie

```text
         +----------+
         |  Client  |   localhost:6432 / DB=app_rw  -> Writes
         +----+-----+   localhost:6432 / DB=app_ro  -> Reads
              |
        +-----v-----+
        |   pgcat   |   ein-server-Pool pro Rolle; nach Failover via
        +-----+-----+   ./scripts/reload-pgcat.sh aktualisieren
              |
   +----------+---------+
   |                    |
+--v---+             +--v---+
| node1|             | node2 |    <- Postgres 17 + pg_auto_failover
+--+---+             +--+---+
   |                    |
   +----------+---------+
              |
        +-----v-----+
        |  monitor  |       <- pg_autoctl-Coordinator (eigene PG)
        +-----------+
              |
         +----v----+
         | Barman  |        <- streaming WAL via Slot 'barman'
         +---------+
```

Dieselbe Topologie als Mermaid (rendert in GitHub & vielen Markdown-Viewern):

```mermaid
graph TD
    Client["Client<br/>localhost:6432 — DB app_rw (Writes) / app_ro (Reads)"]
    pgcat["pgcat<br/>1-Server-Pool pro Rolle<br/>nach Failover: ./scripts/reload-pgcat.sh"]
    node1["node1<br/>PG 17 + pg_auto_failover"]
    node2["node2<br/>PG 17 + pg_auto_failover"]
    monitor["monitor<br/>pg_autoctl-Coordinator (eigene PG)"]
    Barman["Barman<br/>streaming-WAL via Slot 'barman'"]

    Client --> pgcat
    pgcat --> node1
    pgcat --> node2
    node1 -. "FSM / Health-Checks" .-> monitor
    node2 -. "FSM / Health-Checks" .-> monitor
    node1 -. "WAL-Stream (vom Primary)" .-> Barman
    node2 -. "WAL-Stream (vom Primary)" .-> Barman
```

Ports (host):

- pgcat: `localhost:6432` (DB `app_rw` -> RW, DB `app_ro` -> RO)
- direkter PG-Zugriff: `localhost:55430` (Monitor), `:55431` (node1), `:55432` (node2)

**Limitation:** pgcat 1.2 erlaubt nur einen Primary pro Shard und erkennt
Failover nicht selbst. Nach Switchover / Failover muss
`./scripts/reload-pgcat.sh` ausgefuehrt werden - das fragt den Monitor nach
dem aktuellen Primary, rendert `config/pgcat.toml` aus dem Template und
restartet pgcat (~ 3s). In Production wuerde man typischerweise einen
Sidecar/Operator nehmen, der die pg_auto_failover-Events watched und pgcat
automatisch reloaded.

## Voraussetzungen

- Docker Desktop oder kompatibler Daemon, ≥ 4 GB RAM zugeteilt.
- Devenv-Shell für `psql`/`uv`/etc: `cd .. && devenv shell`.
- Freie Ports: `6432`, `55430-55432`.

## Hochfahren

Alle `cd`-Pfade sind relativ zum Repo-Wurzelverzeichnis `pg-ha/`.

```bash
cd pg_auto_failover
docker compose up -d --build
./scripts/status.sh
```

Beim ersten Start:

1. `monitor` initialisiert sich (~20s).
2. `node1` bootstrappt als Single → wird primary.
3. `node2` bootstrappt → wird sync standby (pg_basebackup vom Primary).
4. `pgaf-init` legt einmalig die `app`-, `barman`- und `streaming_barman`-Rollen + `appdb` an.
5. `pgcat` und `barman` starten.

Healthy state in `status.sh`:

```text
 Name  | Node |  Host | Port | TLI |  Lag |   Role    | State |
-------+------+-------+------+-----+------+-----------+-------+
 node1 |    1 | node1 | 5432 |   1 |    0 |    primary | ready |
 node2 |    2 | node2 | 5432 |   1 |    0 |  secondary | ready |
```

## Client-Workload

```bash
cd client
uv sync

# Schreiben via pgcat-RW-Pool
uv run app write --dsn "postgresql://app:app@localhost:6432/app_rw" --duration 30

# Lesen via pgcat-RO-Pool
uv run app read --dsn "postgresql://app:app@localhost:6432/app_ro" --duration 30
```

---

## Szenario A — Reads & Writes (Sanity-Check)

```bash
# Terminal 1
uv run app write --dsn "postgresql://app:app@localhost:6432/app_rw"

# Terminal 2
uv run app read --dsn "postgresql://app:app@localhost:6432/app_ro"
```

Erwartung: Writer geht an den aktuellen Primary, Reader an die Replica (siehe `inet_server_addr()` in der Live-Tabelle).

---

## Szenario B — Geplanter Switchover

```bash
./scripts/switchover.sh
./scripts/reload-pgcat.sh    # damit pgcat das neue Primary kennt
```

Monitor koordiniert: alter Primary wird zu secondary, alter secondary wird
neuer primary. pg_autoctl wartet auf LSN-Convergence, daher minimal Daten-Lag.
`reload-pgcat.sh` updated `config/pgcat.toml` aus dem Template und restartet
pgcat (~ 3 s Pool-Downtime).

---

## Szenario C — Primary-Crash + Failover-Zeit

```bash
# Terminal 1
uv run app failover-test --duration 180 \
    --dsn "postgresql://app:app@localhost:6432/app_rw"

# Terminal 2
./scripts/kill-primary.sh
# nach Failover (~ 15-30 s):
./scripts/reload-pgcat.sh
```

Erwartung: Failover-Zeit in pg_auto_failover-2.2 ist typischerweise 15-30s
(haengt am Monitor-Health-Check-Intervall: default ist 5s probe + 10s
unknown-state-Limit + Failover-Sequenz). **pgcat zeigt die Down-Phase
verlaengert**, bis du `reload-pgcat.sh` ausfuehrst - er weiss erst dann vom
neuen Primary. Wer das automatisieren will, schreibt einen kleinen Watcher,
der `pg_autoctl show events` pollt und das Script triggert.

Gestoppten Node wieder hochfahren:

```bash
docker compose start node<N>
./scripts/status.sh         # er rejoint als secondary
```

---

## Szenario D — Replica-Crash

```bash
docker compose kill node2          # angenommen node1 ist primary
./scripts/show-replication.sh      # sync_state ist 'async' oder leer
docker compose start node2
./scripts/status.sh                # sync wird wiederhergestellt
```

pg_auto_failover setzt `synchronous_standby_names` automatisch neu, sobald der
Standby weg ist. Der **Default** dieses Tools ist `synchronous_mode_strict =
false` analog — Writes laufen weiter, mit dokumentiertem Datenverlust-Risiko bei
gleichzeitigem Primary-Crash →
[REPORT §Synchronous Replication](../REPORT_HA_2026.md#synchronous-replication).

---

## Szenario E — Monitor-Ausfall

```bash
./scripts/kill-monitor.sh           # killt den Monitor
uv run app write --dsn "postgresql://app:app@localhost:6432/app_rw"  # laeuft weiter

# Aber jetzt ist Auto-Failover offline. Wenn man jetzt den Primary kippt:
./scripts/kill-primary.sh
# -> Writer sieht Down, aber kein neuer Primary wird gewaehlt.

# Recovery
docker compose start node<gekillter primary>     # alter Primary kommt zurueck
./scripts/kill-monitor.sh restart                 # Monitor wieder hochfahren
./scripts/status.sh                               # gesund
```

Wichtige Beobachtung: der Monitor ist ein bewusster SPOF, beeinflusst aber
**nicht** die laufende DB — nur Auto-Failover wird suspendiert. Microsofts
Designbegründung („distributed consensus oder Monitor leicht ersetzbar") →
[REPORT §pg_auto_failover 2.2](../REPORT_HA_2026.md#pg_auto_failover-22--die-simple-alternative).

---

## Szenario F — Netz-Partition

```bash
./scripts/partition.sh disconnect node1     # node1 isoliert
sleep 30
./scripts/status.sh                          # node2 sollte primary sein
./scripts/partition.sh connect node1         # node1 kommt als secondary zurueck
```

Bei pg_auto_failover ist es einfach: der Monitor sieht den isolierten Node nicht mehr, behandelt ihn als dead und befoerdert den anderen.

---

## Szenario G — Synchronous Replication

```bash
./scripts/show-replication.sh
uv run app sync-probe --dsn "postgresql://app:app@localhost:6432/app_rw"

# Standby weg => async-fallback
docker compose kill node2
uv run app write --duration 10 --dsn "postgresql://app:app@localhost:6432/app_rw"
# laeuft weiter
docker compose start node2
```

Wer strict-sync braucht: `pg_autoctl set node candidate-priority` und die
Monitor-Settings haben einen Schalter, hier nicht aktiviert.

---

## Szenario H — Recovery nach Crash

```bash
docker kill -s KILL pg-ha-pgaf-node2
docker compose start node2
docker compose logs node2 | grep -iE 'pg_rewind|basebackup|catching up'
```

pg_auto_failover ruft pg_rewind selbst auf, falls noetig. Bei groesserer Divergenz wird ein basebackup gezogen.

---

## Szenario I — Backup + PITR

```bash
./scripts/backup.sh
./scripts/list-backups.sh

# Marker-Workload
uv run app write --duration 5 --dsn "postgresql://app:app@localhost:6432/app_rw"

TARGET=$(docker compose exec -T node1 date -u +'%Y-%m-%d %H:%M:%S')
echo "Ziel: $TARGET"

# Mehr Writes nach $TARGET
uv run app write --duration 5 --dsn "postgresql://app:app@localhost:6432/app_rw"

# Restore in ephemerem Container
./scripts/restore-pitr.sh "$TARGET"
psql 'host=localhost port=54398 user=postgres dbname=appdb sslmode=disable' \
    -c 'select count(*), max(ts), min(ts) from demo;'

docker rm -f pg-ha-pgaf-restore
```

**Hinweis:** physical replication slots werden in PG 17 nicht automatisch zwischen Primaries umgezogen. Nach einem Failover muss der Slot auf dem neuen Primary neu angelegt werden:

```bash
docker compose exec barman su -s /bin/bash barman -c \
    "barman receive-wal --reset --create-slot pgaf-demo"
```

---

## Aufräumen

```bash
./scripts/reset.sh
```

## Operative Beobachtungen

| Szenario                      | Beobachtete Zeit | Notiz                                    |
| ----------------------------- | ---------------- | ---------------------------------------- |
| Primary SIGKILL               | ~15-30 s         | Monitor health-check + failover-sequence |
| Switchover (geplant)          | ~5-10 s          | wartet auf LSN-Convergence               |
| Monitor weg, Primary stabil   | 0 s              | keine Auswirkung, kein Failover moeglich |
| Monitor weg + Primary stirbt  | unbegrenzt       | bleibt down bis Monitor zurueck          |
| Replica weg, kein sync_strict | 0 s              | sync_standby_names wird angepasst        |
