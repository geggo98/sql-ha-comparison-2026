#!/usr/bin/env bash
# Killt 1, 2 oder 3 etcd-Knoten. Demonstriert das failsafe_mode-Verhalten von Patroni.
#
# Beobachtung:
#   1 Knoten weg  -> Cluster weiter ok (Quorum mit 2/3)
#   2 Knoten weg  -> kein etcd-Quorum mehr; failsafe_mode haelt den Primary,
#                    solange er alle Replicas direkt erreicht.
#   3 Knoten weg  -> Patroni demoted den Primary nach loop_wait/ttl.
#
# Usage:
#   ./kill-etcd.sh 1            -> killt 1 etcd-Knoten (etcd2)
#   ./kill-etcd.sh 2            -> killt 2 etcd-Knoten (etcd2,etcd3)
#   ./kill-etcd.sh 3            -> killt alle 3
#   ./kill-etcd.sh restart-all  -> restartet alle etcd-Knoten

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

ACTION="${1:?usage: kill-etcd.sh <1|2|3|restart-all>}"

case "${ACTION}" in
    1)
        docker kill -s KILL pg-ha-patroni-etcd2 >/dev/null
        echo "etcd2 gekillt"
        ;;
    2)
        docker kill -s KILL pg-ha-patroni-etcd2 pg-ha-patroni-etcd3 >/dev/null
        echo "etcd2 und etcd3 gekillt"
        ;;
    3)
        docker kill -s KILL pg-ha-patroni-etcd1 pg-ha-patroni-etcd2 pg-ha-patroni-etcd3 >/dev/null
        echo "alle etcd-Knoten gekillt"
        ;;
    restart-all)
        dc start etcd1 etcd2 etcd3
        echo "etcd-Knoten neu gestartet"
        ;;
    *)
        echo "unbekannt: ${ACTION}"; exit 2;;
esac

echo
echo "Status (10s warten, dann patronictl):"
sleep 10
patronictl_list || true
