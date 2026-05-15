#!/usr/bin/env bash
# Trennt einen Knoten vom Galera-Netzwerk (oder verbindet ihn wieder).
# Mechanik identisch zum Patroni-Stack.
#
# Usage:
#   ./partition.sh disconnect node1
#   ./partition.sh connect    node1
#   ./partition.sh status

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

ACTION="${1:-status}"
NODE="${2:-}"

case "${ACTION}" in
disconnect)
	[[ -n ${NODE} ]] || {
		echo "Knoten-Name fehlt"
		exit 1
	}
	echo "Trenne ${NODE} von ${NET_NAME}"
	docker network disconnect "${NET_NAME}" "pg-ha-galera-${NODE}"
	;;
connect)
	[[ -n ${NODE} ]] || {
		echo "Knoten-Name fehlt"
		exit 1
	}
	echo "Verbinde ${NODE} wieder mit ${NET_NAME}"
	docker network connect "${NET_NAME}" "pg-ha-galera-${NODE}"
	;;
status)
	docker network inspect "${NET_NAME}" \
		--format '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{"\n"}}{{end}}'
	;;
*)
	echo "unbekannte Aktion: ${ACTION}"
	exit 2
	;;
esac
