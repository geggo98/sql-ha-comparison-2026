#!/usr/bin/env bash
# Toetet den aktuellen Primary hart (docker kill -SIGKILL). Patroni soll automatisch failovern.
#
# Usage:
#   ./kill-primary.sh           -> killt aktuellen Leader, dann return
#   ./kill-primary.sh --watch   -> killt + watcht patronictl list bis Ctrl-C

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

LEADER="$(current_leader)"
if [[ -z "${LEADER}" ]]; then
    echo "Kein Leader sichtbar."
    exit 1
fi

echo "Killing leader: pg-ha-patroni-${LEADER} (SIGKILL)"
docker kill -s KILL "pg-ha-patroni-${LEADER}" >/dev/null

if [[ "${1:-}" == "--watch" ]]; then
    echo
    echo "Watching patronictl list (Ctrl-C zum Abbrechen) ..."
    sleep 1
    exec watch -n 1 -- bash -c "docker compose -f \"${COMPOSE_DIR}/docker-compose.yml\" exec -T pg2 patronictl -c /etc/patroni.yml list 2>/dev/null || docker compose -f \"${COMPOSE_DIR}/docker-compose.yml\" exec -T pg3 patronictl -c /etc/patroni.yml list"
fi
