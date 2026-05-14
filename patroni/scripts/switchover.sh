#!/usr/bin/env bash
# Geplanter Switchover. Patroni waehlt sich einen Kandidaten oder du gibst einen vor.
#
# Usage:
#   ./switchover.sh                  -> Patroni waehlt automatisch
#   ./switchover.sh pg2              -> auf pg2

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

CANDIDATE="${1:-}"
LEADER="$(current_leader)"
if [[ -z "${LEADER}" ]]; then
    echo "Kein Leader sichtbar - Cluster nicht gesund?"
    exit 1
fi
echo "Aktueller Leader: ${LEADER}"

if [[ -n "${CANDIDATE}" ]]; then
    dc exec -T pg1 patronictl -c /etc/patroni.yml switchover \
        --master "${LEADER}" --candidate "${CANDIDATE}" --force
else
    dc exec -T pg1 patronictl -c /etc/patroni.yml switchover \
        --master "${LEADER}" --force
fi
echo
echo "Neuer Stand:"
patronictl_list
