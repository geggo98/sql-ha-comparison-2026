#!/usr/bin/env bash
# Toetet garbd (den Witness) hart.
#
# Effekt: Cluster bleibt aktuell verfuegbar (2 Daten-Nodes + 0 Witness),
# aber das Quorum ist auf 2/2 reduziert -> jeder weitere Node-Ausfall
# bringt den Cluster in Non-Primary-Status.
#
# Usage:
#   ./kill-garbd.sh             -> killt garbd
#   ./kill-garbd.sh restart     -> startet ihn wieder

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

case "${1:-kill}" in
kill)
	docker kill -s KILL pg-ha-galera-garbd >/dev/null
	echo "garbd gekillt. Quorum jetzt 2/2 - kein weiterer Ausfall mehr toleriert."
	;;
restart)
	dc start garbd
	echo "garbd wieder im Cluster."
	;;
*)
	echo "Usage: $0 [kill|restart]"
	exit 2
	;;
esac
