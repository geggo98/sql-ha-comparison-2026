#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_DIR="$(cd "${HERE}/.." && pwd)"
NODES=(node1 node2)
NET_NAME="pg-ha-pgaf-net"

dc() {
    docker compose -f "${COMPOSE_DIR}/docker-compose.yml" "$@"
}

# liefert den Container-Namen des aktuellen Primary
current_primary() {
    for n in "${NODES[@]}"; do
        local rec
        rec="$(dc exec -T "${n}" psql -tAc 'select pg_is_in_recovery()' 2>/dev/null || true)"
        if [[ "${rec}" == "f" ]]; then
            echo "${n}"
            return 0
        fi
    done
    echo ""
}

pgaf_show_state() {
    dc exec -T monitor pg_autoctl show state --pgdata "${PGDATA_MONITOR:-/var/lib/postgresql/data/pgdata}" 2>&1 || true
}

pgaf_show_events() {
    local count="${1:-15}"
    dc exec -T monitor pg_autoctl show events --pgdata "${PGDATA_MONITOR:-/var/lib/postgresql/data/pgdata}" --count "${count}" 2>&1 || true
}
