#!/usr/bin/env bash
# Stoppt + entfernt alle Container und Volumes (inkl. Backup-Volume).

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

# Falls ein Restore-Container noch laeuft
docker rm -f pg-ha-galera-restore 2>/dev/null || true

dc down -v --remove-orphans
echo "Galera-Demo aufgeraeumt."
