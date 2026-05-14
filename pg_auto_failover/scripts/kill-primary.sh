#!/usr/bin/env bash
# SIGKILL auf aktuellen Primary. pg_auto_failover-Monitor merkt das nach
# health-check-Intervall und befoerdert den Standby.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

PRIMARY="$(current_primary)"
if [[ -z "${PRIMARY}" ]]; then
    echo "Kein Primary sichtbar."; exit 1
fi
echo "Killing primary: pg-ha-pgaf-${PRIMARY}"
docker kill -s KILL "pg-ha-pgaf-${PRIMARY}" >/dev/null

if [[ "${1:-}" == "--watch" ]]; then
    exec watch -n 1 -- bash -c "docker compose -f \"${COMPOSE_DIR}/docker-compose.yml\" exec -T monitor pg_autoctl show state --pgdata /var/lib/postgresql/data/pgdata"
fi
