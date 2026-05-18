# Galera-Demo (MariaDB 11.4 LTS + Galera 4 + garbd + HAProxy)

Galera-Cluster mit 2 Datennodes + garbd-Witness, HAProxy mit clustercheck
(Single-Writer-Pattern). MariaDB 11.4 LTS, mariabackup für Backups.

> Architektur, Topologien, BFA/TOI/Stale-Read-Mechanik, Jepsen-Befunde
> (MDEV-38977 Lost Update, MDEV-38999 Stale Read) →
> [REPORT_HA_2026.md §III MariaDB/Galera](../REPORT_HA_2026.md#teil-iii--mariadb--percona-xtradb-cluster-galera)
> und [§IV Konsistenz und Failover-Pathologien](../REPORT_HA_2026.md#teil-iv--konsistenz-und-failover-pathologien).
>
> **Router-Wahl:** Wir nehmen HAProxy + clustercheck für Symmetrie zum
> Patroni-Stack. Für Production ist ProxySQL idiomatischer (wsrep_local_state-aware
> Hostgroups, Single-Writer-Routing per SQL-Pattern) →
> [REPORT §III/Read-Write-Routing](../REPORT_HA_2026.md#readwrite-routing).

## Topologie

```mermaid
graph TD
    Client["Client<br/>localhost:33060 RW · :33070 RO"]
    HAProxy["HAProxy<br/>:3306 RW (httpchk /, clustercheck-Probe)<br/>:3307 RO (round-robin)<br/>:7070 stats"]
    node1["node1<br/>MariaDB 11.4 + Galera 4<br/>clustercheck :9200"]
    node2["node2<br/>MariaDB 11.4 + Galera 4<br/>clustercheck :9200"]
    garbd["garbd<br/>Witness ohne Daten"]
    Backup["backup-Volume<br/>mariabackup-Dumps<br/>+ Binlogs (PITR)"]

    Client --> HAProxy
    HAProxy --> node1
    HAProxy --> node2
    node1 <-->|"wsrep certification"| node2
    node1 -. "wsrep quorum" .-> garbd
    node2 -. "wsrep quorum" .-> garbd
    node1 -. "mariabackup-Dumps" .-> Backup
    node2 -. "mariabackup-Dumps" .-> Backup
```

## Ports (host)

| Service                                 | Port                      | Hinweis                                   |
| --------------------------------------- | ------------------------- | ----------------------------------------- |
| HAProxy Writer (rw_pool, Single-Writer) | `localhost:33060`         | nur SYNCED-Node mit `wsrep_local_state=4` |
| HAProxy Reader (ro_pool, round-robin)   | `localhost:33070`         | beide SYNCED-Nodes                        |
| HAProxy Stats-UI                        | `http://localhost:33080/` |                                           |
| node1 direkter MariaDB-Zugriff          | `localhost:33061`         | für BFA-Demo (HAProxy umgehen)            |
| node2 direkter MariaDB-Zugriff          | `localhost:33062`         | für BFA-Demo (HAProxy umgehen)            |
| wsrep replication / SST / IST           | nur intern                | 4567, 4444, 4568                          |
| clustercheck HTTP-Probe                 | nur intern                | 9200                                      |

## Voraussetzungen

- Docker Desktop oder kompatibler Daemon, ≥ 4 GB RAM zugeteilt.
- Devenv-Shell für `mariadb`-Client/`uv`/etc: `cd .. && devenv shell`.
- Freie Ports: `33060`, `33061`, `33062`, `33070`, `33080`.

## Hochfahren

Alle `cd`-Pfade sind relativ zum Repo-Wurzelverzeichnis `pg-ha/`.

```bash
cd galera
docker compose up -d --build
./scripts/status.sh
```

Beim ersten Start:

1. `node1` initialisiert das MariaDB-Datadir und führt `server-init.sql` aus
   (legt `sstuser`, `clustercheckuser`, `app`/`appdb`, Tabelle `demo` mit
   Seed-Row id=1 an). Startet mit `--wsrep-new-cluster`.
2. `node2` initialisiert sein eigenes Datadir, joint `gcomm://node1,…` →
   Galera erkennt UUID-Mismatch → SST via mariabackup vom Donor `node1`.
   Datadir wird durch SST-Daten überschrieben.
3. `garbd` joint als Witness (keine Daten, nur Quorum-Vote).
4. `haproxy` startet, sobald beide Nodes healthy sind.
5. `galera-init` wartet darauf, dass HAProxy:3306 antwortet — fertig.

`./scripts/status.sh` sollte am Ende `2 / 2` SYNCED-Nodes und einen aktiven
Writer in `rw_pool` zeigen.

## Client-Workload

```bash
cd client
uv sync

# Writes via HAProxy RW (Single-Writer Pattern, geht auf node1)
uv run app galera-write --dsn "mysql://app:app@localhost:33060/appdb" --duration 30

# Reads via HAProxy RO (round-robin)
uv run app galera-read --dsn "mysql://app:app@localhost:33070/appdb" --duration 30
```

---

## Szenario A — Reads & Writes (Sanity-Check)

```bash
# Terminal 1
uv run app galera-write --dsn "mysql://app:app@localhost:33060/appdb"

# Terminal 2
uv run app galera-read --dsn "mysql://app:app@localhost:33070/appdb"
```

Erwartung: Writer landet auf `node1`, Reader rotiert zwischen `node1` und `node2`
(siehe `@@wsrep_node_name` in den Read-Zeilen).

---

## Szenario B — Geplanter Switchover (`wsrep_desync`)

```bash
./scripts/switchover.sh out node1   # node1 aus rw_pool nehmen
sleep 5
./scripts/status.sh                 # Writer == node2
./scripts/switchover.sh in  node1   # node1 wieder rein
```

`wsrep_desync=ON` lässt den Node aus der Flow-Control raus → clustercheck
liefert HTTP 503 → HAProxy markiert ihn DOWN → Writer wandert auf `node2`
(backup-Server). Nach `wsrep_desync=OFF` kommt er zurück.

---

## Szenario C — Node-Crash (HAProxy-Failover-Detection)

```bash
# Terminal 1
uv run app galera-failover-test --duration 120 \
    --dsn "mysql://app:app@localhost:33060/appdb"

# Terminal 2
./scripts/kill-node.sh node1
```

Erwartung: failover-test zeigt `Failure ...` und nach ~3-10 s
`Recovered nach 4.8s -> jetzt node2/…`. Schneller als bei Patroni, weil
Galera keine Promotion-Logik braucht — HAProxys clustercheck markiert node1
einfach als DOWN, der backup-Server node2 übernimmt.

Wieder hochfahren:

```bash
docker compose start node1
./scripts/status.sh    # node1 macht IST (Incremental State Transfer) und ist
                       # innerhalb Sekunden wieder SYNCED.
```

---

## Szenario D — Replica-Crash

In Galera gibt es keine Replica-Rolle — `kill-node.sh node2` zeigt aber das
analoge Verhalten: HAProxy ro_pool verliert einen Backend, Reader läuft auf
node1 weiter. Hot-Spare für den Writer ist weg, bis node2 zurück ist.

```bash
docker compose kill node2
./scripts/show-cluster.sh    # wsrep_cluster_size=2 (node1 + garbd)
docker compose start node2
./scripts/show-cluster.sh    # wsrep_cluster_size=3 wieder
```

---

## Szenario E — Witness-Ausfall (garbd)

```bash
./scripts/kill-garbd.sh             # garbd weg
./scripts/show-cluster.sh           # wsrep_cluster_size=2, beide Nodes Primary

# Cluster läuft normal weiter - aber Quorum ist 2/2.
# Stirbt nun node1 oder node2, geht der ueberlebende in "Non-Primary"-Status
# (keine Writes akzeptiert) -> Split-Brain-Schutz.
./scripts/kill-node.sh node2
./scripts/show-cluster.sh           # node1 reportiert wsrep_cluster_status=non-Primary

# Recovery
docker compose start node2
./scripts/kill-garbd.sh restart
./scripts/show-cluster.sh
```

Quorum-Mechanik und Witness-Platzierung → [REPORT §III/Topologien](../REPORT_HA_2026.md#topologien).

---

## Szenario F — Netz-Partition

```bash
./scripts/partition.sh disconnect node1     # node1 isoliert
sleep 10
./scripts/show-cluster.sh                    # node2+garbd haben Quorum,
                                             # node1 ist Non-Primary
./scripts/partition.sh connect node1         # node1 macht IST, kommt zurueck
```

Garbd entscheidet bei 1:1-Partition, welche Seite weitermacht. Bei dieser
Demo läuft garbd zusammen mit node2/HAProxy auf demselben Docker-Netzwerk,
also "stirbt" die isolierte Seite. In Production muss garbd in einer
anderen Failure-Domain stehen → [REPORT §III/Topologien](../REPORT_HA_2026.md#topologien).

---

## Szenario G — `wsrep_sync_wait` und Stale Reads

```bash
./scripts/show-cluster.sh

# Reads OHNE wsrep_sync_wait → Stale Reads möglich
uv run app galera-read --no-wsrep-sync-wait \
    --dsn "mysql://app:app@localhost:33062/appdb"

# Reads MIT wsrep_sync_wait → konsistent, kostet Latenz
uv run app galera-read --wsrep-sync-wait \
    --dsn "mysql://app:app@localhost:33062/appdb"
```

`wsrep_sync_wait=1` ist eine Session-Variable und blockiert SELECTs, bis
der Node alle anstehenden Write-Sets applied hat. Jepsen 2026 hat Stale
Reads im Default reproduziert (MDEV-38999) → [REPORT §IV/Stale Reads](../REPORT_HA_2026.md#stale-reads-und-wsrep_sync_wait).

---

## Szenario H — Recovery nach Cluster-Komplettausfall

Wenn alle Datennodes gleichzeitig hart sterben, ist Galera-Recovery
deutlich umständlicher als Postgres:

```bash
# Komplett killen
docker compose kill node1 node2 garbd

# Auf jedem Node nachsehen, welcher den höchsten seqno hat
docker compose start node1
docker compose exec node1 cat /var/lib/mysql/grastate.dat
# -> sucht den Node mit safe_to_bootstrap: 1 (oder höchstem seqno)

# Falls keiner sicher bootstrappen kann, manuell editieren:
#   docker compose exec node1 sed -i 's/safe_to_bootstrap: 0/safe_to_bootstrap: 1/' \
#       /var/lib/mysql/grastate.dat
# Dann mit `--wsrep-new-cluster` neu starten - in der Compose-Definition
# ist das bei node1 schon Standard. Reset notfalls via:
./scripts/reset.sh && docker compose up -d --build
```

Details und reale Postmortems → [REPORT §V/Cluster-Recovery-Szenarien](../REPORT_HA_2026.md#cluster-recovery-szenarien).

---

## Szenario I — Backup + PITR

```bash
./scripts/backup.sh
./scripts/list-backups.sh

# Marker-Workload
uv run app galera-write --duration 5 --dsn "mysql://app:app@localhost:33060/appdb"

# Aktuelle UTC-Zeit als PITR-Ziel
TARGET=$(docker compose exec -T node1 date -u +'%Y-%m-%d %H:%M:%S')
echo "Ziel: $TARGET"

# Mehr Writes nach $TARGET
uv run app galera-write --duration 5 --dsn "mysql://app:app@localhost:33060/appdb"

# Restore in ephemerem Container
./scripts/restore-pitr.sh "$TARGET"
mariadb -h127.0.0.1 -P33099 -uroot -prootpw \
    -e 'SELECT count(*), max(ts), min(ts) FROM appdb.demo;'

docker rm -f pg-ha-galera-restore
```

**Aufwands-Hinweis:** Galera-PITR ist deutlich hakeliger als Postgres mit
Barman/WAL-G. Es gibt kein `recovery_target_time = '…'`-One-Shot; statt
dessen `mariabackup --prepare` + `mysqlbinlog --stop-datetime=… | mariadb`.
Backup-Tooling-Lage und PITR-Granularität → [REPORT §V/Backup-Operations](../REPORT_HA_2026.md#backup-operations).

---

## Szenario J — Brute-Force-Abort (Galera-only)

```bash
./scripts/bfa-demo.sh           # default: 30 s, 8 Worker

# manuell mit eigenen Parametern
uv run app galera-bfa --duration 60 --workers 16 --max-attempts 12
```

Was passiert: 8 Worker-Threads, je 4 verbunden auf `node1:33061` und
`node2:33062` direkt (HAProxy bewusst umgangen), updaten parallel dieselbe
Hot-Row `appdb.demo WHERE id=1`. Cross-Node-Konflikte erzeugen Errno 1213
(SQLSTATE 40001 — Brute-Force-Abort / Cert-Konflikt). Der Client retryt mit
exponentiellem Backoff + Jitter (Report §VI/Retry-Patterns).

Erwartete Ausgabe:

```text
worker  node                commits  1213 (BFA)  1205 (LWT)  other err  max retries seen
0       node1/…             58       43          0           0          4
1       node2/…             52       49          0           0          5
…
Throughput      ~ 12.4 updates/s
Retry-Histogramm   0r=42, 1r=33, 2r=21, 3r=8, 4r=4, 5r=2
```

**Wichtig:** ProxySQL retryt SQLSTATE 40001 _nicht_
(sysown/proxysql#1174, sysown/proxysql#1976). Auch `wsrep_retry_autocommit` hilft nur fuer Text-Protokoll-Autocommit
— mit Prepared Statements (jeder moderne Client-Driver) muss App-seitig
retryed werden. Details → [REPORT §VI/Retry-Patterns für Galera-Deadlocks](../REPORT_HA_2026.md#retry-patterns-für-galera-deadlocks).

---

## Szenario K — DDL mit TOI-Blockade (Galera-only)

```bash
./scripts/ddl-demo.sh
```

Das Skript startet einen Galera-Writer im Hintergrund und setzt während-dessen
ein direktes `ALTER TABLE appdb.demo ADD COLUMN …` ab. Mit dem Default-DDL-Modus
**TOI (Total Order Isolation)** blockt Galera _clusterweit_ alle Writes auf
`appdb.demo`, bis das ALTER auf allen Nodes durch ist. Im Writer-Output sieht
man die RPS für die ALTER-Dauer auf 0 fallen.

Bei kleinen Tabellen ist die Blockade kurz; in Production mit großen Tabellen
sind Minuten bis Stunden realistisch. Standardpfad zur Vermeidung:
`pt-online-schema-change` (Percona Toolkit) oder `gh-ost`. In dieser Demo
bewusst nicht eingebaut — der Schmerzpunkt soll sichtbar bleiben.

Hintergrund (TOI, RSU, NBO, Tooling) → [REPORT §III/Kritische Trade-offs Punkt 4](../REPORT_HA_2026.md#kritische-trade-offs-was-bei-galera-weh-tut)
und [REPORT §V/DDL](../REPORT_HA_2026.md#ddl--der-tägliche-stolperstein).

---

## Szenario L — Stale-Read + `wsrep_sync_wait`

```bash
# Terminal 1: schreibt direkt auf node1 (HAProxy umgehen)
uv run app galera-write --dsn "mysql://app:app@localhost:33061/appdb"

# Terminal 2: liest direkt auf node2 OHNE wsrep_sync_wait
uv run app galera-read --no-wsrep-sync-wait \
    --dsn "mysql://app:app@localhost:33062/appdb"
# -> gelegentlich liegt MAX(id) auf node2 hinter dem von node1

# Terminal 2 abbrechen, neu mit wsrep_sync_wait starten
uv run app galera-read --wsrep-sync-wait \
    --dsn "mysql://app:app@localhost:33062/appdb"
# -> keine Stale Reads, aber lat steigt sichtbar (5-50 ms je nach FC-Status)
```

Jepsen 2026 reproduziert Stale Reads im Default-Setup (MDEV-38999). Mit
`wsrep_sync_wait=1` mitigiert man für die Session, aber **Lost Update
(MDEV-38977) bleibt** — dafür braucht es `SELECT … FOR UPDATE`. Details →
[REPORT §IV/Stale Reads](../REPORT_HA_2026.md#stale-reads-und-wsrep_sync_wait).

---

## Aufräumen

```bash
./scripts/reset.sh
```

## Operative Beobachtungen

| Szenario                            | Beobachtete Zeit / Wert | Notiz                                     |
| ----------------------------------- | ----------------------- | ----------------------------------------- |
| Node SIGKILL (Szenario C)           | ~3-10 s                 | HAProxy clustercheck-Detection            |
| Switchover via `wsrep_desync` (B)   | ~3-5 s                  | abhängig von Flow-Control                 |
| garbd-Ausfall (E)                   | 0 s                     | kein Datenpfad-Impact, nur Quorum auf 2/2 |
| BFA-Rate (J), 8 Worker              | TBD                     | trage hier ein, was du gesehen hast       |
| DDL-Blockade (K) auf leerer Tabelle | <1 s                    | Production-Werte minutenweise             |
| PITR-Restore (I)                    | TBD                     | mariabackup + binlog-Replay               |
