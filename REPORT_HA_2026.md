# PostgreSQL High Availability und MariaDB Galera — Vollständiger Praxisleitfaden 2026

_Stand: Mai 2026. Fokus: pragmatische Architekturentscheidung, Konsistenz-Gotchas, operative und Entwicklungs-Fallen._

---

## Inhaltsverzeichnis

- [TL;DR](#tldr)
- [Teil I — Grundlagen und Begriffe](#teil-i--grundlagen-und-begriffe)
- [Teil II — PostgreSQL HA](#teil-ii--postgresql-ha)
- [Teil III — MariaDB / Percona XtraDB Cluster (Galera)](#teil-iii--mariadb--percona-xtradb-cluster-galera)
- [Teil IV — Konsistenz und Failover-Pathologien](#teil-iv--konsistenz-und-failover-pathologien)
- [Teil V — Operative Gotchas und tägliches Brot](#teil-v--operative-gotchas-und-tägliches-brot)
- [Teil VI — Entwicklungs-Gotchas und Client-Patterns](#teil-vi--entwicklungs-gotchas-und-client-patterns)
- [Teil VII — Empfehlungen](#teil-vii--empfehlungen)
- [Caveats und Quellenqualität](#caveats-und-quellenqualität)
- [Quellen](#quellen)

---

## TL;DR

- **PostgreSQL gewinnt für die meisten Use Cases.** Tooling reif, PITR ausgereift, DDL transaktional, Konsistenzmodell sauber. Standalone-Setup: PostgreSQL 17 + `pg_auto_failover` für Homelab und kleine Installationen, Patroni + etcd für Mittelklasse, **CloudNativePG** auf Kubernetes für strategische Plattformen.
- **MariaDB Galera / Percona XtraDB Cluster** ist eine legitime Wahl, wenn die Workload MySQL-vertraut ist, Multi-Reader-Skalierung wichtig ist und die Applikation **bewusst Galera-tauglich** geschrieben wird (Retries auf Deadlock-Errors, keine Hot Rows, keine Long Transactions, DDL via `pt-online-schema-change`).
- **Manuelles Switchover mit Maintenance-Window ist überraschend oft die robustere Wahl** als automatisches Failover. Auto-Failover hat in der Praxis (Patroni, CloudNativePG, pg_auto_failover) dokumentierte Pathologien — von unnötigen Failovers durch kurzes Netzwerkflackern bis zu Read-Committed-Verletzungen bei kombiniertem Client-Disconnect + Failover.
- **Backup-Welt im Umbruch:** **pgBackRest ist seit dem 27. April 2026 unmaintained** (Maintainer-Sponsorship nach Snowflake-Übernahme von Crunchy Data weggebrochen). Für Neuprojekte: **Barman 3.18** (on-prem) oder **WAL-G** (cloud-native). **Stolon ist seit 2021 tot, repmgr seit Nov 2024 ohne Release.**
- **Jepsen 2026** (MariaDB Galera Cluster 12.1.2, Kingsbury, 16.03.2026) bestätigt strukturelle Galera-Schwächen: Lost Update (MDEV-38977) und Stale Read (MDEV-38999) im _gesunden_ Cluster. Codership hat seit 2015 das First-Committer-Wins-Designproblem nicht behoben — und wird das auch nicht.
- **Bin Wangs Patroni-Jepsen-Test (Dezember 2024)** reproduziert den dokumentierten Postgres-Sync-Replication-Bug: Client-Disconnect zwischen lokalem Commit und Replikations-Acknowledge → andere Clients sehen den Wert kurz → Failover → Wert weg → klassische Read-Committed-Violation. `synchronous_mode_strict` mildert, schließt nicht.

---

## Teil I — Grundlagen und Begriffe

### Kernbegriffe / Glossar

| Begriff                             | Bedeutung                                                                                                                                                                            |
| ----------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **DCS**                             | Distributed Configuration Store. Verteilter konsistenter Key-Value-Speicher (etcd, Consul, ZooKeeper) als „Source of Truth" für Cluster-State und Leader-Election. Konsens via RAFT. |
| **Quorum**                          | Mehrheit der Knoten, die einer Entscheidung zustimmen müssen. RAFT: (N/2)+1. 3 Nodes tolerieren 1 Ausfall, 5 Nodes 2.                                                                |
| **Witness**                         | Zusätzlicher Knoten, der **keine Daten** hält, aber im Quorum mitstimmt. Verhindert Split-Brain bei geraden Node-Zahlen.                                                             |
| **STONITH**                         | „Shoot The Other Node In The Head". Fencing: verdächtigen Knoten zwangsweise vom Netz/Strom trennen, bevor ein anderer Primary wird.                                                 |
| **Split-Brain**                     | Zwei Knoten halten sich gleichzeitig für Primary, akzeptieren Writes, Daten divergieren. Worst-Case jeder HA-Lösung.                                                                 |
| **Hot Standby**                     | Replica, die parallel zur WAL-Replay auch Read-Only-Queries beantwortet (PG seit 9.0).                                                                                               |
| **WAL**                             | Write-Ahead Log. Sequenz aller Änderungen, Basis für Replikation, Crash Recovery, PITR.                                                                                              |
| **LSN**                             | Log Sequence Number. Position im WAL-Stream, eindeutig pro Cluster.                                                                                                                  |
| **PITR**                            | Point-in-Time Recovery. Restore auf exakten Zeitpunkt via Basebackup + WAL-Replay.                                                                                                   |
| **Failover**                        | Automatischer Rollenwechsel nach Ausfall.                                                                                                                                            |
| **Switchover**                      | Geplanter koordinierter Rollenwechsel (Wartung).                                                                                                                                     |
| **synchronous_commit**              | Per-Transaktion-Setting, wieviel WAL-Propagation auf Replicas vor COMMIT-Rückkehr gewartet wird.                                                                                     |
| **Replication Slot**                | Server-seitiger Mechanismus: WAL bleibt erhalten, bis alle bekannten Konsumenten bestätigt haben.                                                                                    |
| **wsrep**                           | Write Set Replication. API zwischen MySQL-Server und Galera-Library.                                                                                                                 |
| **Write Set**                       | Bündel aller Änderungen einer Transaktion, das clusterweit repliziert wird.                                                                                                          |
| **Certification-based Replication** | Globaler Total-Order-Broadcast. Jeder Node prüft lokal auf Konflikte (Optimistic Concurrency). Erfolgreich zertifiziert = commit auf allen Nodes.                                    |
| **garbd**                           | Galera Arbitrator Daemon. Witness ohne Daten, stimmt im Quorum mit.                                                                                                                  |
| **SST**                             | State Snapshot Transfer. Vollständiger Daten-Sync für neue Nodes. Methoden: `mariabackup`, `xtrabackup-v2`, `rsync`.                                                                 |
| **IST**                             | Incremental State Transfer. Catch-up via Galera Cache (`gcache`). Spart SST nach kurzen Ausfällen.                                                                                   |
| **TOI**                             | Total Order Isolation. Default-DDL-Modus: blockiert clusterweit alle Writes, bis DDL überall durch ist.                                                                              |
| **BFA**                             | Brute Force Abort. Zertifizierungskonflikt → lokale Transaktion wird vom Cluster abgebrochen, App muss retryen.                                                                      |

### PostgreSQL Versions-Status (Mai 2026)

- **PG 18.0** GA seit 25. September 2025. Aktuellste Minor: **18.3** (26. Februar 2026). Headline: Asynchronous I/O (io_uring), bis 3× I/O-Performance bei sequential/bitmap scans. uuidv7(), virtual generated columns, OAuth.
- **PG 17.9** und **16.13** sind die aktuellen Minor-Releases (26. Februar 2026).
- **PostgreSQL hat keine LTS-Releases.** Versioning-Policy: 5 Jahre Support pro Major. PG 13 EOL = 13. November 2025. PG 14 EOL = November 2026. PG 16 = November 2028. PG 17 = November 2029.
- **Empfehlung:** **PG 17** für Stabilitäts-Sweet-Spot. PG 18 ist neu; selbst Neon läuft konservativ mit `io_method='sync'` „for stability during the preview period". PG 17 hat alle benötigten HA-Features, Support bis 2029, alle HA-Tools (Patroni 4.1+, pg_auto_failover 2.2, CloudNativePG 1.28+) supporten es längst.

### Replikations-Architekturen visuell

```mermaid
graph TD
    subgraph PG["PostgreSQL — Streaming Replication"]
        P1[Primary<br/>akzeptiert Writes]
        S1[Standby 1<br/>read-only]
        S2[Standby 2<br/>read-only]
        P1 -->|WAL stream| S1
        P1 -->|WAL stream| S2
    end

    subgraph G["Galera — Multi-Master"]
        N1[Node 1<br/>Writes + Reads]
        N2[Node 2<br/>Writes + Reads]
        N3[Node 3<br/>Writes + Reads]
        N1 <-->|Write Set<br/>certification| N2
        N2 <-->|Write Set<br/>certification| N3
        N1 <-->|Write Set<br/>certification| N3
    end

    classDef pg fill:#336791,stroke:#1a2f48,stroke-width:2px,color:#ffffff
    classDef galera fill:#c0765c,stroke:#7a3e2a,stroke-width:2px,color:#ffffff
    class P1,S1,S2 pg
    class N1,N2,N3 galera
```

| Aspekt                  | PostgreSQL Streaming Repl.                       | MariaDB / PXC Galera                                            |
| ----------------------- | ------------------------------------------------ | --------------------------------------------------------------- |
| **Replikations-Modell** | WAL-Stream Primary → Replica                     | Write-Set-Broadcast, peer-to-peer                               |
| **Schreiber-Anzahl**    | 1 (Primary)                                      | Theoretisch alle, praktisch 1 (best practice)                   |
| **Failover**            | Explizit, Tooling entscheidet Promotion          | Implizit — jeder Node ist immer Master                          |
| **Konsistenz-Modell**   | Eventual (async) / Strong (sync per Tx)          | "Virtually synchronous" — Certification bei Commit, Apply async |
| **Konflikt-Erkennung**  | Nicht nötig (1 Writer)                           | Optimistic zur Commit-Zeit — Verlierer kriegt Deadlock-Error    |
| **Quorum-Mechanismus**  | Externes DCS (etcd, Monitor, ...)                | Eingebaut im wsrep-Provider                                     |
| **Witness**             | Tool-spezifisch                                  | **garbd** — kanonisch, leichtgewichtig                          |
| **Read-Lag**            | Möglich (Async), null (Sync remote_apply)        | Klein aber nicht null (Apply ist async)                         |
| **PITR-Komfort**        | Sehr hoch (Barman/WAL-G, `recovery_target_time`) | Mittel (Basebackup + manuelles Binlog-Replay)                   |
| **DDL-Komfort**         | Hoch (transaktional)                             | Niedrig (TOI blockt clusterweit)                                |
| **Skalierungs-Achse**   | Reads über Replicas                              | Reads über alle Nodes                                           |

**Wichtige Konsequenz:** Galera hat _keinen_ Replication Lag im Postgres-Sinne, aber: wer auf Node B liest was er gerade auf Node A geschrieben hat, kann **stale Reads** sehen, solange das Write Set auf B noch nicht applied ist. Gegenmittel: `wsrep_sync_wait` per Session (wartet auf Apply der pending Write Sets vor Read). Kostet Latenz und neutralisiert einen Teil des Multi-Master-Vorteils.

---

## Teil II — PostgreSQL HA

### Standalone Tools

#### Patroni 4.1.3 — der De-facto-Standard

**Status:** Sehr aktiv (latest 22. September 2025). Supported PG 9.3 bis 18. Maintainer: Alexander Kukushkin, Polina Bungina, gestartet bei Zalando, jetzt Community-getragen.

**DCS-Backends:**

- **etcd v3** — produktionsreif, Default. **3 oder 5 Knoten Pflicht** (RAFT-Quorum).
- **Consul** — funktioniert, weniger verbreitet im PG-Kontext.
- **ZooKeeper** — funktioniert, fühlt sich an wie 2015. Nicht für Neuprojekte.
- **Kubernetes API** — wenn schon in K8s, brauchst du Patroni meist nicht (siehe CloudNativePG).
- **Raft (pysyncobj)** — Patroni-internes RAFT, klingt verlockend für 2-Node, **ist seit 3.0.0 deprecated** („We will do our best to maintain it, but take neither guarantee nor responsibility for possible issues."). Nicht produktiv verwenden.

**Topologie-Anforderung:** Patroni-Knoten und DCS-Knoten sind entkoppelt. Ein etcd-Cluster bedient hunderte Patroni-Cluster. Aber: **etcd selbst braucht 3 oder 5 Knoten**. Ein 2-Knoten-etcd ist sinnlos (toleriert 0 Ausfälle).

```mermaid
graph TB
    subgraph DCS["etcd-Quorum-Cluster"]
        E1[etcd-1]
        E2[etcd-2]
        E3[etcd-3]
        E1 <-->|RAFT| E2
        E2 <-->|RAFT| E3
        E1 <-->|RAFT| E3
    end

    subgraph PG["PostgreSQL-Cluster"]
        PT1[Patroni + PG<br/>Primary]
        PT2[Patroni + PG<br/>Standby]
        PT1 -->|WAL streaming| PT2
    end

    PT1 -.->|Leader Lock<br/>read/write| E1
    PT2 -.->|Watch| E2

    APP[Anwendung] -->|Connection| HAP[HAProxy<br/>REST-API Health-Check]
    HAP -->|"/primary == 200"| PT1
    HAP -.->|"/replica == 200"| PT2

    classDef etcd fill:#419eda,stroke:#1a5a8a,stroke-width:2px,color:#ffffff
    classDef pg fill:#336791,stroke:#1a2f48,stroke-width:2px,color:#ffffff
    classDef app fill:#666,stroke:#222,stroke-width:2px,color:#ffffff
    class E1,E2,E3 etcd
    class PT1,PT2 pg
    class APP,HAP app
```

**failsafe_mode** (seit Patroni 3.0): Bei DCS-Ausfall demottet Patroni den Primary normalerweise sofort. Mit `failsafe_mode: true` kontaktiert er stattdessen alle Mitglieder via `/failsafe`-REST-API; wenn alle bestätigen, bleibt er Primary. **Default `false` — solltest du auf `true` setzen** für deinen Use Case. Issue patroni/patroni#2625 dokumentiert einen Edge-Case (2023), in dem failsafe_mode bei vollem Node-Verlust nicht greift. Patroni 4.0.x hat verwandte Fixes gebracht: „Fix the issue of failsafe mode not being triggered in case of Etcd unavailability."

**Witness-Konzept:** Patroni hat **keinen nativen Witness-Begriff**. Witness = dritter etcd-Knoten oder dritter Patroni-Knoten.

#### pg_auto_failover 2.2 — die simple Alternative

**Status:** v2.2 (Debian unstable seit 3. April 2025). Supported PG 13 bis 18. Maintainer: Citus Data Team bei Microsoft. Die Doku formuliert die Maintenance-Lage zurückhaltend: „The Citus Data team at Microsoft generously maintains the pg_auto_failover Open Source Software so that its users may continue using it in production." Microsofts strategischer Fokus liegt auf Azure Managed Postgres.

**Architektur:** Primary + Secondary + **Monitor** (eigener kleiner Postgres mit `pgautofailover`-Extension, hält die State Machine). Keine externe DCS-Software nötig.

```mermaid
graph TB
    subgraph MON["Monitor — eigene VM, klein"]
        M[pg_autoctl monitor<br/>Postgres + Extension]
    end

    subgraph DATA["Postgres-Daten-Nodes"]
        PA[pg_autoctl + PG<br/>Primary]
        PB[pg_autoctl + PG<br/>Secondary]
        PA -->|sync streaming<br/>standardmäßig| PB
    end

    PA -.->|state poll<br/>jede Sekunde| M
    PB -.->|state poll<br/>jede Sekunde| M
    M -.->|Promotion-Befehle| PA
    M -.->|Promotion-Befehle| PB

    APP[Anwendung] -->|libpq Multi-Host<br/>target_session_attrs=read-write| PA
    APP -.->|Fallback| PB

    classDef mon fill:#999,stroke:#444,stroke-width:2px,color:#ffffff
    classDef pg fill:#336791,stroke:#1a2f48,stroke-width:2px,color:#ffffff
    classDef app fill:#666,stroke:#222,stroke-width:2px,color:#ffffff
    class M mon
    class PA,PB pg
    class APP app
```

**Monitor-SPOF:** Ja, bewusst. „When the monitor node is not available, the pg_autoctl processes on the Postgres nodes will fail to contact the monitor every second [...]. The Postgres streaming replication does not need the monitor to be available in order to deliver its service guarantees to your application, so your Postgres service is still available when the monitor is not available."

**Microsofts Begründung** (Dimitri Fontaine): „There are only two ways to solve that problem: either use distributed consensus (and lose the Postgres ACID guarantees [...]), or lower the impact of a monitor failure and make it easy to replace the monitor online. [...] our customers reported very clearly that this makes the whole thing too hard to operate."

**Stärken:** Wirklich simpel (3 Maschinen, drei `pg_autoctl create`-Kommandos). 2-Knoten-Topologie nativ. State Machine setzt `synchronous_standby_names` automatisch.

#### repmgr 5.5.0 — Veteran im Wartungsmodus

**Status:** v5.5.0 vom 20. November 2024. **Seit ~18 Monaten kein Release** (Stand Mai 2026). GitHub-Issues laufen (zuletzt #904, 7. Dezember 2025), aber keine neuen Tags. Kein PG-18-Support in einem Release. EDB-Statement: „repmgr is fully supported by EDB's 24/7 Production Support."

**Einschätzung:** Nicht tot, aber kein strategisches Investment. EDB pusht CloudNativePG und EDB Postgres Distributed (PGD). Repmgr ist Legacy. **Witness-Server nativ unterstützt** (`repmgr witness register`) — Plus gegenüber Patroni. Aber repmgrd hat keine etcd-Robustheit; Split-Brain bei Netzwerk-Partitionen ein reales Risiko.

**Verdict:** Für Neuprojekte 2026 nicht empfehlenswert.

#### Stolon — tot

Letztes Release v0.17.0 vom 3. September 2021. Quasi keine Commits seit Ende 2023. README sagt „under active development", Faktenlage widerlegt das. Drittprojekte deklarieren tot: „DEPRECATED! Switched to CrunchyData PGO instead."

**Verdict:** Nicht verwenden.

#### PAF (PostgreSQL Automatic Failover) / Pacemaker

Existiert, ClusterLabs/Dalibo. Pacemaker + Corosync. Echtes STONITH-Fencing. Operativ **deutlich schwerer** als Patroni oder pg_auto_failover. Für Greenfield-Single-Service-PG-Cluster overkill.

#### Vergleichstabelle Standalone Tools

| Tool                     | Release-Stand        | Maintained?           | DCS-Anforderung                          | Witness            | Komplexität | Empfehlung 2026                           |
| ------------------------ | -------------------- | --------------------- | ---------------------------------------- | ------------------ | ----------- | ----------------------------------------- |
| **Patroni 4.1.3**        | 22.09.2025, aktiv    | ✅ stark              | etcd/Consul (3+ Knoten); RAFT deprecated | Nein (etcd-Quorum) | Mittel-hoch | **Empfohlen** für anspruchsvollere Setups |
| **pg_auto_failover 2.2** | ~Apr 2025, langsamer | ⚠️ MS pflegt, langsam | Eigener Monitor-PG                       | Implizit (Monitor) | **Niedrig** | **Empfohlen** für Homelab/klein           |
| **repmgr 5.5.0**         | 20.11.2024           | ⚠️ Wartungsmodus      | Keine (Polling)                          | ✅ nativ           | Niedrig     | Nur Bestand                               |
| **Stolon 0.17.0**        | 03.09.2021           | ❌ tot                | etcd/Consul/K8s                          | Nein               | Hoch        | **Nicht verwenden**                       |
| **PAF/Pacemaker**        | Aktiv                | ✅ ClusterLabs        | Corosync                                 | Pacemaker-Witness  | Hoch        | Nur in Pacemaker-Welten                   |

### Witness vs. Quorum-DCS: Topologie-Optionen

**Option A — pg_auto_failover Monitor als Witness-Äquivalent:** Monitor IST der Witness, trifft autoritativ Failover-Entscheidungen. Bei Netzwerk-Partition: Monitor entscheidet. Split-Brain durch State-Machine-Design verhindert.

**Option B — Patroni mit 3-Knoten-etcd:** „Witness" = dritter etcd-Knoten (kleine VM). Patroni läuft auf 2 Daten-Knoten. Sauberer Quorum-basierter Failover, robust. Etcd hat „stringent requirements for disk I/O throughput".

**Option C — repmgr-Witness:** Dritter PG-Server via `repmgr witness register`. Schwächer; alter Primary kann kurzzeitig weiterschreiben (kein sicheres Fencing).

```mermaid
graph LR
    subgraph A["A: pg_auto_failover<br/>2 Daten + 1 Monitor"]
        AP[Primary PG]
        AS[Standby PG]
        AM[Monitor PG]
        AP <--> AS
        AP -.-> AM
        AS -.-> AM
    end

    subgraph B["B: Patroni<br/>2 Daten + 3 etcd"]
        BP[Patroni Primary]
        BS[Patroni Standby]
        BE1[etcd-1]
        BE2[etcd-2]
        BE3[etcd-3]
        BP <--> BS
        BE1 <--> BE2
        BE2 <--> BE3
        BE1 <--> BE3
        BP -.-> BE1
        BS -.-> BE2
    end

    subgraph C["C: repmgr<br/>2 Daten + 1 Witness"]
        CP[Primary PG]
        CS[Standby PG]
        CW[Witness PG<br/>data-less]
        CP <--> CS
        CP -.-> CW
        CS -.-> CW
    end

    classDef pg fill:#336791,stroke:#1a2f48,stroke-width:2px,color:#ffffff
    classDef etcd fill:#419eda,stroke:#1a5a8a,stroke-width:2px,color:#ffffff
    classDef witness fill:#999,stroke:#444,stroke-width:2px,color:#ffffff
    class AP,AS,BP,BS,CP,CS pg
    class BE1,BE2,BE3 etcd
    class AM,CW witness
```

### Kubernetes Operators

#### CloudNativePG — der klare Sieger

**Status:** CNCF Sandbox seit 15. Januar 2025. Bewerbung für CNCF **Incubation** eingereicht am 12. November 2025. „2025 saw nearly 880 commits, marking the fifth year in a row that the main CloudNativePG operator project has exceeded 800 commits per year [...] the total number of downloads for the operator image now exceeding 132 million." Einziger Postgres-Operator unter community-neutraler Governance.

**Architektur:** **Kein Patroni, kein externes DCS.** Direkt die Kubernetes-API als Source of Truth. Doku: „It's entirely declarative, and directly integrates with the Kubernetes API server to update the state of the cluster — for this reason, it does not require an external failover management tool."

**HA-Features 2025/2026:**

- **Primary isolation check** (neu, Stable in 1.27): Primary self-fenced bei Trennung vom Rest.
- **Failover quorum mit Synchronous Replication** (Stable seit 1.28.0, 9. Dezember 2025): Promotion nur wenn Mehrheit zustimmt.
- Volume-Snapshot-basierte Backups, Barman Cloud Plugin GA, experimentelles pgBackRest-Plugin von Dalibo.

```mermaid
graph TB
    subgraph K8S["Kubernetes Cluster"]
        OP[CloudNativePG<br/>Operator]
        K8SAPI[(Kubernetes API<br/>= DCS)]

        subgraph CLUSTER["Cluster CR"]
            POD1[Pod: PG Primary]
            POD2[Pod: PG Replica]
            POD3[Pod: PG Replica]
        end

        SVCRW[Service<br/>cluster-rw]
        SVCRO[Service<br/>cluster-ro]
        SVCR[Service<br/>cluster-r]

        OP -.->|watch/reconcile| K8SAPI
        K8SAPI -.->|orchestriert| POD1
        K8SAPI -.->|orchestriert| POD2
        K8SAPI -.->|orchestriert| POD3

        POD1 -->|WAL stream| POD2
        POD1 -->|WAL stream| POD3

        SVCRW --> POD1
        SVCRO --> POD2
        SVCRO --> POD3
        SVCR --> POD1
        SVCR --> POD2
        SVCR --> POD3
    end

    APP[Anwendung] -->|writes| SVCRW
    APP -.->|reads only| SVCRO

    classDef pg fill:#336791,stroke:#1a2f48,stroke-width:2px,color:#ffffff
    classDef op fill:#7a3eb5,stroke:#3a1a5a,stroke-width:2px,color:#ffffff
    classDef svc fill:#326ce5,stroke:#1a3a7a,stroke-width:2px,color:#ffffff
    classDef app fill:#666,stroke:#222,stroke-width:2px,color:#ffffff
    class POD1,POD2,POD3 pg
    class OP,K8SAPI op
    class SVCRW,SVCRO,SVCR svc
    class APP app
```

#### Crunchy Postgres Operator (PGO)

Patroni-basiert. Produktionserprobt. Crunchy Data wurde am 2. Juni 2025 auf dem Snowflake Summit für ~250 Mio. USD von Snowflake (NYSE: SNOW) übernommen. Operator-Produkt läuft weiter. Für Greenfield 2026: CloudNativePG vorziehen.

#### Zalando, StackGres, Percona, andere

- **Zalando Postgres Operator:** Aktiv, hat Mindshare verloren. Patroni-basiert.
- **StackGres (OnGres):** Schöne UI/CLI, Extensions out-of-the-box. Kleinere Community.
- **Percona Operator for PostgreSQL:** Basiert teilweise auf Crunchy PGO. Für reine Percona-Shops.

#### Vergleichstabelle Operators

| Operator          | Governance        | DCS-Modell        | CNCF                                          | Failover                        | Empfehlung              |
| ----------------- | ----------------- | ----------------- | --------------------------------------------- | ------------------------------- | ----------------------- |
| **CloudNativePG** | Community/EDB     | K8s API direkt    | **Sandbox 01/25, Incubation beantragt 11/25** | K8s-Reconcile, Quorum seit 1.28 | **Empfohlen**           |
| **Crunchy PGO**   | Crunchy/Snowflake | Patroni + K8s API | Kein                                          | Patroni                         | Solide Alternative      |
| **Zalando PG Op** | Zalando           | Patroni + K8s API | Kein                                          | Patroni                         | Wenn bereits im Einsatz |
| **StackGres**     | OnGres            | Patroni + K8s API | Kein                                          | Patroni                         | Nische                  |
| **Percona PG Op** | Percona           | Patroni-basiert   | Kein                                          | Patroni                         | Nur Percona-Shops       |

### Hot Standby als Read-Replica + Routing

#### Read-Replica-Mechanik

Hot Standby kann gleichzeitig WAL replayen UND Read-Only-Queries beantworten. Wichtigste Parameter:

- **`hot_standby = on`** (Default seit PG 10): Standby akzeptiert Read-Queries.
- **`max_standby_streaming_delay`** (Default 30s): Maximale Zeit, die eine Read-Query den WAL-Replay blockieren darf. Konflikt = `ERROR: canceling statement due to conflict with recovery`. Wert `-1` = unendlich warten — gefährlich.
- **`hot_standby_feedback = on`**: Standby meldet ältesten xmin an Primary; VACUUM hält dead rows. Reduziert Konflikte, kann Table-Bloat verursachen. Schützt **nicht** gegen ACCESS EXCLUSIVE Locks (DROP TABLE, TRUNCATE, manche ALTER TABLE).
- **Replication Slots** statt `wal_keep_size`: Garantiert WAL-Retention.

**Toxische Kombination:** `synchronous_commit = remote_apply` + `max_standby_streaming_delay = -1`. „any write on the primary will start taking forever."

#### Read-Query-Routing (idiomatisch 2026)

| Tool                           | Typ               | Read/Write-Split                                         | Empfehlung                                 |
| ------------------------------ | ----------------- | -------------------------------------------------------- | ------------------------------------------ |
| **PgBouncer**                  | Connection Pooler | Nein (nur Pooling)                                       | Standard für Pooling, Routing extern lösen |
| **HAProxy + Patroni REST API** | TCP Load Balancer | Ja, zwei Frontends + `/primary`/`/replica` Health-Checks | **Idiomatisch** mit Patroni                |
| **pgcat** (Rust)               | Moderner Pooler   | Ja, SQL-Parsing, Replica-Lag-Tracking                    | Modern, jung                               |
| **pgpool-II**                  | Pooler + LB       | Ja, eigene Query-Analyse                                 | Überfrachtet, langsamer                    |
| **CNPG Pooler**                | PgBouncer-Wrapper | Nein direkt — Routing via K8s Services                   | In K8s passend                             |

**Idiomatisches Pattern auf Bare-Metal:**

```mermaid
flowchart LR
    APP[Anwendung] -->|TCP| HAP[HAProxy]
    HAP -->|"port 5000<br/>RW"| PB1[PgBouncer]
    HAP -->|"port 5001<br/>RO"| PB2[PgBouncer]
    PB1 -->|"healthcheck<br/>/primary == 200"| PRI[PG Primary]
    PB2 -->|"healthcheck<br/>/replica == 200"| REP1[PG Replica 1]
    PB2 -->|round-robin| REP2[PG Replica 2]

    classDef pg fill:#336791,stroke:#1a2f48,stroke-width:2px,color:#ffffff
    classDef proxy fill:#999,stroke:#444,stroke-width:2px,color:#ffffff
    classDef app fill:#666,stroke:#222,stroke-width:2px,color:#ffffff
    class PRI,REP1,REP2 pg
    class HAP,PB1,PB2 proxy
    class APP app
```

**Anti-Pattern:** PgBouncer als Role-Detector mit `pg_is_in_recovery()` — fragil bei Failover. Klare Trennung: Patroni/CNPG entscheidet Rollen, HAProxy routet, PgBouncer pooled.

**Read-your-Writes:** Transaktionale Reads aufs RW-Endpoint, eigener Read-Only-Pool für „darf stale sein"-Queries. pgcat kann Replica-Lag tracken und stale Replicas aussortieren.

#### Pre-Warming

`pg_prewarm` (Contrib-Modul):

- `pg_prewarm('mytable')` lädt Tabelle/Index explizit in shared_buffers.
- **`autoprewarm`** (seit PG 11): Background-Worker dumpt periodisch shared_buffers nach `$PGDATA/autoprewarm.blocks`, lädt nach Restart automatisch.

```ini
shared_preload_libraries = 'pg_prewarm'
pg_prewarm.autoprewarm = true
pg_prewarm.autoprewarm_interval = 300s
```

**Failover-Bonus:** Ein bisheriges Standby hat shared_buffers durch Read-Queries gewarmed → besser als Cold-Promotion.

### Synchronous Replication

#### `synchronous_commit`-Werte

Per-Session/per-Transaction setzbar via `SET LOCAL synchronous_commit = ...`.

| Wert           | Wartet auf                         | Datenverlust-Risiko                                   |
| -------------- | ---------------------------------- | ----------------------------------------------------- |
| `off`          | Nichts (async)                     | Bis zu 3× `wal_writer_delay` (Default 200ms) verloren |
| `local`        | Lokales fsync auf Primary          | Bei Failover möglich                                  |
| `remote_write` | Standby hat WAL ins OS geschrieben | Verlust nur bei Doppel-Crash                          |
| `on` (Default) | Standby hat WAL geflusht           | Verlust nur wenn beide Storages korrupt               |
| `remote_apply` | Standby hat WAL applied            | Stärkste Garantie; höchste Latenz                     |

Wenn `synchronous_standby_names` leer ist, verhalten sich `on`, `remote_write`, `remote_apply` alle wie `local`.

#### `synchronous_standby_names` — FIRST vs ANY

```ini
# Priority-basiert
synchronous_standby_names = 'FIRST 1 (standby1, standby2)'

# Quorum-basiert
synchronous_standby_names = 'ANY 1 (standby1, standby2)'

# Multi-Layer
synchronous_standby_names = 'FIRST 1 (local_standby), ANY 1 (remote_dc1, remote_dc2)'
```

#### Was passiert, wenn der synchrone Standby weg ist?

**Default: COMMIT blockiert unbegrenzt.** Drei Optionen:

1. Mindestens zwei mögliche Standbys mit `FIRST 1 (s1, s2)` oder `ANY 1`.
2. **Patroni `synchronous_mode_strict: false`** / pg_auto_failover-Default: Fallback auf async — App bleibt verfügbar, Datenverlust-Risiko bei gleichzeitigem Primary-Ausfall.
3. **`synchronous_mode_strict: true`**: Writes blockieren bis sync Standby zurück.

#### Monitoring: pg_stat_replication

```sql
SELECT application_name, client_addr, state, sync_state,
       sent_lsn, write_lsn, flush_lsn, replay_lsn,
       write_lag, flush_lag, replay_lag, backend_xmin
FROM pg_stat_replication;
```

- **`write_lag`**: Standby hat WAL geschrieben (entspricht `remote_write`).
- **`flush_lag`**: Standby hat WAL geflusht (entspricht `on`).
- **`replay_lag`**: Standby hat WAL applied (entspricht `remote_apply`).
- **`sync_state`**: `sync`, `potential`, `async`, `quorum`.

Alert auf `write_lag > 5s` und `sync_state = 'async'` für sync-konfigurierte Replicas. `postgres_exporter` (Prometheus) exportiert das alles.

### Backups — der pgBackRest-Schock von April 2026

**pgBackRest ist seit dem 27. April 2026 unmaintained.** David Steele hat das Projekt archiviert. Statement: „After a lot of thought, I have decided to stop working on pgBackRest. [...] Since Crunchy Data was sold, I have been maintaining pgBackRest and looking for a position that would allow me to continue the work, but so far I have not been successful. Likewise, my efforts to secure sponsorship have also fallen far short."

Letzte Version: v2.58.0. Keine Bugfixes, keine PG-19-Kompatibilität, keine Security-Patches. Steele bittet, dass Forks neue Namen wählen.

Christophe Pettus (April 2026): „For a new project starting today: WAL-G if cloud-resident, Barman if on-prem. Both are real, both are maintained, both will still be around in three years."

#### Aktueller Stand

| Tool                                         | Status                | Sprache | PITR               | Inkrementell       | Empfehlung 2026                   |
| -------------------------------------------- | --------------------- | ------- | ------------------ | ------------------ | --------------------------------- |
| **Barman 3.18.0** (12.03.2026, EnterpriseDB) | ✅ EDB-maintained     | Python  | ✅                 | ✅ Block-level     | **Standard on-prem**              |
| **WAL-G**                                    | ✅ Yandex/Community   | Go      | ✅                 | ✅ Delta           | **Standard cloud-native**         |
| **pgBackRest 2.58**                          | ❌ unmaintained 04/26 | C       | ✅                 | ✅                 | Bestand: migrieren                |
| **pg_probackup**                             | ✅ Postgres Pro       | C       | ✅                 | ✅ Synthetic Fulls | Russisches Tool; politisch heikel |
| **pgmoneta**                                 | ✅ aktiv              | C       | ✅                 | ✅                 | Jünger, im Wachstum               |
| **pg_basebackup**                            | ✅ Core               | —       | Nur mit WAL-Archiv | ❌                 | Nur Bootstrap                     |

#### Integration mit HA-Tools

- **Patroni + Barman/WAL-G:** `create_replica_methods: [barman, basebackup]` — neue Standbys aus Backup statt Primary. `archive_command` → `barman-wal-archive` bzw. `wal-g wal-push`.
- **CloudNativePG:** Volume-Snapshot-Backup nativ; Barman Cloud Plugin GA; experimentelles pgBackRest-Plugin von Dalibo.
- **pg_auto_failover:** Backup-agnostisch.

#### Backup-from-Standby

Alle Tools können vom Standby backupen. **Standardpraxis 2026:** Backup auf Replica, Primary archiviert nur WAL. WAL-Archivierung läuft zwingend vom Primary aus.

#### PITR-Workflow

1. Basebackup täglich (Barman/WAL-G auf Standby).
2. Kontinuierliches WAL-Archiv vom Primary.
3. Restore: Basebackup → `restore_command` → `recovery_target_time = '2026-05-13 09:30:00'`.
4. Mit Patroni: `bootstrap`-Sektion oder `patronictl reinit`.

### Bekannte CVEs & Probleme (Stand Mai 2026)

- **CVE-2025-1094** (CVSS 8.1): SQL Injection via psql + invalid UTF-8 — gefixt in 17.3 / 16.7 / 15.11 / 14.16 / 13.19 (Februar 2025).
- **CVE-2025-8714 / 8715**: pg_dump-Newline-Injection, Code-Execution auf Restore-Target — gefixt in 17.6 / 16.10 / 15.14 / 14.19 / 13.22 (August 2025).
- **CVE-2025-12817**: `CREATE STATISTICS` Schema-Check fehlt (DoS).
- **CVE-2025-12818**: libpq Integer-Wraparound — gefixt November 2025.
- **etcd CVEs in 3.6.9 / 3.5.28 / 3.4.42** (2025): Patroni 4.1+ hat Anpassungen — etcd aktuell halten.
- **Patroni mit Python 3.11+ und vm.overcommit_memory=2**: Memory-Allocation-Bug, Workaround `MALLOC_ARENA_MAX=1` und Patroni 4.1.1+/4.0.8+.
- **Patroni failsafe_mode Edge-Case**: Issue #3572 (März 2026).

**Regel:** Postgres-Minor-Updates innerhalb von zwei Wochen einspielen.

---

## Teil III — MariaDB / Percona XtraDB Cluster (Galera)

### Architektur-Grundunterschied

Galera ist keine andere Failover-Tooling-Variante, sondern eine andere Replikations-Klasse. **Certification-based, peer-to-peer**, alle Nodes sind logisch Master.

```mermaid
sequenceDiagram
    participant App
    participant N1 as Node 1
    participant N2 as Node 2
    participant N3 as Node 3

    App->>N1: BEGIN; UPDATE ...; COMMIT
    Note over N1: lokal Write Set bilden
    N1->>N2: Total-Order-Broadcast (Write Set)
    N1->>N3: Total-Order-Broadcast (Write Set)
    N2->>N1: Certification OK
    N3->>N1: Certification OK
    N1->>App: COMMIT erfolgreich
    Note over N2,N3: Apply async im Hintergrund
```

**Konsequenz aus dieser Architektur:**

- _Kein_ Replication Lag im Postgres-Sinne, aber Apply ist async → Stale Reads möglich.
- Konfliktauflösung beim Commit (optimistic) — Verlierer-Transaktion abgebrochen.
- Write-Throughput skaliert _nicht_ — jede Tx muss clusterweit zertifiziert werden.

### Topologien

#### 2 Daten + garbd-Witness — minimaler Setup

```mermaid
graph TB
    subgraph DATA["Daten-Nodes"]
        N1[MariaDB Node 1]
        N2[MariaDB Node 2]
        N1 <-->|wsrep replication| N2
    end

    subgraph WITNESS["Witness"]
        GB[garbd<br/>keine Daten]
    end

    N1 -.->|Quorum-Voting| GB
    N2 -.->|Quorum-Voting| GB

    APP[Anwendung] --> PX[ProxySQL]
    PX -->|writes| N1
    PX -.->|reads| N2

    classDef galera fill:#c0765c,stroke:#7a3e2a,stroke-width:2px,color:#ffffff
    classDef witness fill:#999,stroke:#444,stroke-width:2px,color:#ffffff
    classDef proxy fill:#666,stroke:#222,stroke-width:2px,color:#ffffff
    class N1,N2 galera
    class GB witness
    class APP,PX proxy
```

- N1, N2 halten Daten, beide schreibfähig (best practice: nur einer schreibt).
- `garbd` läuft als systemd-Service auf einer kleinen dritten VM (0.5 vCPU, 256 MB RAM reichen).
- Quorum = 2 von 3. Bei N1/N2-Ausfall bleibt Cluster verfügbar. Bei Netzwerk-Partition entscheidet garbd, welche Seite weitermacht.
- **Kein SPOF im Datenpfad** — garbd hat keine Daten.

#### 3 Daten-Nodes — klassisch

Dreieckig. Mehr Speicher, mehr Compute. Erste Wahl, wenn Reads über alle drei Nodes verteilt werden sollen.

### Setup-Konfiguration

**Bare-Metal/VM (idiomatisch):**

- MariaDB 11.4 LTS oder 10.11 LTS — Galera direkt mit Paket `mariadb-server-11.4` + `galera-4`.
- Alternative: **Percona XtraDB Cluster (PXC) 8.0 / 8.4** — basiert auf MySQL 8. Kompatibler mit MySQL-Tooling. Sinnvoller Pfad, wenn die Organisation MySQL-affin ist.
- `garbd` aus gleichem Repository auf der Witness-VM.

**Kern-Config (`/etc/mysql/mariadb.conf.d/60-galera.cnf`):**

```ini
[galera]
wsrep_on=ON
wsrep_provider=/usr/lib/galera/libgalera_smm.so
wsrep_cluster_name="mein-cluster"
wsrep_cluster_address="gcomm://10.0.0.1,10.0.0.2"
wsrep_node_address="10.0.0.1"
wsrep_node_name="node1"
wsrep_sst_method=mariabackup
wsrep_sst_auth=sstuser:secret

# Pflicht für Galera:
binlog_format=ROW
default_storage_engine=InnoDB
innodb_autoinc_lock_mode=2

# Konsistenz-Härtung (wichtig — Jepsen 2026!):
innodb_flush_log_at_trx_commit=1
```

**garbd-Config:**

```ini
GALERA_NODES="10.0.0.1:4567 10.0.0.2:4567"
GALERA_GROUP="mein-cluster"
```

Bootstrap: `galera_new_cluster` auf einem Node, dann `systemctl start mariadb` auf den anderen.

### Read/Write-Routing

Trotz Multi-Master ist Best Practice **Single-Writer**: Writes an einen Node, Reads verteilt. So werden BFAs durch Cross-Node-Schreibkonflikte eliminiert.

| Tool                       | Was es macht                                                       | Empfehlung                                            |
| -------------------------- | ------------------------------------------------------------------ | ----------------------------------------------------- |
| **ProxySQL**               | SQL-aware Query Routing, kennt wsrep-Status, dynamische Hostgroups | **Idiomatisch für PXC.** Native Galera-Integration    |
| **MaxScale**               | MariaDB's Proxy, `galeramon` Monitor                               | Idiomatisch für MariaDB Galera. **BSL-Lizenz** prüfen |
| **HAProxy + clustercheck** | TCP-LB + HTTP-Health-Check `/clustercheck`                         | Pragmatisch, einfach                                  |

**MaxScale-Lizenzfalle:** Seit Version 2.x **Business Source License**. Kommerzielle Nutzung unter Limits erlaubt; nach 4 Jahren wird die Version zu GPL. Bei Einsatz vorher klären. Für kommerzielle Plattformen oft Showstopper.

**ProxySQL-Routing-Pattern:**

```sql
-- mysql_query_rules.match_pattern Logik:
-- SELECT (außerhalb TX)      → reader_hostgroup → N1/N2 round-robin
-- INSERT/UPDATE/DELETE       → writer_hostgroup → N1
-- SELECT ... FOR UPDATE      → writer_hostgroup → N1
-- TX-Begin (autocommit=0)    → writer_hostgroup
```

### Backup / PITR

| Tool                             | Funktion                        | Status                                      |
| -------------------------------- | ------------------------------- | ------------------------------------------- |
| **mariabackup**                  | Physisches Hot-Backup, MariaDB  | Aktiv, mitgeliefert                         |
| **xtrabackup**                   | Percona's Pendant für PXC/MySQL | Aktiv                                       |
| **Binary Logs**                  | Voraussetzung für PITR          | Galera erzeugt Binlogs nur mit `log_bin=ON` |
| **mysqlbinlog --start-datetime** | PITR-Replay nach Restore        | Funktioniert                                |
| **mydumper/myloader**            | Logisches Backup, parallel      | Für Schema-Snapshots                        |

**Setup-Pattern:**

1. Voll-Backup mit `mariabackup --backup --target-dir=/backup/full-$(date)` auf einem Node (nicht der Writer).
2. Binary Logs vom Writer kontinuierlich rotieren (Cron oder S3-Sync).
3. PITR: Restore Voll-Backup mit `mariabackup --prepare`, dann `mysqlbinlog ... | mysql` bis Ziel-Zeitpunkt.

**Gotcha:** Backups vom Galera-Cluster sind dank InnoDB-MVCC konsistent. ABER: PITR mit Galera ist **deutlich umständlicher als Postgres mit Barman/WAL-G**. Kein `recovery_target_time` mit „one shot"-Restore — Binlog-Positionen manuell wählen.

### Kubernetes Operators

| Operator                         | Basis                  | Aktivität                             |
| -------------------------------- | ---------------------- | ------------------------------------- |
| **mariadb-operator**             | MariaDB + Galera       | Aktiv, Community-driven               |
| **Percona Operator for PXC**     | Percona XtraDB Cluster | Aktiv, gut gepflegt                   |
| **Bitnami MariaDB Galera Chart** | Helm                   | Existiert, weniger smart als Operator |

Beide Operators: volles Lifecycle-Management — Bootstrap, SST/IST, Backups, PITR, Rolling Restarts.

### Kritische Trade-offs (was bei Galera weh tut)

1. **Write-Performance ist durch den langsamsten Node limitiert.** Effektiver Write-Durchsatz auf 3-Node-Cluster ist nicht 3× single-node, sondern oft **etwas weniger** als single-node. Galera skaliert Reads, _nicht Writes_.
2. **Hot-Row-Konflikte sind brutal.** Zentrale Counter-Rows, DB-basierte Mutexes → bei Multi-Writer-Setup BFA-Massen. Retry-Logik in der App ist Pflicht.
3. **`SELECT ... FOR UPDATE` ist eine Falle.** Pessimistic Locking funktioniert lokal, Galera erkennt Konflikt erst beim Commit. „Erfolgreiche" Locks platzen später als BFA.
4. **DDL ist tricky.** TOI blockiert clusterweit alle Writes (Minuten bis Stunden bei großen Tabellen). RSU gefährlich. Online-Schema-Change-Tools wie `pt-online-schema-change` oder `gh-ost` quasi Pflicht.
5. **Große Transaktionen tabu.** `wsrep_max_ws_size` (Default 2 GB) limitiert Write-Set-Größe. Bulk-Inserts in Batches splitten.
6. **Long-running Reads + Writes konkurrieren.** Reader-Node mit langem Report → `wsrep_local_recv_queue` läuft voll → Flow Control bremst den Writer. Klassische OLAP+OLTP-Mischung schmerzhaft.
7. **Split-Brain bei ungerader Partition.** Garbd verhindert das, _muss aber in anderer Failure-Domain_ als N1/N2 platziert sein. Wenn N1+garbd zusammen sterben, ist N2 alleine ohne Quorum.
8. **MyISAM und Galera mögen sich nicht.** Alles muss InnoDB sein.

---

## Teil IV — Konsistenz und Failover-Pathologien

Dieser Teil ist das eigentliche „wo bricht es in der Praxis"-Material.

### Jepsen-Befunde

#### Aphyr MariaDB Galera Report (September 2015) — historischer Kontext

Kingsbury testete 2015 MariaDB Galera (MariaDB 10.0er-Reihe, Galera 25.x) gegen Snapshot Isolation:

- **Lost Update / P4**: Bank-Workload erzeugte „money out of thin air" und Verluste — klassische SI-Violation.
- **Stale Reads**: Reads auf Node, der den committeten Writeset noch nicht applied hatte.

**Codership-Antwort** (Vadim Tkachenko, Percona-CTO, percona.com/blog/2015/09/17): Galera implementiert _absichtlich_ kein First-Committer-Wins — siehe Codership-Issue #336. Designentscheidung, kein Bug.

Aphyrs Follow-up auf Percona XtraDB Cluster zeigte: exklusive Read-Locks (`SELECT … FOR UPDATE` auf jedem Read) stellen Serializability wieder her — bei massivem Performance-Penalty.

**Einordnung:** Der 2015er Report war pre-Galera-4, pre-Streaming-Replication. Die Versionen sind veraltet. Die _Befundklassen_ gelten 2026 weiterhin — siehe nächster Abschnitt.

#### Jepsen MariaDB Galera Cluster 12.1.2 (Kyle Kingsbury, 16. März 2026) — DER aktuelle Report

MariaDB 12.1.2 / Galera 26.4.13–26.4.25 auf Debian Trixie, MariaDB Java-Client 3.5.6, Elle-Checker:

| #   | MDEV       | Symptom                    | Fault nötig                   | Status     |
| --- | ---------- | -------------------------- | ----------------------------- | ---------- |
| 1   | MDEV-38974 | Verlust committeter Writes | Koordinierter Prozess-Crash   | Unresolved |
| 2   | MDEV-38976 | Verlust committeter Writes | Crash + Network-Partition     | Unresolved |
| 3   | MDEV-38977 | Lost Update (P4), G-single | **Keiner — gesunder Cluster** | Unresolved |
| 4   | MDEV-38999 | Stale Read                 | **Keiner — gesunder Cluster** | Unresolved |

Konkretes Beispiel (MDEV-38977): T1 liest key 468 → leer, hängt 3 an. Parallel hängt T2 6 an. Spätere Reads sehen `[6, 3, ...]` — T2 hat sich _zwischen_ T1's Read und Write geschoben. Klassisches P4 nach Berenson et al.

**MariaDB-Doku ist irreführend**: „Galera's tx_isolation is between Serializable and Repeatable Read. tx_isolation variable is ignored." — versteckt in den Conversion-Tipps. Kingsburys Fußnote: „in the bottom of a locked filing cabinet stuck in a disused lavatory with a sign on the door saying 'Beware of the Leopard'."

**Konfig-Falle:** MariaDB-Doku empfiehlt `innodb_flush_log_at_trx_commit=0` als „safer, recommended option with Galera Cluster". Kingsbury zeigt: bei koordinierten Crashes verliert das hunderte committete Werte. **Empfehlung: `=1` setzen.** Reduziert MDEV-38974-Datenverlust dramatisch (eliminiert ihn nicht).

#### Jepsen „Stolon" = effektiv Jepsen PostgreSQL 12.3 (2020)

Der oft als „Jepsen Stolon" zitierte Report ist `jepsen.io/analyses/postgresql-12.3`. Kingsbury fand G2-item-Cycles unter `SERIALIZABLE` auf einer Single-Node-Postgres-12.3-Instanz — Bug seit 9.1. Patch reviewed innerhalb 4 Tagen, PG 12.4 released 13.08.2020. Stolon war nicht das Problem; Postgres-SSI hatte einen Bug.

**Konsequenz:** Bei Postgres-HA ist die interessante Frage nicht _die Replikation_ (relativ unkontrovers), sondern _die Failover-Logik_ + Postgres-eigene Bugs.

#### Jepsen etcd 3.4.3 (Februar 2020) — quasi sauber

„etcd 3.4.3 lived up to its claims for key-value operations: we observed nothing but strict-serializable consistency for reads, writes, and even multi-key transactions, during process pauses, crashes, clock skew, network partitions, and membership changes."

Eine Schwachstelle: etcd-Locks. Lease-Validity nach `Wait` nicht re-checked. Für Patroni-DCS-Use-Case minimal relevant (Lease-Renewal handhabt Patroni selbst).

**Beruhigende Botschaft:** Der Konsens-Layer unter Patroni ist nicht das Problem.

#### Bin Wang: Jepsen Test auf Patroni (02. Dezember 2024)

Setup: Patroni 4.0.3 + Postgres 16 + k3s + Vagrant. `synchronous_mode=on` + `synchronous_mode_strict=on`.

Wang reproduzierte den seit Jahren bekannten Postgres-Sync-Bug (@cyberdemn Twitter 2020): Wenn ein Client COMMIT sendet und dann die Connection abbricht _bevor_ die Replikation abgeschlossen ist, behandelt Postgres die Transaktion lokal als committed → andere Clients sehen den Wert → Failover passiert → Wert ist auf neuer Primary nicht da → **Read-Committed-Violation**.

Trigger:

- 100 ms Network-Round-Trip via `tc qdisc`
- Client-side `(close conn)` 120 ms nach COMMIT
- 80% Break-Conn-Percent
- 30 s healthy / 60 s primary-killed-Loop
- 10× 1800 s-Runs

Ergebnis: ein Read mit `[..., 7176, 7181]` und ein anderer mit `[..., 7176, 8433]` — zwei divergente Histories nach Failover sichtbar.

**Patroni-Doku ist akkurat** (replication_modes.html v4.1.3): „Turning on synchronous_mode does not guarantee multi node durability of commits under all circumstances. When no suitable standby is available, primary server will still accept writes, but does not guarantee their replication."

**Zweiter Befund** (Issue patroni/patroni#3194): Bei einem von drei verlorenen Nodes konnte der Cluster nach mehreren Kill-Loops nicht mehr autoheilen, weil Patroni `synchronous_node_count` auf die Zahl _eligibler_ Nodes reduziert. Patroni-Maintainer bestätigten: „Patroni cannot be auto-healed from such state."

**Praxis-Schlussfolgerung:** Auch `synchronous_mode_strict` garantiert nur Durability auf zwei Nodes — nicht auf einer Majority. In 5-Node-Cluster reicht Verlust der 2 aktuellsten Nodes, um Daten dauerhaft zu verlieren. `synchronous_mode: quorum` verhält sich laut Wangs Tests gleich.

### Patroni: Wo Failover bricht

#### Default-Timing und unnötige Failovers

| Parameter                 | Default | Bedeutung                                     |
| ------------------------- | ------- | --------------------------------------------- |
| `loop_wait`               | 10 s    | HA-Loop-Frequenz                              |
| `ttl`                     | 30 s    | Leader-Lock-TTL im DCS                        |
| `retry_timeout`           | 10 s    | DCS+PG-Operation-Retry                        |
| `primary_start_timeout`   | 300 s   | Wartezeit vor Auto-Failover bei Primary-Crash |
| `maximum_lag_on_failover` | 1 MB    | Max Lag bei Promotion                         |

**Worst-Case-Failover-Zeit:** `loop_wait + primary_start_timeout + loop_wait` = bei Defaults bis zu 5:20 min. Wenn manuelles Switchover bevorzugt ist, sollte `primary_start_timeout` **nicht auf 0 stehen** — Default-300s verhindert Auto-Failover bei kurzem Crash/Restart der Primary.

**Patroni-Issue #2868:** Trotz `ttl: 60, loop_wait: 40, retry_timeout: 10` fand der Failover sofort beim Netzwerkverlust statt. Root Cause: Replica testet Erreichbarkeit der alten Primary; bei erstem HTTP-Request-Timeout (2 s) sofort Leader-Race teilnahme — nicht erst nach `ttl`.

**GitLab-Postmortem** (gl-infra/infrastructure#7790, #9679): GitLab erlebte mit `ttl: 90` Failover „much earlier than configured 90 seconds". Root Cause: nicht alle Patroni-Instanzen hatten die DCS-Config seit 2019 neu geladen — Config-Drift. Beste öffentlich dokumentierte Patroni-Tuning-Postmortem.

#### Failsafe Mode (seit Patroni 3.0)

Mechanik: Wenn DCS unerreichbar wird, kontaktiert Primary alle Mitglieder via `POST /failsafe` REST-API. Nur wenn _alle_ Mitglieder erreichbar sind und in einer permanenten `/failsafe`-Key-Liste stehen, bleibt Primary up — sonst demote.

**Issue patroni/patroni#2625** (2023, Patroni 3.0.2/etcd 3.4.23): failsafe*mode triggert \_nicht*, wenn der dritte Node komplett wegfällt (statt nur etcd auf ihm). Patroni 4.0.x explizit gefixt: „Fix the issue of failsafe mode not being triggered in case of Etcd unavailability."

**Empfehlung:** `failsafe_mode: true`, dedizierter etcd-Cluster (3 Nodes), nicht K8s-API als DCS.

#### pg_rewind und Timeline-Mismatch

Nach Failover muss die alte Primary `pg_rewind`-fähig sein, sonst Neuaufsetzen via `pg_basebackup` (langsam bei >100 GB).

- **Issue patroni/patroni#2118** (2021): Patroni startet einen Node mit divergenter Timeline, ohne pg_rewind zu triggern → WAL-Replication scheitert: „requested starting point ... on timeline 132 is not in this server's history".
- **Issue patroni/patroni#2073**: pg*rewind gestartet \_bevor* die neue Primary einen Checkpoint geschrieben hat → Timeline-Divergence.
- **Issue patroni/patroni#2711** (2023): Nach `pgbackrest`-Restore steckten Replicas auf alter Timeline; `patronictl reinit` half nicht. Root Cause: `wal_log_hints` nicht gesetzt → pg_rewind nicht möglich.

**Empfehlung: `wal_log_hints: on` immer setzen.**

#### Bekannte Patroni-Bugs 2024/2025

- **Python 3.11 Memory-Bug**: Mit `vm.overcommit_memory=2` kann `start_thread` hängen. Fix in 4.0.8/4.1.1; Workaround `MALLOC_ARENA_MAX=1`.
- **etcd3 Exception-Handling**: Failsafe nicht immer getriggert — Fix in 4.0.x.
- **K8s API 403 transient**: Patroni demotete sofort — Fix: Retry innerhalb `retry_timeout`.

#### `patronictl switchover` — was läuft glatt

Geplantes Switchover blockiert auf sauberen Checkpoint + leader-key-Release:

1. Patroni signalisiert Primary, stoppt Postgres (clean shutdown, archive_command wartet).
2. `pg_controldata` zeigt „shut down" → Leader-Lock freigegeben.
3. Designierter Replica promotet sich.
4. Alter Primary kommt als Replica zurück (via pg_rewind oder basebackup).

**Bekannter Failure-Modus** (Patroni-Issue #3459): Wenn `archive_command` langsam ist (z.B. pgBackRest gegen S3 mit hoher Latenz), kann switchover stehenbleiben.

**Bottom Line:** Manuelles `patronictl switchover` ist die robuste Variante — Maintenance-Window-Konzept passt.

### pg_auto_failover: leichter, aber weniger gepflegt

Microsoft (Citus-Team) maintained pg_auto_failover „on a voluntary basis". Letzte Releases verlangsamt; PG 16-Support kam Ende 2023.

**Stärken:** Explizite State Machine (SINGLE → PRIMARY → SECONDARY → WAIT_STANDBY etc.), für 2-Node-Setups deutlich einfacher als Patroni-Quorum.

```mermaid
stateDiagram-v2
    [*] --> SINGLE: erste Node Erstellung
    SINGLE --> WAIT_PRIMARY: zweite Node tritt bei
    WAIT_PRIMARY --> PRIMARY: Standby ready, sync
    PRIMARY --> DRAINING: Maintenance / Crash
    DRAINING --> DEMOTED: Drainage abgeschlossen
    DEMOTED --> SECONDARY: nach Rebuild
    SECONDARY --> WAIT_PRIMARY: Primary ausgefallen
    SECONDARY --> CATCHING_UP: nach Re-Init
    CATCHING_UP --> SECONDARY: Catch-up done
    PRIMARY --> [*]: Cluster gelöscht
```

**Schwächen:**

- Monitor ist SPOF für Failover-Logik. Monitor down = kein Auto-Failover (laufende DB unbeeinträchtigt). Workaround: Monitor mit eigenem Standby → Komplexität ~Patroni-Niveau.
- Bug-Reaktionszeit variabel.

### CloudNativePG: jung, schnell, mit Lernkurve

**Failover-Latenz** (Issue cloudnative-pg/cloudnative-pg#6154, November 2024): 40–80 s vs 25–35 s bei Alternativen. Grund: Kubernetes `node-monitor-grace-period` (40 s historisch, seit K8s v1.32 50 s). Nicht änderbar ohne K8s-Cluster-Eingriff.

**Bug #6091** (Ende 2024): `failoverDelay` lief in manchen Fällen nie ab — Cluster blieb in „Failing over" hängen, manuelle Promotion via `kubectl cnpg promote` nötig.

**Primary Isolation Check** (Stable in 1.27): Wenn Primary K8s-API + andere Cluster-Mitglieder nicht erreicht, shutdown sich selbst (Split-Brain-Vermeidung). Typische Sequenz:

```mermaid
sequenceDiagram
    participant Primary
    participant K8s as K8s API
    participant Op as CNPG Operator
    participant Replica

    Note over Primary: T+0 — Network-Partition
    Primary->>K8s: heartbeat
    K8s--xPrimary: timeout
    Note over K8s: T+30 — restartet Container
    Op->>K8s: watch state
    Note over Op: T+180 — failoverDelay abgelaufen
    Op->>Replica: promote
    Replica->>Replica: WAL-Replay finalisieren
    Note over Primary: T+275 — Primary self-shutdown<br/>"canceling wait for synchronous replication"
```

**Quorum-Based Failover** (`alpha.cnpg.io/failoverQuorum`, Stable in 1.28.0): Failover nur, wenn Operator anhand FailoverQuorum-CRD bestätigen kann, dass ein Replica die committeten Writes hat. Bei `synchronous: {method: any, number: 1}` und 3 Nodes: R=2, W=2, N=3 — Verlust 1 Node OK, Verlust 2 Nodes blockiert Auto-Failover (kein Datenverlust-Risiko in Kauf nehmen).

### Galera: Was im Alltag knallt

#### Brute-Force-Aborts (BFAs)

**BFA = Lokale offene Transaktion wird abgebrochen**, weil ein replizierter Writeset gerade angewendet wird, der mit einem Lock kollidiert. Nicht identisch mit Certification Failure (= bei Commit; BFA = während Apply).

Indikator-Variablen:

- `wsrep_local_bf_aborts` (BFAs)
- `wsrep_local_cert_failures` (Cert-Konflikte)

Anekdotisches Operator-Statement von ProxySQL-Mailingliste: „We can't enable writing to all nodes at the same time; we ran into deadlock situations."

In B2C-Workloads mit Hot Spots auf Sessions/Counter-Rows sind BFAs zu erwarten, sobald mehr als ein Node Writes annimmt. **Lösung: Single-Writer-Pattern via ProxySQL.**

#### Flow Control

Triggert, sobald `wsrep_local_recv_queue > gcs.fc_limit` (Default 16, dynamisch bei Multi-Master). Ein langsamer Node bremst den Cluster.

Monitoring:

- `wsrep_flow_control_paused` (Anteil der pausierten Zeit, 0.0–1.0)
- `wsrep_flow_control_paused_ns` (Nanosekunden seit Start)
- `wsrep_flow_control_sent` (Pause-Beacons gesendet — findet schuldigen Node)

**Tuning-Empfehlung:** `wsrep_slave_threads` = 2× Cores aber ≤ `wsrep_cert_deps_distance`; `gcs.fc_limit` = 5× `wsrep_slave_threads`; `gcs.fc_factor` = 0.8.

**Backup-Falle:** `FLUSH TABLES WITH READ LOCK` auf einem Node stoppt Queue-Apply → FC triggert. Mitigation: `SET wsrep_desync=ON` um den Backup-Node.

#### SST / IST / Cluster-Bootstrap

**Reales Postmortem** (Art van Scheppingen, mysqlquicksand.wordpress.com 2019): 400 GB Multi-DC-Cluster, Power-Failure in DC#1. Bootstrap-Automation pickte den falschen Node → SST statt IST. „the automation was waiting for the SST on the node in DC #1 ... delay of 4 hours". „MTTRS on Galera was at least 4 hours". „Our GCache durability was somewhere in the range of 45 minutes." Fix: `binlog_row_image=minimal` → GCache-Durability stieg auf 4–5 Tage.

**Percona Blog „Debugging MariaDB Galera Cluster SST problems":** 31 GB Dataset, SST hing nach 7 GB. Root Cause: systemd-Timeout 90 s. „a 90 seconds timeout is too short for a Galera cluster."

**Bitnami-Chart-Issue #2260:** Unclean Shutdown von mariadb-galera-Pods → alle Pods CrashLoopBackOff. Manuelle Intervention via `grastate.dat`-Editing nötig.

**Stockopedia-Postmortem** (thoughtsimproved.wordpress.com 2020): „CPU usage was consistently at 100% on an 8 core machine ... queries would queue up." Lehre: Nie 100% Cluster-Capacity mit Queries einsetzen — immer Headroom für SST-Donor.

#### DDL und TOI

Default: Total Order Isolation (TOI) — DDL synchron auf allen Nodes, blockiert alle parallelen Transaktionen auf der betroffenen Tabelle. Beispiel: Session 1 startet TX + INSERT; Session 2 macht ALTER TABLE → Session 1's COMMIT bekommt `ERROR 1213 (40001): WSREP detected deadlock/conflict and aborted the transaction.`

Alternativen:

- **Rolling Schema Upgrade (RSU)**: Pro-Node-DDL, riskant bei Schemakonflikten.
- **NBO (Non-Blocking Operations)**: Galera-Enterprise-Feature.
- **pt-online-schema-change** (Percona Toolkit): TOI nur auf der internen Trigger/Shadow-Table-Operation, Datenkopie online. Standard für >1 GB-Tabellen.

**Empfehlung:** DDL gegen Production via pt-online-schema-change, niemals direktes ALTER während Traffic.

#### Stale Reads und `wsrep_sync_wait`

`wsrep_sync_wait=1` (Read-Causality) blockiert SELECTs in der aktuellen Session, bis der Node den letzten Cluster-Commit applied hat. Kosten: 5–50 ms Zusatzlatenz je nach FC-Status. **Wichtig:** Session-Variable, kein Global-Default. Per Connection-Pool-Init setzen.

**Jepsen 2026 bestätigt:** Stale Reads passieren im Default-Setup (MDEV-38999). `wsrep_sync_wait=1` mitigiert für diese Session. Aber:

- Mydumper-Issue #253: `wsrep_sync_wait` + `FLUSH TABLES WITH READ LOCK` kann clusterweite Deadlocks erzeugen.
- **Lost Update (MDEV-38977) wird NICHT durch `wsrep_sync_wait` verhindert** — das braucht `SELECT … FOR UPDATE`.

### Konsistenz-Modelle: Vergleichstabelle

| Setup                                        | Real-Time | Causal              | Read-Committed | Repeatable Read       | Snapshot Iso | Serializable | Strict-Serializable |
| -------------------------------------------- | --------- | ------------------- | -------------- | --------------------- | ------------ | ------------ | ------------------- |
| Single-Node Postgres 17                      | ✅        | ✅                  | ✅             | (=SI)                 | ✅           | ✅ (SSI)     | ✅                  |
| PG Async Streaming Repl.                     | ❌        | ❌ auf Replicas     | ✅ Primary     | ✅ Primary            | ✅ Primary   | ✅ Primary   | ❌                  |
| PG Sync `remote_write`                       | ⚠️        | ✅ wenn nur Primary | ✅             | ✅                    | ✅           | ✅           | ⚠️                  |
| PG Sync `remote_apply`                       | ✅        | ✅                  | ✅             | ✅                    | ✅           | ✅           | ⚠️                  |
| Patroni `synchronous_mode_strict`            | ⚠️        | ✅                  | ❌ (Wang 2024) | ❌                    | ❌           | ❌           | ❌                  |
| Galera Default (2026)                        | ❌        | ❌                  | ⚠️             | ❌ (MDEV-38977)       | ❌           | ❌           | ❌                  |
| Galera + `wsrep_sync_wait=1`                 | ⚠️        | ✅ Reads            | ✅ Reads       | ⚠️ Lost Update bleibt | ⚠️           | ❌           | ❌                  |
| Galera + `SELECT…FOR UPDATE` auf allen Reads | ⚠️        | ✅                  | ✅             | ✅                    | ✅           | ✅           | ❌                  |
| etcd 3.4.3                                   | ✅        | ✅                  | n/a            | n/a                   | n/a          | n/a          | ✅ KV-Ops           |

**Viotti & Vukolic (2016) Hierarchie als Referenz:** Strict-Serializable > Linearizable > Sequential > Causal > Eventual.

### Replication Lag im Normalbetrieb

- **Postgres Async (Default):** typisch <1 s Lag bei gesundem Netzwerk und Last unter 50% Capacity. Patroni-Doku: „typical steady state replication delay is well under a second." Bei Load-Spikes oder großen WAL-Bursts (VACUUM FULL, Bulk-Loads): Lag in Minuten möglich.
- **Postgres Sync `remote_apply`:** EDB-Blog 12.08.2024 (10ms-Netzwerk-Latenz): „At 40 clients, 'remote_write' is only 60% as fast as 'local', but at 80 clients, it's 84%". Bei niedrigen Client-Zahlen ~40% TPS-Drop, bei ≥80 Clients schrumpft Overhead auf ~16%. LAN <1ms: ~5–10% Overhead.
- **Galera `wsrep_local_recv_queue`:** Healthy <10. Spikes >100 = Apply-Backlog. >`gcs.fc_limit` (16) → Flow Control. `wsrep_local_recv_queue_avg` >0.1 ist Warnsignal.
- **Gcache-Run-Out:** Wenn Node länger offline ist als `gcache.size`/Write-Rate, kein IST möglich → SST. Stockopedia-Postmortem zeigt: 45 min GCache-Durability war für ihren Workload zu wenig.

---

## Teil V — Operative Gotchas und tägliches Brot

Hier geht's darum, was nach dem initialen Setup an dir nagt.

### Setup-Komplexität-Vergleich

| Setup                                      | Moving Parts                                                                    | Initial-Aufwand            | Daily Ops          |
| ------------------------------------------ | ------------------------------------------------------------------------------- | -------------------------- | ------------------ |
| **pg_auto_failover (2 Daten + 1 Monitor)** | 3× pg_autoctl, 3× Postgres, 1× Barman = **7 Komponenten**                       | Niedrig                    | Niedrig            |
| **Patroni (2 Daten + 3 etcd)**             | 2× Patroni, 2× Postgres, 3× etcd, 1× HAProxy, 1× Barman = **9-10 Komponenten**  | Mittel                     | Mittel             |
| **CloudNativePG auf K8s**                  | Operator + Postgres-Pods. K8s erledigt den Rest — aber K8s selbst ist ein Stack | Mittel (K8s vorausgesetzt) | Niedrig            |
| **Galera + garbd + ProxySQL**              | 3× MariaDB, 1× garbd, 2× ProxySQL (HA), mariabackup = **7-8 Komponenten**       | Mittel                     | Mittel-hoch (DDL!) |

### DDL — der tägliche Stolperstein

**PostgreSQL DDL ist transaktional und meist online-fähig**, mit wichtigen Ausnahmen:

- `CREATE INDEX` → blockiert Writes. Lösung: `CREATE INDEX CONCURRENTLY`.
- `ALTER TABLE ... ADD COLUMN` mit Default-Wert → bis PG 11: full rewrite. Ab PG 11: schnell (nur Catalog-Update), wenn Default volatile-frei.
- `ALTER COLUMN TYPE` → meist rewrite. Workarounds: pg_squeeze, pg_repack, oder neue Spalte + Backfill + Swap.
- `DROP COLUMN` → schnell (logisch), Speicher wird beim nächsten VACUUM FULL/CLUSTER frei.
- `VACUUM FULL` → blockiert komplett. Lösung: pg_repack (online).

**MariaDB/Galera DDL ist clusterweit blockierend** (TOI). Praktische Folgen:

```mermaid
gantt
    title DDL-Pattern im Vergleich
    dateFormat HH:mm
    axisFormat %H:%M

    section Postgres
    CREATE INDEX CONCURRENTLY     :pg1, 00:00, 30m
    Anwendung läuft weiter        :crit, pgapp, 00:00, 30m

    section Galera mit TOI
    ALTER TABLE direkt            :gal1, 00:00, 30m
    Alle Writes BLOCKIERT          :crit, galblock, 00:00, 30m

    section Galera mit pt-osc
    pt-online-schema-change       :ptosc, 00:00, 90m
    Anwendung läuft weiter         :ptapp, 00:00, 90m
```

**Konsequenz:** Galera-Setups zwingen dich zur Verwendung von `pt-online-schema-change` oder `gh-ost` für nicht-triviale DDL. Migration-Tools müssen das wissen (z.B. flyway/liquibase mit `pt-osc`-Hook, sqlx mit Custom-Migration-Runner, etc.).

### Backup-Operations

- **PostgreSQL + Barman/WAL-G:** `recovery_target_time = '...'` → ein Kommando. PITR-Granularität: Mikrosekunden.
- **Galera + mariabackup:** Restore Voll-Backup, dann `mysqlbinlog --start-position=... --stop-datetime=... | mysql`. PITR-Granularität: Binlog-Position. Operativ deutlich hakeliger.

**Verifikations-Praxis (für beide):** Backup ist nur so gut wie sein Test-Restore. Monatlicher automatisierter Restore auf eigener Maschine, Vergleich der Row-Counts kritischer Tabellen.

### Replication Lag Monitoring

Beispiel Prometheus-Queries für Grafana-Dashboards:

```promql
# Postgres async replica lag (postgres_exporter)
pg_replication_lag_seconds{instance=~"replica.*"}

# Postgres pg_stat_replication write_lag
pg_stat_replication_write_lag{application_name="standby1"}

# Galera flow control paused (mysqld_exporter)
rate(mysql_global_status_wsrep_flow_control_paused_ns[5m]) / 1e9

# Galera recv queue
mysql_global_status_wsrep_local_recv_queue_avg
```

**Alert-Schwellen (Faustregel):**

- Postgres `replay_lag` >5s für async, >100ms für sync → warning.
- Postgres `replay_lag` >60s → critical (möglicher Replica-Loss bei Failover).
- Galera `wsrep_flow_control_paused` >0.05 über 1h → warning (Cluster-Capacity).
- Galera `wsrep_local_recv_queue_avg` >0.1 → warning.

### Manuelles Switchover-Praktiken

#### PostgreSQL mit Patroni

```bash
# Sicht auf Cluster
patronictl -c /etc/patroni/patroni.yml list

# Geplantes Switchover auf bestimmtes Target
patronictl -c /etc/patroni/patroni.yml switchover \
    --master mycluster-1 \
    --candidate mycluster-2 \
    --scheduled now

# Verifikation
patronictl -c /etc/patroni/patroni.yml list
# Erwartung: mycluster-2 = Leader, mycluster-1 = Replica
```

**Verifikation Datenkonsistenz nach Switchover:**

```sql
-- Auf neuer Primary:
SELECT pg_current_wal_lsn();

-- Auf neuer Replica:
SELECT pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn();
-- Beide sollten dem current_wal_lsn der Primary entsprechen oder dicht dran.
```

#### PostgreSQL mit pg_auto_failover

```bash
pg_autoctl perform switchover --formation default

# Verifikation:
pg_autoctl show state
```

#### CloudNativePG

```bash
kubectl cnpg promote mycluster mycluster-2
kubectl cnpg status mycluster
```

#### Galera

```bash
# Node herausnehmen (geplant):
mysql> SET GLOBAL wsrep_desync = ON;
# ... Wartung ...
mysql> SET GLOBAL wsrep_desync = OFF;

# Node komplett rausnehmen + wieder rein:
systemctl stop mariadb
# ... Wartung ...
systemctl start mariadb
# Node macht IST oder SST automatisch.
```

### Cluster-Recovery-Szenarien

**Postgres komplette Außerbetriebnahme:**

1. Letzten WAL-Stream identifizieren (`pg_controldata` oder Patroni-DCS).
2. Node mit höchster LSN als neuen Primary starten.
3. Andere Nodes via pg_rewind (bei Patroni: `patronictl reinit`) oder pg_basebackup neu aufsetzen.

**Galera komplette Außerbetriebnahme:**

1. Auf jedem Node `cat /var/lib/mysql/grastate.dat` → `safe_to_bootstrap: 1` finden.
2. Falls keiner = 1: höchsten `seqno` ermitteln (`mysqld --wsrep-recover`), `safe_to_bootstrap: 1` manuell setzen.
3. Bootstrap dieses Node: `galera_new_cluster`.
4. Andere Nodes: `systemctl start mariadb` → SST.

**Galera-Recovery ist deutlich umständlicher.** Bei großen Clustern und unclean shutdown reale Ausfallzeiten von Stunden.

---

## Teil VI — Entwicklungs-Gotchas und Client-Patterns

Was die App-Entwickler wissen müssen.

### Connection-Pool-Verhalten bei Failover

**Die wichtigste Wahrheit:** Connection-Pools wissen _nichts_ über Failover. Sie haben N offene Connections; nach Primary-Wechsel sind 100% davon stale.

Was passiert konkret:

- TCP-Connection bleibt formal offen (kein FIN-Paket bei abruptem Primary-Tod).
- Erst der nächste Schreibversuch bricht mit `Connection reset by peer` oder TCP-Timeout.
- TCP-Default-Timeout: bis 13 Minuten (Linux `tcp_retries2 = 15`).
- Pool merkt es erst, wenn er die Connection wieder vergeben will und sie validiert (falls überhaupt validiert wird).

**Allgemeine Gegenmittel** (sprach-agnostisch):

1. **Aktives Keepalive** auf TCP-Ebene (Pool-Setting `keepaliveTime` oder OS-Ebene `tcp_keepalive_time`).
2. **Connection-Validation** (`SELECT 1` o.ä.) vor jedem Borrow — Performance-Kosten.
3. **Max Connection Lifetime** unterhalb der Server-`idle_in_transaction_session_timeout` setzen.
4. **Server-seitige Health-Check-URL** des HA-Tools nutzen (HAProxy → Patroni REST), damit der Pool gar nicht erst eine stale Primary trifft.

#### Java (HikariCP)

```yaml
# Generische HikariCP-Settings (jede Java-DB-Lib)
spring.datasource.hikari:
  connection-timeout: 5000 # 5s — wie lange auf Borrow warten
  validation-timeout: 3000 # 3s — wie lange Validation-Query warten
  max-lifetime: 1500000 # 25 min — vor server idle timeout
  keepalive-time: 60000 # 60s aktives Health-Checking
  connection-test-query: "SELECT 1"
  leak-detection-threshold: 30000
```

**Bekannte HikariCP-Bugs bei Failover:**

- **HikariCP #1667:** Einer von zwei Pools blieb in CONNECTION_REFUSED hängen nach Failover, anderer lief weiter. Race-Condition.
- **HikariCP #1075:** Statt 5 s Recovery sahen User 10+ Minuten ohne automatischen Recovery. JMX-Reset half.

#### Python (psycopg / SQLAlchemy)

```python
from sqlalchemy import create_engine

engine = create_engine(
    "postgresql+psycopg://user:pass@haproxy:5000/db",
    pool_size=20,
    max_overflow=10,
    pool_pre_ping=True,        # validiert vor jedem Borrow
    pool_recycle=1500,         # recycle Connections nach 25 min
    connect_args={
        "keepalives": 1,
        "keepalives_idle": 30,
        "keepalives_interval": 10,
        "keepalives_count": 3,
    }
)
```

#### Go (pgx / database/sql)

```go
config, _ := pgxpool.ParseConfig("postgres://user:pass@haproxy:5000/db")
config.MaxConns = 20
config.MaxConnLifetime = 25 * time.Minute
config.HealthCheckPeriod = 1 * time.Minute
config.ConnConfig.RuntimeParams["application_name"] = "myapp"
// TCP keepalive
config.ConnConfig.DialFunc = (&net.Dialer{
    KeepAlive: 30 * time.Second,
    Timeout:   5 * time.Second,
}).DialContext

pool, _ := pgxpool.NewWithConfig(ctx, config)
```

#### Rust (sqlx)

```rust
let pool = PgPoolOptions::new()
    .max_connections(20)
    .acquire_timeout(Duration::from_secs(5))
    .idle_timeout(Duration::from_secs(600))
    .max_lifetime(Duration::from_secs(1500))
    .test_before_acquire(true)
    .connect("postgres://user:pass@haproxy:5000/db")
    .await?;
```

#### TypeScript (node-postgres)

```typescript
import { Pool } from "pg";

const pool = new Pool({
  host: "haproxy",
  port: 5000,
  max: 20,
  idleTimeoutMillis: 60_000,
  connectionTimeoutMillis: 5_000,
  keepAlive: true,
  keepAliveInitialDelayMillis: 30_000,
});

// Validation pattern:
pool.on("error", (err) => {
  console.error("Pool error:", err);
  // pool emit error on idle client errors — usually safe to ignore
  // and let next acquire re-validate
});
```

#### C# (Npgsql)

```csharp
var dataSourceBuilder = new NpgsqlDataSourceBuilder(
    "Host=haproxy;Port=5000;Database=db;Username=user;Password=pass;" +
    "Maximum Pool Size=20;Connection Idle Lifetime=600;" +
    "Connection Pruning Interval=30;Keepalive=30;TCP Keepalive=true");

var dataSource = dataSourceBuilder.Build();
```

### Multi-Host JDBC-URLs vs Proxy

**Pattern A: libpq / JDBC Multi-Host Failover**

```
# libpq / pgx / psycopg
postgresql://primary.internal:5432,replica1.internal:5432/db?target_session_attrs=read-write

# JDBC
jdbc:postgresql://primary.internal:5432,replica1.internal:5432/db?targetServerType=primary
```

- Driver probiert Hosts der Reihe nach, prüft `pg_is_in_recovery() = false`.
- **Gotcha:** Bei Split-Brain (zwei Primaries) verbindet sich auf den erstgenannten → gefährlich falls Fencing versagt.
- **Gotcha:** Keine per-Request-Health-Re-Check. Stale Connection bleibt stale bis zum nächsten Borrow.

**Pattern B: HAProxy mit REST-API Health-Check** (idiomatisch)

```haproxy
listen postgres-primary
    bind *:5000
    option httpchk GET /primary
    http-check expect status 200
    default-server inter 3s fall 3 rise 2
    server node1 10.0.1.1:5432 check port 8008
    server node2 10.0.1.2:5432 check port 8008
    server node3 10.0.1.3:5432 check port 8008
```

- Während Failover-Window (10–30s) sieht HAProxy keinen Primary → Connections schlagen mit Connection Refused fehl → App muss retryen.
- **Empfehlung:** App-seitig Retry + HAProxy mit `inter 1s fall 2` für schnellere Erkennung.

### Retry-Patterns für Galera-Deadlocks

**Die kritische Wahrheit:** Galera-Deadlocks (Error 1213, SQLSTATE 40001) sind **kein Bug, sondern Designmerkmal**. Apps müssen das wissen.

**Detection across languages:**

```java
// Java (JDBC + Spring oder JDBI oder plain)
catch (SQLException e) {
    if (e.getErrorCode() == 1213 || "40001".equals(e.getSQLState())) {
        // Retry
    }
}
```

```python
# Python (mysql-connector-python)
import mysql.connector.errorcode as ec

try:
    cursor.execute(sql)
except mysql.connector.Error as e:
    if e.errno == 1213 or e.sqlstate == "40001":
        # Retry
```

```go
// Go (go-sql-driver/mysql)
import "github.com/go-sql-driver/mysql"

if mysqlErr, ok := err.(*mysql.MySQLError); ok {
    if mysqlErr.Number == 1213 || mysqlErr.SQLState == [5]byte{'4','0','0','0','1'} {
        // Retry
    }
}
```

```rust
// Rust (sqlx with MySQL)
use sqlx::Error;

if let Error::Database(db_err) = err {
    if db_err.code() == Some("40001".into()) {
        // Retry
    }
}
```

```typescript
// TypeScript (mysql2)
const err: any = caughtError;
if (err.errno === 1213 || err.sqlState === "40001") {
  // Retry
}
```

```csharp
// C# (MySqlConnector)
catch (MySqlException ex) when (ex.Number == 1213 || ex.SqlState == "40001") {
    // Retry
}
```

**Retry-Pattern mit Exponential Backoff + Jitter** (sprach-agnostisch):

```
attempt = 0
while attempt < max_attempts:
    try:
        result = execute(query)
        return result
    except DeadlockError:
        attempt += 1
        if attempt >= max_attempts:
            raise
        delay = min(base * 2^attempt, max_delay)
        delay += random(0, jitter_max)
        sleep(delay)
```

**Konkrete Library-Empfehlungen:**

| Sprache    | Library                                                         |
| ---------- | --------------------------------------------------------------- |
| Java       | Resilience4j (`Retry`-Decorator), Spring `@Retryable`, Failsafe |
| Python     | tenacity, backoff                                               |
| Go         | cenkalti/backoff, avast/retry-go                                |
| Rust       | backoff (mit Tokio), tokio-retry                                |
| TypeScript | p-retry, async-retry                                            |
| C#         | Polly (`RetryPolicy`)                                           |

### AOP-Ordering-Falle (Java-spezifisch, ähnliche Patterns anderswo)

**Spring AOP-Falle:** `@Retryable` + `@Transactional` auf derselben Methode → Retry feuert _innerhalb_ derselben Transaktion → Transaktion bereits rollback-only markiert → Retry scheitert sofort.

**Fix:** `@Retryable` auf Outer-Method (Service-Facade), `@Transactional` auf Inner-Method. Oder `@Transactional(propagation = REQUIRES_NEW)`.

**Analoges Muster in anderen Sprachen:** Wenn Retry und Transaction-Boundary auf gleichem Level liegen, retryt man in einer kaputten Transaktion. **Regel:** Transaction muss innerhalb des Retry-Scopes neu beginnen, nicht außerhalb.

```python
# Python: Transaction NEU starten pro Retry-Versuch
@retry(stop=stop_after_attempt(3), wait=wait_exponential())
def do_work():
    with engine.begin() as conn:    # neue Transaction pro Aufruf
        conn.execute(sql)
```

```go
// Go: Transaction in der Retry-Body
backoff.Retry(func() error {
    tx, err := db.BeginTx(ctx, nil)   // neue TX pro Versuch
    if err != nil { return err }
    defer tx.Rollback()
    if _, err := tx.Exec(sql); err != nil { return err }
    return tx.Commit()
}, backoff.NewExponentialBackOff())
```

### ProxySQL Retry-Verhalten (Falle!)

**ProxySQL retryt SQLSTATE 40001/Error 1213 (Galera-Deadlock) NICHT.** Bestätigt in sysown/proxysql#1174 und #1976. `mysql-query_retries_on_failure` retryt nur Connection-Errors (2013, 1317, 1290, 1047, 1053).

**Galera-Deadlocks müssen zwingend applikationsseitig retried werden.** Server-seitiges `wsrep_retry_autocommit` (Default 1) hilft **nicht** mit Prepared Statements — funktioniert nur für Text-Protokoll-Autocommit. Bibliotheken wie JDBC, psycopg, pgx, sqlx, Npgsql verwenden Binary Protocol → der Server retryt nicht für dich.

### Read-Replica-Routing in der App

**Pattern:** Schreib-Pool und Lese-Pool getrennt.

```mermaid
flowchart LR
    APP[Application] -->|Writes| WP[Write Pool]
    APP -->|"Reads OK<br/>stale"| RP[Read Pool]
    APP -->|"Reads not OK<br/>stale"| WP
    WP -->|Connection| HAPRW[HAProxy :5000<br/>RW endpoint]
    RP -->|Connection| HAPRO[HAProxy :5001<br/>RO endpoint]
    HAPRW --> P[Primary]
    HAPRO --> R1[Replica 1]
    HAPRO --> R2[Replica 2]

    classDef pg fill:#336791,stroke:#1a2f48,stroke-width:2px,color:#ffffff
    classDef proxy fill:#999,stroke:#444,stroke-width:2px,color:#ffffff
    classDef app fill:#666,stroke:#222,stroke-width:2px,color:#ffffff
    class P,R1,R2 pg
    class HAPRW,HAPRO proxy
    class APP,WP,RP app
```

**Gotcha — Read-your-Writes:** Wenn ein Endpoint gerade einen Write ausgelöst hat und sofort liest, muss der Read auf den Write-Pool gehen — sonst sieht er den Wert evtl. nicht (Replica-Lag). Klassische Lösung: TX-Boundary = Write-Pool, separate Sessions für „darf stale sein"-Reads.

**Galera-Variante:** `wsrep_sync_wait` in Read-Sessions setzen, statt zwei Pools zu trennen. Trade-off: Latenz statt App-Komplexität.

---

## Teil VII — Empfehlungen

### Entscheidungs-Flowchart

```mermaid
flowchart TD
    START[Use Case]
    Q1{Bereits<br/>MySQL/MariaDB-<br/>Stack?}
    Q2{Bereits<br/>K8s-Cluster<br/>vorhanden?}
    Q3{Datenmenge<br/>oder Workload<br/>groß?}
    Q4{Multi-Writer-<br/>Aktiv-Aktiv<br/>zwingend?}
    Q5{Strenge PITR-<br/>Anforderung?}

    PAF[pg_auto_failover<br/>2 Daten + 1 Monitor]
    PAT[Patroni + etcd<br/>2-3 Daten + 3 etcd]
    CNPG[CloudNativePG 1.28+]
    PXC[Percona XtraDB Cluster<br/>3 Nodes + ProxySQL]
    GAL[MariaDB Galera<br/>2 + garbd]

    START --> Q1
    Q1 -->|Ja| Q4
    Q1 -->|Nein| Q2
    Q2 -->|Ja| CNPG
    Q2 -->|Nein| Q3
    Q3 -->|Klein/Mittel| PAF
    Q3 -->|Groß| PAT
    Q4 -->|Nein| Q5
    Q5 -->|Ja| CNPG
    Q5 -->|Nein| PXC
    Q4 -->|Ja, Aktiv-Aktiv echt nötig| GAL

    classDef pg fill:#336791,stroke:#1a2f48,stroke-width:2px,color:#ffffff
    classDef galera fill:#c0765c,stroke:#7a3e2a,stroke-width:2px,color:#ffffff
    classDef decision fill:#fff,stroke:#000,stroke-width:1px,color:#000
    class PAF,PAT,CNPG pg
    class PXC,GAL galera
    class START,Q1,Q2,Q3,Q4,Q5 decision
```

### Homelab-Empfehlung

**Setup: 2 PostgreSQL-Nodes + 1 Witness mit pg_auto_failover**

- 3 VMs/Bare-Metal-Maschinen mit deinem bevorzugten OS.
- PostgreSQL 17 auf allen, latest Minor.
- Node A: `pg_autoctl create postgres --monitor ...` (wird Primary).
- Node B: `pg_autoctl create postgres --monitor ...` (wird Secondary).
- Node C (klein, 1 vCPU/2 GB reicht): `pg_autoctl create monitor`.
- App-Connection: libpq Multi-Host mit `target_session_attrs=read-write` — Failover-Probe Driver-seitig (kein HAProxy nötig).
- Backup: **Barman 3.18** auf einer vierten Maschine (oder einem NAS). `archive_command = 'barman-wal-archive backup-host my-cluster %p'`, täglicher Backup-Job per Cron auf Standby.
- Monitoring: `postgres_exporter` auf jedem Node → Grafana.

**Warum nicht Patroni?** Braucht 3-Knoten-etcd — mehr Cluster-Software als Daten.

**Warum nicht CloudNativePG?** Setzt K8s voraus, das im Homelab eigene Komplexität bringt.

**Warum nicht Galera?** Du tauschst Patroni-Komplexität gegen App-Retry-Komplexität und PITR-Schmerzen. Lohnt sich für Homelab selten.

### Professioneller Einsatz, Bare-Metal/VM

**Setup: 3 PostgreSQL-Nodes mit Patroni + dediziertes 3-Knoten-etcd**

- Drei Postgres-Nodes als VMs in unterschiedlichen Failure-Domains (Racks, Availability Zones).
- Dediziertes etcd-Cluster (3 Knoten, eigene VMs, schnelle Disks).
- Patroni mit `failsafe_mode: true`, `synchronous_mode: on`, `synchronous_mode_strict: on` (nur bei strenger Durability — sonst `false`), `wal_log_hints: on`.
- HAProxy (HA-Paar) mit Patroni REST API Health-Checks.
- PgBouncer als Connection-Pool auf jedem App-Server oder zentralisiert.
- Barman 3.18 oder WAL-G (S3) für Backup. WAL-Archivierung kontinuierlich, Voll-Backup täglich von Standby.
- Monitoring: Prometheus + Grafana mit postgres_exporter, etcd-Metrics.
- **Auto-Failover aktiv, aber `primary_start_timeout: 300` setzen** — kurze Glitches überleben.

### Professioneller Einsatz, Kubernetes

**Setup: CloudNativePG 1.28+ mit 3 Instances + Quorum-Failover**

- CNPG Operator via Helm oder Manifest.
- `Cluster` CR mit `instances: 3`, Anti-Affinity zwischen Pods.
- Storage: lokale PVs (Local Path Provisioner / OpenEBS LocalPV) für sync replication. Kein NFS/Ceph mit hoher Latenz.
- Synchronous Replication via `.spec.postgresql.synchronous` (Quorum-basiert, FailoverQuorum-CRD).
- Backup: Native CNPG Volume Snapshots + Barman Cloud Plugin → S3 (MinIO/Ceph falls on-prem).
- App-Connection: `cluster-rw.namespace.svc` (Primary), `cluster-ro.namespace.svc` (Replicas), `cluster-r.namespace.svc` (alle).
- Pooling: CNPG `Pooler` CRD (PgBouncer-Wrapper).
- Manuelle Promotion bei Bedarf: `kubectl cnpg promote <cluster> <pod>`.

### MariaDB/Galera-Empfehlung (wenn unbedingt)

**Setup: 3 PXC-Nodes + ProxySQL + ein Reservepfad**

- 3 Percona-XtraDB-Cluster-Nodes (oder MariaDB-Galera) in unterschiedlichen Failure-Domains.
- ProxySQL als HA-Paar zwischen App und Cluster.
- `innodb_flush_log_at_trx_commit=1` (NICHT 0, NICHT 2 — Jepsen-2026-Empfehlung).
- `wsrep_sync_wait=1` für kritische Read-Sessions via Pool-Init.
- Single-Writer-Pattern in ProxySQL-Rules (Schreib-Hostgroup hat nur einen Node, andere nur als Failover).
- DDL ausschließlich via `pt-online-schema-change` in geplanten Maintenance-Windows.
- App-seitige Retry-Logic auf SQLSTATE 40001/Error 1213 in _jeder_ schreibenden Methode.
- Monitoring: `wsrep_flow_control_paused_ns`, `wsrep_local_recv_queue_avg`, `wsrep_local_bf_aborts`, `wsrep_cluster_size`, `wsrep_cluster_status`.
- GCache groß genug: mindestens 24h Write-Volume.

### Schwellenwerte, die Empfehlung ändern

| Schwelle                                      | Konsequenz                                                                                                 |
| --------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| **Datenmenge >100 GB und wachsend**           | Patroni + etcd oder CNPG statt pg_auto_failover                                                            |
| **Strenge RPO=0-Anforderung**                 | 3+ Knoten mit Quorum-Sync, `synchronous_mode_strict: on`, dokumentierte Restbleibrisiken (siehe Wang 2024) |
| **Multi-Region**                              | CloudNativePG Replica Cluster oder EDB Postgres Distributed (PGD) evaluieren                               |
| **K8s bereits vorhanden**                     | Standalone-Empfehlung kippen, CNPG nehmen                                                                  |
| **>3 BFAs pro Stunde bei Galera**             | Single-Writer aggressiver durchsetzen, Hot-Row-Pattern beheben                                             |
| **`wsrep_flow_control_paused` >0.05 über 1h** | Cluster-Capacity-Problem, Node hinzufügen oder Worst-Performer ausmustern                                  |
| **>2 ungeplante Failover/Monat**              | Patroni-Timing-Tuning, ggf. zu CNPG migrieren                                                              |
| **>100ms Lag p99 auf Async-Replicas**         | Sync schalten oder Read-Routing überdenken                                                                 |
| **pgBackRest-Fork mit Foundation-Support**    | Backup-Empfehlung neu evaluieren (Stand Mai 2026: noch nicht existent)                                     |

### Was Hype ist, was erprobt, was tot

| Reif & langlebig                 | Aktuell heiß                        | Tot / vermeiden                                  |
| -------------------------------- | ----------------------------------- | ------------------------------------------------ |
| Patroni (seit ~2016)             | CloudNativePG (CNCF)                | Stolon                                           |
| PostgreSQL Streaming Replication | pgcat (modern)                      | pgBackRest für Neuprojekte (seit 04/26)          |
| Barman / WAL-G                   | EDB PGD (kommerziell)               | repmgr+barman für Greenfield                     |
| HAProxy + Patroni REST           | OAuth in PG 18                      | recovery.conf (seit PG 12 weg)                   |
| PgBouncer (Transaction Pool)     | uuidv7() Migration-Welle            | Stolon-Tutorials                                 |
| pg_auto_failover (langsam)       | Patroni RAFT ohne etcd (deprecated) | MD5-Auth (PG 18 deprecated)                      |
| ProxySQL für PXC                 | mariadb-operator                    | MaxScale für kommerzielle Use Cases (BSL-Lizenz) |
| pt-online-schema-change          | gh-ost                              | direktes ALTER TABLE auf Galera                  |

### Stage-basierte Migration

**Stage 1 (heute, niedrige Komplexität):**

- Bestehenden Setup-Inventar überprüfen.
- Backups: pgBackRest-Bestand → Migrationsplan zu Barman/WAL-G bis Q4/2026.
- Repmgr-Bestand → Migrationsplan zu Patroni oder CNPG.
- Bei Galera: `innodb_flush_log_at_trx_commit=1` durchsetzen, App-Retry auf 1213/40001 auditieren.

**Stage 2 (mittlere Komplexität):**

- Monatlicher Switchover-Test in Production-Pendant.
- HAProxy + REST-API Health-Checks für Postgres etablieren.
- Connection-Pool-Probing aktivieren (`keepalive`, `max-lifetime`).
- Chaos-Test: `kill -9` auf Primary außerhalb Wartungsfenster, Failover-Latency messen.

**Stage 3 (strategisch):**

- Wenn Postgres die Wahl: CloudNativePG 1.28+ auf K8s mit Quorum-Failover, Volume Snapshots, Barman Cloud.
- Wenn Galera die Wahl: PXC mit ProxySQL, DDL-Pipelines über pt-osc automatisieren.

### Konkrete erste Schritte für ein Greenfield-Projekt

1. **Heute:** Test-VM mit PG 17 + pg_auto_failover 2.2. Quickstart: `https://pg-auto-failover.readthedocs.io/en/main/quickstart.html`.
2. **Diese Woche:** `pg_autoctl perform switchover` testen, Connection-Pool-Verhalten beobachten.
3. **Nächste Woche:** Barman 3.18 oder WAL-G aufsetzen, WAL-Archivierung + täglicher Backup-Job. **Restore üben** — ein nicht-getestetes Backup ist kein Backup.
4. **Mittelfristig:** Grafana-Dashboards für `pg_stat_replication` (write_lag/flush_lag/replay_lag), Patroni-State-Metriken, Barman Backup Age.
5. **Bei Wachstum:** Migration zu Patroni mit echtem etcd-Cluster oder K8s mit CloudNativePG.

---

## Caveats und Quellenqualität

### Was möglicherweise outdated oder schwach belegt ist

- **PostgreSQL 18 vs 17:** Empfehlung für PG 17 ist konservative Risikoabwägung, keine absolute Aussage über PG 18. Wer Pre-Production-Tests fahren kann, kann PG 18.3 prüfen.
- **pgBackRest-Lage ist im Fluss:** Stand Mai 2026 ist David Steele nicht mehr Maintainer; Community-Fork unter neuem Namen plausibel, aber noch nicht existent. Bestand kann weiter betrieben werden; bis Q4/2026 Migrationsplan haben.
- **pg_auto_failover Maintenance:** „On a voluntary basis"-Wording in der Doku. Bekommt PG-Version-Updates, aber keine großen neuen Features. Für „klein und stabil"-Setups okay; für strategische Wetten vorsichtig sein.
- **Witness mit Quorum kontrovers:** Manche HA-Puristen lehnen pg_auto_failover-Ansatz ab, weil einzelner Monitor != verteilter Consensus. Formal korrekt — für 2 Daten-Knoten pragmatischstes Design.
- **Aphyr MariaDB-Galera-Bericht (2015):** Versionen veraltet (pre-Galera-4). Die _Befundklassen_ sind aber durch Kingsbury 2026 (Galera Cluster 12.1.2) bestätigt.
- **Bin Wangs Patroni-Tests:** Einzelner Test-Run auf k3s/Vagrant. Read-Committed-Violation „hard to trigger" — Wang selbst sagt „I'm not sure yet what exactly triggered it." Kein Beweis, dass jeder Patroni-Cluster betroffen ist, sondern dokumentierter Existenzbeweis.
- **CloudNativePG 1.28.0** (9. Dezember 2025) ist neu. Quorum-Failover-Feature erst kurz im Production-Use.
- **HAProxy + REST-API-Health-Check-Timing:** Je nach Netzwerk-Latenz 5–30s Failover-Detection-Latenz. Reduzierbar mit `inter 1s fall 2`, aber zu aggressiv = falsche Failovers.
- **`wsrep_retry_autocommit`-Detail:** Funktioniert nur für Text-Protocol-Autocommit. Apps mit PreparedStatements müssen zwingend selbst retryen. Wird in Galera-Doku unterbetont.
- **Empirische Failover-Häufigkeit:** Schwer Provider-übergreifend zu vergleichen. GitLab/Zalando-Reports sind die besten öffentlichen Datenpunkte, spiegeln aber nicht jeden Workload wider.
- **„Manuelles Switchover bei kurzem Maintenance-Window"** ist belegbar eine sinnvolle Wahl, umgeht alle aktiven Auto-Failover-Pathologien. Funktioniert nicht bei totalem Hardware-Ausfall ohne Bereitschaft. Trade-off explizit kommunizieren.

### Quellen-Qualitätsbewertung

- **Primary, peer-reviewed:** Jepsen-Reports (Kingsbury 2026, 2020), Patroni-Docs/Release-Notes, PostgreSQL-Docs, MariaDB-Bugtracker (MDEV-Tickets), CNCF-Records.
- **Primary, single-author:** Bin Wang (öffentlicher Code, reproduzierbar), Art van Scheppingen (langjähriger MySQL-DBA), Stephane Combaudon (Percona), Gabriele Bartolini (CloudNativePG Co-Founder — leicht marketingnah, aber konsistent mit unabhängigen Quellen).
- **Anekdotisch:** Einzelne Blog-Posts, HackerNews/Reddit, Forum-Threads — sparsam zitiert.
- **Vendor-Marketing:** MariaDB-Doku enthält bekanntermaßen irreführende Aussagen („no replica lag and no lost transactions") — Jepsen-Report 2026 widerlegt dies explizit.

---

## Quellen

### PostgreSQL und Tools

- PostgreSQL Documentation: `https://www.postgresql.org/docs/current/`
- PostgreSQL 18 Release Notes: `https://www.postgresql.org/docs/release/18.0/`
- Patroni Documentation: `https://patroni.readthedocs.io/`
- Patroni failsafe_mode: `https://patroni.readthedocs.io/en/latest/dcs_failsafe_mode.html`
- Patroni Replication Modes: `https://patroni.readthedocs.io/en/latest/replication_modes.html`
- pg_auto_failover: `https://pg-auto-failover.readthedocs.io/` und `https://github.com/hapostgres/pg_auto_failover`
- repmgr: `https://www.repmgr.org/docs/current/` und `https://github.com/EnterpriseDB/repmgr`
- CloudNativePG: `https://cloudnative-pg.io/`
- CloudNativePG CNCF: `https://www.cncf.io/projects/cloudnativepg/`
- CloudNativePG 2025 Review: `https://www.gabrielebartolini.it/articles/2025/12/cloudnativepg-in-2025-cncf-sandbox-postgresql-18-and-a-new-era-for-extensions/`
- pg_prewarm Doku: `https://www.postgresql.org/docs/current/pgprewarm.html`
- Crunchy Sync Replication: `https://www.crunchydata.com/blog/synchronous-replication-in-postgresql`

### Backup-Tools

- Barman: `https://pgbarman.org/` und `https://github.com/EnterpriseDB/barman`
- WAL-G: `https://github.com/wal-g/wal-g`
- pgBackRest Obituary (27.04.2026): `https://thebuild.com/blog/2026/04/27/notice-of-obsolescence/`
- „After pgBackRest" Christophe Pettus: `https://thebuild.com/blog/2026/04/30/after-pgbackrest/`
- pgBackRest Archive: `https://percona.community/blog/2026/04/28/pgbackrest-is-archived-what-now/`

### MariaDB / Galera / Percona XtraDB Cluster

- Galera Documentation: `https://galeracluster.com/library/documentation/`
- MariaDB Galera Known Limitations: `https://mariadb.com/docs/galera-cluster/reference/mariadb-galera-cluster-known-limitations`
- Percona XtraDB Cluster Docs: `https://docs.percona.com/percona-xtradb-cluster/8.0/`
- mariadb-operator: `https://github.com/mariadb-operator/mariadb-operator`
- Percona Operator for PXC: `https://docs.percona.com/percona-operator-for-mysql/pxc/`
- ProxySQL + Galera: `https://proxysql.com/documentation/galera-configuration/`

### Jepsen-Reports

- Jepsen MariaDB Galera Cluster 12.1.2 (16.03.2026): `https://jepsen.io/analyses/mariadb-galera-cluster-12.1.2`
- Aphyr „Call Me Maybe: MariaDB Galera Cluster" (2015): `https://aphyr.com/posts/327-jepsen-mariadb-galera-cluster`
- Aphyr „Jepsen: Percona XtraDB Cluster" (2015): `https://aphyr.com/posts/328-jepsen-percona-xtradb-cluster`
- Percona-Clarification (Tkachenko 2015): `https://www.percona.com/blog/2015/09/17/clarification-call-maybe-mariadb-galera-cluster/`
- Jepsen PostgreSQL 12.3 (2020): `https://jepsen.io/analyses/postgresql-12.3`
- Jepsen etcd 3.4.3 (Feb 2020): `https://jepsen.io/analyses/etcd-3.4.3`
- Bin Wang „Jepsen Test on Patroni" (12/2024): `https://www.binwang.me/2024-12-02-PostgreSQL-High-Availability-Solutions-Part-1.html`

### Postmortems und Praxisberichte

- GitLab Patroni Postmortem: `https://gitlab.com/gitlab-com/gl-infra/infrastructure/-/issues/9679`
- Art van Scheppingen Galera SST (2019): `https://mysqlquicksand.wordpress.com/2019/09/27/putting-galera-sst-compression-on-the-benchmark/`
- Percona Multi-node Conflict Metrics: `https://www.percona.com/blog/understanding-multi-node-writing-conflict-metrics-in-percona-xtradb-cluster-and-galera/`
- pgstef (Stefan Fercot) Patroni + pgBackRest: `https://pgstef.github.io/talks/en/20251022_PGConfEU_Patroni-and-pgBackRest.pdf`
- Patroni und pgBackRest kombiniert: `https://pgstef.github.io/2022/07/12/patroni_and_pgbackrest_combined.html`

### Issues/Bugs erwähnt

- Patroni #2625 (failsafe_mode): `https://github.com/patroni/patroni/issues/2625`
- Patroni #2868 (failover/ttl): `https://github.com/patroni/patroni/issues/2868`
- Patroni #3194 (sync_mode_strict): `https://github.com/patroni/patroni/issues/3194`
- CloudNativePG #6091 (failoverDelay): `https://github.com/cloudnative-pg/cloudnative-pg/issues/6091`
- CloudNativePG #6154 (Failover latency): `https://github.com/cloudnative-pg/cloudnative-pg/issues/6154`
- ProxySQL #1174 (Retry deadlocks): `https://github.com/sysown/proxysql/issues/1174`
- ProxySQL #1976 (Deadlock wsrep): `https://github.com/sysown/proxysql/issues/1976`
- HikariCP #1667, #1075: GitHub
- Mydumper #253 (wsrep_sync_wait deadlock): `https://github.com/mydumper/mydumper/issues/253`

### Theorie-Hintergrund

- Viotti & Vukolic „Consistency in Non-Transactional Distributed Storage Systems" (2016): `https://arxiv.org/abs/1512.00168`
- Berenson et al. „A Critique of ANSI SQL Isolation Levels" (1995): SIGMOD Record
