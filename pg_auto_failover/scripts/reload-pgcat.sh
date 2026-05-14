#!/usr/bin/env bash
# Nach einem Failover/Switchover muss pgcat das aktuelle Primary/Replica-Mapping
# kennen. pgcat 1.2 kann das nicht selbst erkennen.
#
# Dieses Script:
#   1. Liest den aktuellen Primary vom pg_auto_failover-Monitor
#   2. Rendert pgcat.toml aus pgcat.toml.tmpl
#   3. Restartet den pgcat-Container

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

PRIMARY="$(current_primary)"
if [[ -z "${PRIMARY}" ]]; then
    echo "Kein Primary erkennbar - kann pgcat nicht aktualisieren"; exit 1
fi
if [[ "${PRIMARY}" == "node1" ]]; then
    REPLICA=node2
else
    REPLICA=node1
fi
echo "Primary: ${PRIMARY}  Replica: ${REPLICA}"

TMPL="${COMPOSE_DIR}/config/pgcat.toml.tmpl"
CFG="${COMPOSE_DIR}/config/pgcat.toml"
sed -e "s/__PRIMARY__/${PRIMARY}/g" -e "s/__REPLICA__/${REPLICA}/g" "${TMPL}" > "${CFG}"
echo "Geschrieben: ${CFG}"
grep -E 'node[12]' "${CFG}"

dc restart pgcat >/dev/null
echo "pgcat neu gestartet."
