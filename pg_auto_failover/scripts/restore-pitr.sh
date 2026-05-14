#!/usr/bin/env bash
# PITR-Drill: stellt das letzte Backup in einen ephemeren Container.
#
# Usage:
#   ./restore-pitr.sh "2026-05-13 21:45:00"
#   ./restore-pitr.sh latest

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

TARGET="${1:-latest}"
RESTORE_NAME="pg-ha-pgaf-restore"
RESTORE_DIR="/tmp/pg-ha-pgaf-restore"

docker rm -f "${RESTORE_NAME}" 2>/dev/null || true

dc exec -T barman bash -c "rm -rf ${RESTORE_DIR} && mkdir -p ${RESTORE_DIR} && chown barman:barman ${RESTORE_DIR}"

if [[ "${TARGET}" == "latest" ]]; then
    dc exec -T barman su -s /bin/bash barman -c \
        "barman recover pgaf-demo latest ${RESTORE_DIR}"
else
    dc exec -T barman su -s /bin/bash barman -c \
        "barman recover --target-time \"${TARGET}\" pgaf-demo latest ${RESTORE_DIR}"
fi

docker run -d --rm \
    --name "${RESTORE_NAME}" \
    --network "${NET_NAME}" \
    -v "pg-ha-pgaf_barman-data:/var/lib/barman:ro" \
    -p 54398:5432 \
    --user 0:0 \
    postgres:17 \
    bash -c "cp -a ${RESTORE_DIR} /tmp/restored && chown -R postgres:postgres /tmp/restored && su postgres -c '/usr/lib/postgresql/17/bin/postgres -D /tmp/restored'"

echo
echo "Recovery-Container ${RESTORE_NAME} laeuft auf host port 54398."
echo "Probiere:"
echo "  psql 'host=localhost port=54398 user=postgres dbname=appdb sslmode=disable' -c 'select count(*), max(ts) from demo'"
echo
echo "Aufraeumen mit:  docker rm -f ${RESTORE_NAME}"
