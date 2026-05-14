#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
docker rm -f pg-ha-pgaf-restore 2>/dev/null || true
dc down -v --remove-orphans
echo "pg_auto_failover-Demo aufgeraeumt."
