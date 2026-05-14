#!/usr/bin/env bash
# pg_auto_failover-Bootstrap. Unterscheidet Monitor vs. Daten-Node ueber
# PG_AUTOCTL_ROLE.

set -euo pipefail

: "${PG_AUTOCTL_ROLE:?PG_AUTOCTL_ROLE muss monitor|node sein}"
: "${PGDATA:?PGDATA muss gesetzt sein}"
: "${PG_AUTOCTL_NAME:?PG_AUTOCTL_NAME muss gesetzt sein}"
: "${PG_AUTOCTL_HOSTNAME:?PG_AUTOCTL_HOSTNAME muss gesetzt sein}"

mkdir -p "$(dirname "${PGDATA}")"
chmod 0700 "$(dirname "${PGDATA}")"
mkdir -p "${PGDATA}"
chmod 0700 "${PGDATA}"

bootstrap_done() {
    [[ -f "${PGDATA}/postgresql.conf" ]]
}

setup_demo_objects() {
    # Poll bis Primary; wenn nach 60s noch Replica -> ueberspringen.
    local deadline=$(( $(date +%s) + 60 ))
    while (( $(date +%s) < deadline )); do
        REC=$(psql -h /var/run/postgresql -U postgres -tAc 'select pg_is_in_recovery()' 2>/dev/null || echo "t")
        if [[ "${REC}" == "f" ]]; then
            break
        fi
        sleep 2
    done
    if [[ "${REC:-t}" != "f" ]]; then
        echo "[pgaf-entrypoint] Knoten ist nach 60s noch Replica - ueberspringe DDL"
        return 0
    fi
    echo "[pgaf-entrypoint] Knoten ist Primary - erstelle Demo-Objekte"
    psql -h /var/run/postgresql -U postgres -v ON_ERROR_STOP=1 <<'SQL'
do $$ begin
    if not exists (select 1 from pg_roles where rolname='app') then
        create role app login password 'app' createdb;
    end if;
    if not exists (select 1 from pg_roles where rolname='barman') then
        create role barman login superuser password 'barmanpw';
    end if;
    if not exists (select 1 from pg_roles where rolname='streaming_barman') then
        create role streaming_barman login replication password 'barmanpw';
    end if;
end $$;
SQL
    psql -h /var/run/postgresql -U postgres -tAc \
        "select 1 from pg_database where datname='appdb'" | grep -q 1 \
        || psql -h /var/run/postgresql -U postgres -c "create database appdb owner app"
    psql -h /var/run/postgresql -U postgres -d appdb -c "create extension if not exists pg_stat_statements" || true
    psql -h /var/run/postgresql -U postgres -d appdb -c "grant all privileges on schema public to app" || true
}

extend_hba() {
    # pg_autoctl rewrites pg_hba.conf on state changes, aber unsere "non-auto"
    # Zeilen bleiben erhalten, weil pg_autoctl nur seine eigenen Zeilen verwaltet.
    HBA="${PGDATA}/pg_hba.conf"
    if ! grep -q '## pg-ha-demo' "${HBA}"; then
        cat >> "${HBA}" <<'EOF'
## pg-ha-demo: trust LAN (Demo only - nicht in Production)
host all all 0.0.0.0/0 trust
host all all ::0/0 trust
host replication all 0.0.0.0/0 trust
host replication all ::0/0 trust
EOF
    fi
    psql -h /var/run/postgresql -U postgres -c 'select pg_reload_conf()' 2>/dev/null || true
}

case "${PG_AUTOCTL_ROLE}" in
    monitor)
        if ! bootstrap_done; then
            echo "[pgaf-entrypoint] bootstrappe Monitor in ${PGDATA}"
            pg_autoctl create monitor \
                --pgdata "${PGDATA}" \
                --pgport 5432 \
                --hostname "${PG_AUTOCTL_HOSTNAME}" \
                --ssl-self-signed \
                --auth trust
        fi
        echo "[pgaf-entrypoint] starte pg_autoctl monitor"
        exec pg_autoctl run --pgdata "${PGDATA}"
        ;;
    node)
        : "${PG_AUTOCTL_MONITOR:?PG_AUTOCTL_MONITOR muss gesetzt sein}"
        if ! bootstrap_done; then
            echo "[pgaf-entrypoint] bootstrappe Datennode ${PG_AUTOCTL_NAME} in ${PGDATA}"
            # Auf Monitor warten
            deadline=$(( $(date +%s) + 60 ))
            until psql "${PG_AUTOCTL_MONITOR}" -tAc 'select 1' >/dev/null 2>&1; do
                if (( $(date +%s) > deadline )); then
                    echo "[pgaf-entrypoint] Monitor unerreichbar - breche bootstrap ab"
                    exit 1
                fi
                sleep 1
            done

            pg_autoctl create postgres \
                --pgdata "${PGDATA}" \
                --pgport 5432 \
                --hostname "${PG_AUTOCTL_HOSTNAME}" \
                --name "${PG_AUTOCTL_NAME}" \
                --monitor "${PG_AUTOCTL_MONITOR}" \
                --ssl-self-signed \
                --auth trust \
                --pg-hba-lan \
                --username postgres \
                --dbname appdb

            echo "[pgaf-entrypoint] setze Postgres-Parameter"
            pg_autoctl config set --pgdata "${PGDATA}" postgresql.parameters.wal_log_hints "on" || true
            pg_autoctl config set --pgdata "${PGDATA}" postgresql.parameters.max_wal_senders "10" || true
            pg_autoctl config set --pgdata "${PGDATA}" postgresql.parameters.max_replication_slots "10" || true
        fi

        # pg_autoctl run im Hintergrund, dann SQL-Setup; pg_autoctl uebernimmt die PID 1.
        echo "[pgaf-entrypoint] starte pg_autoctl run"
        pg_autoctl run --pgdata "${PGDATA}" &
        PGAF_PID=$!

        # Warten auf lokalen Socket
        for i in $(seq 1 60); do
            if pg_isready -h /var/run/postgresql -p 5432 >/dev/null 2>&1; then
                break
            fi
            sleep 1
        done

        setup_demo_objects || true
        extend_hba || true

        wait ${PGAF_PID}
        ;;
    *)
        echo "Unbekannte PG_AUTOCTL_ROLE=${PG_AUTOCTL_ROLE}"
        exit 2
        ;;
esac
