#!/usr/bin/env bash
# Killt den Monitor. Daten-Nodes laufen weiter, aber Failover ist nicht moeglich,
# bis der Monitor wieder hochkommt.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

ACTION="${1:-kill}"

case "${ACTION}" in
    kill)
        docker kill -s KILL pg-ha-pgaf-monitor >/dev/null
        echo "Monitor gekillt. DBs laufen weiter; Auto-Failover ist deaktiviert."
        echo
        echo "Probieren: 'uv run app write' am RW-Pool, dann 'docker kill pg-ha-pgaf-<primary>'"
        echo "         -> Writer sieht Down-Time, aber kein neuer Primary wird gewaehlt."
        ;;
    restart)
        dc start monitor
        echo "Monitor wieder hochgefahren."
        sleep 5
        pgaf_show_state
        ;;
    *)
        echo "Usage: kill-monitor.sh [kill|restart]"; exit 2;;
esac
