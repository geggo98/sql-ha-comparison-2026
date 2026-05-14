#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

ACTION="${1:-status}"
NODE="${2:-}"

case "${ACTION}" in
    disconnect)
        [[ -n "${NODE}" ]] || { echo "Knoten-Name (monitor|node1|node2) fehlt"; exit 1; }
        echo "Trenne ${NODE} von ${NET_NAME}"
        docker network disconnect "${NET_NAME}" "pg-ha-pgaf-${NODE}"
        ;;
    connect)
        [[ -n "${NODE}" ]] || { echo "Knoten-Name fehlt"; exit 1; }
        docker network connect "${NET_NAME}" "pg-ha-pgaf-${NODE}"
        ;;
    status)
        docker network inspect "${NET_NAME}" \
            --format '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{"\n"}}{{end}}'
        ;;
    *)
        echo "unbekannte Aktion: ${ACTION}"; exit 2;;
esac
