#!/usr/bin/env bash
# Shared helpers. Source this from other scripts.

set -euo pipefail

# Project root - always relative to this file's location
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_DIR="$(cd "${HERE}/.." && pwd)"
PROJECT_NAME="pg-ha-patroni"
PG_NODES=(pg1 pg2 pg3)
ETCD_NODES=(etcd1 etcd2 etcd3)

dc() {
    docker compose -f "${COMPOSE_DIR}/docker-compose.yml" "$@"
}

# Liefert den aktuellen Patroni-Leader (Container-Name), oder leeren String wenn keiner.
current_leader() {
    for n in "${PG_NODES[@]}"; do
        # Patroni-REST /primary antwortet nur am aktuellen Leader mit HTTP 200
        if dc exec -T "${n}" curl -fsS http://localhost:8008/primary >/dev/null 2>&1; then
            echo "${n}"
            return 0
        fi
    done
    echo ""
}

# Liefert eine laufende Replica
current_replica() {
    for n in "${PG_NODES[@]}"; do
        if dc exec -T "${n}" curl -fsS http://localhost:8008/replica >/dev/null 2>&1; then
            echo "${n}"
            return 0
        fi
    done
    echo ""
}

# Pretty Patroni-Cluster-Status
patronictl_list() {
    dc exec -T pg1 patronictl -c /etc/patroni.yml list 2>/dev/null \
        || dc exec -T pg2 patronictl -c /etc/patroni.yml list 2>/dev/null \
        || dc exec -T pg3 patronictl -c /etc/patroni.yml list 2>/dev/null \
        || echo "(kein Patroni-Node antwortet)"
}

NET_NAME="pg-ha-patroni-net"
