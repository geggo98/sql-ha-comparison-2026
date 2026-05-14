#!/usr/bin/env bash
# Trennt einen Knoten vom Netzwerk (oder verbindet ihn wieder).
#
# Usage:
#   ./partition.sh disconnect pg1
#   ./partition.sh connect    pg1
#   ./partition.sh disconnect etcd2
#   ./partition.sh status
#
# Tipp: nach einem disconnect den Status mit patronictl beobachten - Patroni
# demoted den abgeschnittenen Primary (in failsafe_mode kann er stehen bleiben,
# wenn beide DB-Replicas trotzdem fuer ihn erreichbar sind).

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

ACTION="${1:-status}"
NODE="${2:-}"

case "${ACTION}" in
    disconnect)
        [[ -n "${NODE}" ]] || { echo "Knoten-Name fehlt"; exit 1; }
        echo "Trenne ${NODE} von ${NET_NAME}"
        docker network disconnect "${NET_NAME}" "pg-ha-patroni-${NODE}"
        ;;
    connect)
        [[ -n "${NODE}" ]] || { echo "Knoten-Name fehlt"; exit 1; }
        echo "Verbinde ${NODE} wieder mit ${NET_NAME}"
        docker network connect "${NET_NAME}" "pg-ha-patroni-${NODE}"
        ;;
    status)
        docker network inspect "${NET_NAME}" \
            --format '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{"\n"}}{{end}}'
        ;;
    *)
        echo "unbekannte Aktion: ${ACTION}"; exit 2;;
esac
