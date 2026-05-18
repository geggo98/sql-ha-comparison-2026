# Patroni-Demo (PostgreSQL 17 + etcd-Quorum + HAProxy + Barman)

Patroni 4.1 + etcd-3-Knoten-Quorum + HAProxy + Barman 3.x.

> Architektur, Trade-offs, failsafe_mode-Details, Bugs (Issue #2625 etc.),
> Sync-Replication-Pathologien, Backup-Empfehlung →
> [REPORT_HA_2026.md §Patroni 4.1.3](../REPORT_HA_2026.md#patroni-413--der-de-facto-standard)
> und [§Synchronous Replication](../REPORT_HA_2026.md#synchronous-replication).

## Topologie

```mermaid
graph TD
    Client["Client<br/>host: localhost:55400 RW · :55401 RO"]
    HAProxy["HAProxy<br/>:5000 RW (httpchk /primary)<br/>:5001 RO (httpchk /replica)"]
    pg1["pg1<br/>Patroni + PG 17"]
    pg2["pg2<br/>Patroni + PG 17"]
    pg3["pg3<br/>Patroni + PG 17"]
    etcd["etcd1 / etcd2 / etcd3<br/>3-Knoten-RAFT-Quorum (DCS)"]
    Barman["Barman<br/>streaming-WAL via Slot 'barman'<br/>backup_method = postgres"]

    Client --> HAProxy
    HAProxy --> pg1
    HAProxy --> pg2
    HAProxy --> pg3
    pg1 -. "Leader-Election / Config" .-> etcd
    pg2 -. "Leader-Election / Config" .-> etcd
    pg3 -. "Leader-Election / Config" .-> etcd
    pg1 -. "WAL-Stream (vom Primary)" .-> Barman
    pg2 -. "WAL-Stream (vom Primary)" .-> Barman
    pg3 -. "WAL-Stream (vom Primary)" .-> Barman
```

Ports (host):

- HAProxy RW: `localhost:55400`
- HAProxy RO: `localhost:55401`
- HAProxy Stats-UI: `http://localhost:57000`
- Patroni REST-API: `localhost:8081` (pg1), `:8082` (pg2), `:8083` (pg3)
- Direkter PG-Zugriff: `localhost:54321`, `:54322`, `:54323`
- etcd-Client: `localhost:23791-23793`

## Voraussetzungen

- Docker Desktop oder kompatibler Daemon, ≥ 8 GB RAM zugeteilt.
- Devenv-Shell für `psql`/`uv`/etc: `cd .. && devenv shell`.
- Freie Ports: `55400-55401`, `57000`, `8081-8083`, `54321-54323`, `23791-23793`. (Auf macOS sind 5000/7000 von Apple Control Center/AirPlay belegt - daher gemappt.)

## Hochfahren

Alle `cd`-Pfade sind relativ zum Repo-Wurzelverzeichnis `pg-ha/`.

```bash
cd patroni
docker compose up -d --build
./scripts/status.sh
```

Der erste Run kompiliert die Patroni- und Barman-Images. Patroni braucht ~30s
bis der Cluster initialisiert ist (initdb auf dem ersten Node, dann clone der
beiden Replicas via `pg_basebackup`).

`./scripts/status.sh` sollte am Ende so aussehen:

```text
+ Cluster: pg-demo --+---------+---------+----+-----------+
| Member | Host | Role    | State   | TL | Lag in MB |
+--------+------+---------+---------+----+-----------+
| pg1    | pg1  | Leader  | running |  1 |           |
| pg2    | pg2  | Replica | running |  1 |         0 |
| pg3    | pg3  | Replica | running |  1 |         0 |
+--------+------+---------+---------+----+-----------+
```

## Client-Workload

```bash
cd client
uv sync

# Schreiben via HAProxy RW
uv run app write --dsn "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write" --duration 30

# Lesen via HAProxy RO (zeigt, welche Replica antwortet)
uv run app read --dsn "postgresql://app:app@localhost:55401/appdb?target_session_attrs=any" --duration 30
```

---

## Szenario A — Reads & Writes (Sanity-Check)

```bash
# Terminal 1: kontinuierliche Writes
uv run app write --dsn "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"

# Terminal 2: Reads gegen Replicas
uv run app read --dsn "postgresql://app:app@localhost:55401/appdb?target_session_attrs=any"
```

Erwartung: Writer landet bei einem Backend, Reader rotiert zwischen den beiden Replicas (round-robin in HAProxy).

---

## Szenario B — Geplanter Switchover

```bash
./scripts/switchover.sh        # Patroni waehlt Kandidat
# oder gezielt:
./scripts/switchover.sh pg3
```

Während der Writer in Terminal 1 läuft, sollte er einen kurzen Hänger sehen,
dann reconnecten. HAProxy-Stats (`http://localhost:57000`) zeigt den
Backend-Wechsel.

---

## Szenario C — Primary-Crash + Failover-Zeit messen

```bash
# Terminal 1: failover-test - misst Downtime exakt
uv run app failover-test --duration 180 \
    --dsn "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"

# Terminal 2: Primary hart abschiessen
./scripts/kill-primary.sh
```

Erwartung: failover-test zeigt `Failure ...` und nach ~8-15s `Recovered nach 11.32s -> jetzt 172.x.x.x:5432`.

Den gestorbenen Node wieder hochfahren:

```bash
docker compose start pg<N>      # N war der gekillte Node
./scripts/status.sh             # sollte ihn als Replica zeigen
```

Patroni macht `pg_rewind` falls notwendig.

---

## Szenario D — Replica-Crash

```bash
# Eine Replica killen
docker compose kill pg2

./scripts/show-replication.sh   # sync_state aendert sich: pg3 wird sync, pg2 verschwindet
docker compose start pg2        # rejoint nach kurzer Zeit
```

Beachte: weil `synchronous_mode_strict: false` ist, blockiert ein Verlust beider
sync candidates **nicht** alle Writes - Patroni faellt auf async zurueck.
Datenverlust-Risiko bei gleichzeitigem Primary-Ausfall →
[REPORT §Synchronous Replication](../REPORT_HA_2026.md#synchronous-replication).

---

## Szenario E — DCS-Ausfall (etcd) mit failsafe_mode

```bash
./scripts/kill-etcd.sh 1        # 1 etcd weg -> Cluster gesund (Quorum bleibt)
./scripts/kill-etcd.sh 2        # 2 etcd weg -> Quorum verloren -> failsafe_mode greift
                                #   Primary bleibt, solange er alle Replicas erreicht
./scripts/kill-etcd.sh 3        # alle etcd weg -> Primary demoted nach loop_wait
./scripts/kill-etcd.sh restart-all  # etcd-Knoten wieder hoch
```

Während der Writer läuft solltest du beobachten:

- 1 etcd weg: keinerlei Auswirkung.
- 2 etcd weg: keine Auswirkung dank failsafe_mode (das ist der ganze Witz).
- 3 etcd weg: Writer sieht Fehler. `patronictl list` zeigt eventuell keinen Leader mehr.

Mechanik, Edge-Case-Issue #2625 und 4.0.x-Fix → [REPORT §Failsafe Mode](../REPORT_HA_2026.md#failsafe-mode-seit-patroni-30).

---

## Szenario F — Netz-Partition

Trennt einen Container vom Docker-Netzwerk - simuliert Netzpartition.

```bash
LEADER=$(./scripts/status.sh | awk '/Leader/{print $2}' | head -1)
./scripts/partition.sh disconnect $LEADER   # alter Leader isoliert
sleep 20
./scripts/status.sh                          # neuer Leader vorhanden
./scripts/partition.sh connect $LEADER       # alter Leader kommt zurueck als Replica
```

Mit failsafe_mode bleibt der Primary stehen, **wenn** er die Replicas erreicht — selbst ohne DCS. Bei echter Partition (Replicas auch unerreichbar) demoted er sich selbst → kein Split-Brain.

---

## Szenario G — Synchronous Replication unter Stress

```bash
# zeigt, welche Replica gerade sync ist
./scripts/show-replication.sh

# Probe mit verschiedenen synchronous_commit-Levels (local/remote_write/on/remote_apply)
uv run app sync-probe --dsn "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"

# Was passiert ohne sync-Standby?
docker compose kill pg2 pg3       # nur Primary uebrig
uv run app write --duration 10 \
    --dsn "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"
# -> sync_mode_strict=false: Writes laufen weiter (async fallback)
docker compose start pg2 pg3
```

Wer `synchronous_mode_strict: true` testen will, kann in `config/patroni.yml` umstellen, dann auf einem Node `patronictl edit-config` ausführen — Writes blockieren dann komplett, wenn kein sync Standby vorhanden ist.

> Auch `synchronous_mode_strict: true` schließt nicht 100% Read-Committed-Violations
> bei Client-Disconnect-im-Commit (Bin Wang Jepsen-Test, 12/2024) →
> [REPORT §Jepsen Patroni](../REPORT_HA_2026.md#bin-wang-jepsen-test-auf-patroni-02-dezember-2024).

---

## Szenario H — Recovery nach Crash

```bash
# Node killen (kein sauberes Stop, sondern SIGKILL)
docker kill -s KILL pg-ha-patroni-pg2

# Patroni-Container neustarten
docker compose start pg2

# Mit etwas Glueck reicht das WAL aus dem Primary-Slot.
# Bei groesserer Divergenz macht Patroni automatisch pg_rewind.
docker compose logs pg2 | grep -iE 'rewind|basebackup|leader'
```

---

## Szenario I — Backup + PITR

### Voraussetzung

`./scripts/status.sh` sollte unter "Barman" zeigen, dass der Server `pg-demo` OK ist (WAL streaming läuft). Wenn nicht: ein paar Minuten warten — der Slot muss erst Daten gestreamed haben.

### Backup

```bash
./scripts/backup.sh           # macht ein Full-Backup (backup_method=postgres -> pg_basebackup)
./scripts/list-backups.sh
```

### PITR-Drill

```bash
# Markierungs-Workload, damit du einen Vorher/Nachher-Punkt hast
uv run app write --duration 5 \
    --dsn "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"

# Aktuelle Zeit merken
TARGET=$(docker compose exec -T pg1 date -u +'%Y-%m-%d %H:%M:%S')
echo "Ziel: $TARGET"

# Mehr Writes nach dem Target
uv run app write --duration 5 \
    --dsn "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"

# Restore in einen ephemeren Container, nur bis $TARGET
./scripts/restore-pitr.sh "$TARGET"

# Restore-Container laeuft auf port 54399; PG-User ist 'postgres'
psql 'host=localhost port=54399 user=postgres dbname=appdb' -c \
    'select count(*), max(ts), min(ts) from demo;'

# Aufraeumen
docker rm -f pg-ha-patroni-restore
```

Erwartung: der Restore-Container hat weniger `demo`-Zeilen als der Live-Cluster, und `max(ts)` liegt nahe an `$TARGET`.

---

## Aufräumen

```bash
./scripts/reset.sh
```

## Operative Beobachtungen

Sammle hier, was dir aufgefallen ist (z. B. typische Failover-Zeit, wie sich HAProxy bei `on-marked-down shutdown-sessions` verhält, ob `pg_rewind` ohne Probleme klappt).

| Szenario                      | Beobachtete Failover/Recovery-Zeit | Notiz                                                         |
| ----------------------------- | ---------------------------------- | ------------------------------------------------------------- |
| Primary SIGKILL               | ~10-15 s                           | TTL=30, loop_wait=10; haengt am ttl                           |
| Switchover (geplant)          | ~3-5 s                             | gibt schneller auf, weil Patroni vor dem stop synchron pfeift |
| etcd komplett weg + failsafe  | Primary haelt                      | bis loop_wait ohne Replica-Heartbeat                          |
| Replica weg, kein sync_strict | 0 s                                | async fallback sofort                                         |
