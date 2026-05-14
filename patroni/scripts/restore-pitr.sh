#!/usr/bin/env bash
# PITR-Drill: stellt ein Backup in einen ephemeren PG-Container wieder her
# und spielt WAL bis zum gewuenschten Zeitpunkt ein.
# Der Live-Cluster bleibt unangetastet.
#
# Usage:
#   ./restore-pitr.sh "2026-05-13 21:45:00"
#   ./restore-pitr.sh latest             -> bis Ende des letzten Backups

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

TARGET="${1:-latest}"
RESTORE_NAME="pg-ha-patroni-restore"
RESTORE_DIR="/tmp/pg-ha-patroni-restore"

echo "Aufraeumen falls vorhanden ..."
docker rm -f "${RESTORE_NAME}" 2>/dev/null || true

echo "Recovery-Verzeichnis im Barman-Container anlegen ..."
dc exec -T barman bash -c "rm -rf ${RESTORE_DIR} && mkdir -p ${RESTORE_DIR} && chown barman:barman ${RESTORE_DIR}"

if [[ "${TARGET}" == "latest" ]]; then
    echo "Recovery: bis Ende des letzten Backups (kein WAL-Replay-Target)"
    dc exec -T barman su -s /bin/bash barman -c \
        "barman recover pg-demo latest ${RESTORE_DIR}"
else
    echo "Recovery: bis Ziel-Zeit ${TARGET}"
    dc exec -T barman su -s /bin/bash barman -c \
        "barman recover --target-time \"${TARGET}\" pg-demo latest ${RESTORE_DIR}"
fi

echo
echo "PGDATA liegt unter dem Barman-Volume in ${RESTORE_DIR}."
echo
echo "Starte ephemere PG-17-Instanz, mountet das wiederhergestellte PGDATA ..."
docker run -d --rm \
    --name "${RESTORE_NAME}" \
    --network "${NET_NAME}" \
    -v "pg-ha-patroni_barman-data:/var/lib/barman:ro" \
    --user 0:0 \
    -p 54399:5432 \
    postgres:17 \
    bash -c "cp -a ${RESTORE_DIR} /tmp/restored && chown -R postgres:postgres /tmp/restored && su postgres -c '/usr/lib/postgresql/17/bin/postgres -D /tmp/restored'"

echo
echo "Container ${RESTORE_NAME} laeuft auf host port 54399."
echo "Probiere:"
echo "  psql 'host=localhost port=54399 user=postgres dbname=appdb sslmode=disable' -c 'select count(*), max(ts) from demo'"
echo
echo "Aufraeumen mit:  docker rm -f ${RESTORE_NAME}"
