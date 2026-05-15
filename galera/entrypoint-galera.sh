#!/usr/bin/env bash
# Wrapper-Entrypoint:
#   1. startet socat-basierten HTTP-Listener auf :9200 (clustercheck)
#   2. droppt --wsrep-new-cluster, wenn grastate.dat sagt safe_to_bootstrap=0
#      (verhindert Crash-Loop nach SIGKILL eines Single-Nodes)
#   3. delegiert an das offizielle docker-entrypoint.sh von mariadb:11.4
#
# Tini (-g) sorgt dafuer, dass socat beim Shutdown mitstirbt.

set -euo pipefail

# socat als root, vor dem User-Switch durch docker-entrypoint -> gosu mysql.
# fork: ein clustercheck-Aufruf pro Connection; reuseaddr: schneller Neustart.
socat TCP-LISTEN:9200,reuseaddr,fork EXEC:/usr/local/bin/clustercheck &

# Conditional bootstrap: --wsrep-new-cluster ist sicher beim Erststart
# (Datadir leer), aber NICHT nach SIGKILL eines einzelnen Nodes. Wenn
# grastate.dat existiert und safe_to_bootstrap=0 sagt, droppt diese Flag,
# damit der Node dem laufenden Cluster joint statt zu crashen.
GRASTATE="/var/lib/mysql/grastate.dat"
if [[ -f ${GRASTATE} ]] &&
	! grep -qE '^safe_to_bootstrap:[[:space:]]*1' "${GRASTATE}"; then
	new_args=()
	dropped=0
	for arg in "$@"; do
		if [[ ${arg} == "--wsrep-new-cluster" ]]; then
			dropped=1
			continue
		fi
		new_args+=("${arg}")
	done
	if [[ ${dropped} -eq 1 ]]; then
		echo "[entrypoint-galera] grastate.dat: safe_to_bootstrap=0 -> dropping --wsrep-new-cluster, joining existing cluster" >&2
		set -- "${new_args[@]}"
	fi
fi

exec /usr/local/bin/docker-entrypoint.sh "$@"
