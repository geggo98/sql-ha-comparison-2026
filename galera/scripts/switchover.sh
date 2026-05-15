#!/usr/bin/env bash
# Geplante Wartung: Writer-Node aus dem rw_pool nehmen via wsrep_desync.
# HAProxys clustercheck wird daraufhin HTTP 503 antworten (wsrep_local_state != 4),
# der Writer wechselt auf den backup-Server. Nach der Wartung wieder zurueckholen.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

ACTION="${1:-out}"
NODE="${2:-node1}"

case "${ACTION}" in
out)
	echo "Setze wsrep_desync=ON auf ${NODE} (HAProxy wird ihn aus rw_pool nehmen)"
	dc exec -T "${NODE}" mariadb -uroot -p"${ROOT_PW}" \
		-e "SET GLOBAL wsrep_desync = ON;"
	sleep 3
	echo "Aktueller HAProxy-Writer: $(current_writer)"
	;;
in)
	echo "Setze wsrep_desync=OFF auf ${NODE}"
	dc exec -T "${NODE}" mariadb -uroot -p"${ROOT_PW}" \
		-e "SET GLOBAL wsrep_desync = OFF;"
	sleep 3
	echo "Aktueller HAProxy-Writer: $(current_writer)"
	;;
*)
	cat <<EOF
Usage:
  ./switchover.sh out [node1|node2]   # Node aus rw_pool nehmen
  ./switchover.sh in  [node1|node2]   # Node wieder ins rw_pool zurueck
EOF
	exit 2
	;;
esac
