#!/usr/bin/env bash
# Shared helpers fuer den Galera-Stack. Source this from other scripts.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_DIR="$(cd "${HERE}/.." && pwd)"
GALERA_NODES=(node1 node2)
ROOT_PW="${ROOT_PW:-rootpw}"

dc() {
	docker compose -f "${COMPOSE_DIR}/docker-compose.yml" "$@"
}

# Wsrep-Status eines Knotens ausgeben (key value pro Zeile).
wsrep_status() {
	local node="$1"
	dc exec -T "${node}" mariadb -uroot -p"${ROOT_PW}" -Nse \
		"SHOW STATUS WHERE Variable_name IN (
			'wsrep_local_state_comment',
			'wsrep_cluster_size',
			'wsrep_cluster_status',
			'wsrep_local_recv_queue_avg',
			'wsrep_flow_control_paused',
			'wsrep_local_bf_aborts',
			'wsrep_local_cert_failures'
		)" 2>/dev/null || echo "(node ${node} antwortet nicht)"
}

# Aktueller HAProxy-Writer (Server-Name aus stats-CSV, der UP ist in rw_pool).
current_writer() {
	curl -fsS "http://localhost:33080/?stats;csv" 2>/dev/null |
		awk -F',' '$1=="rw_pool" && $18=="UP" && $2!="FRONTEND" && $2!="BACKEND" {print $2; exit}'
}

# Wsrep-Cluster-Status (SYNCED-Nodes zaehlen).
cluster_synced_count() {
	local count=0
	for n in "${GALERA_NODES[@]}"; do
		local s
		s=$(dc exec -T "${n}" mariadb -uroot -p"${ROOT_PW}" -Nse \
			"SHOW STATUS LIKE 'wsrep_local_state'" 2>/dev/null | awk '{print $2}')
		if [[ ${s:-} == "4" ]]; then
			count=$((count + 1))
		fi
	done
	echo "${count}"
}

export NET_NAME="pg-ha-galera-net"
