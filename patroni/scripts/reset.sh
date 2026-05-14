#!/usr/bin/env bash
# Stoppt + entfernt alle Container und Volumes.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

# Falls ein Recovery-Container noch laeuft
docker rm -f pg-ha-patroni-restore 2>/dev/null || true

dc down -v --remove-orphans
echo "Patroni-Demo aufgeraeumt."
