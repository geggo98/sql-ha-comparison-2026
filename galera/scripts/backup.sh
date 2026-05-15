#!/usr/bin/env bash
# Voll-Backup mit mariabackup auf einem nicht-writer-Node (node2 by default).
# Binlogs werden mitkopiert -> erleichtert die PITR-Wiederherstellung.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

NODE="${1:-node2}"
TS="$(date -u +'%Y%m%dT%H%M%SZ')"
BACKUP_DIR="/backup/full-${TS}"

echo "Backup von ${NODE} -> ${BACKUP_DIR}"
dc exec -T "${NODE}" bash -c "
    set -euo pipefail
    mkdir -p '${BACKUP_DIR}'
    mariabackup --backup \
        --target-dir='${BACKUP_DIR}' \
        --user=root \
        --password='${ROOT_PW}' \
        --host=127.0.0.1
    # Binlogs mitsichern (fuer PITR)
    mkdir -p '${BACKUP_DIR}/binlogs'
    cp -p /var/lib/mysql/mysql-bin.* '${BACKUP_DIR}/binlogs/' 2>/dev/null || true
    echo \"Backup-Footprint:\"
    du -sh '${BACKUP_DIR}'
"
echo
echo "Liste aller Backups:"
"${HERE}/list-backups.sh"
