#!/usr/bin/env bash
# Live-Sicht auf wsrep-Metriken (BFA-Counter, recv-queue, Flow-Control).
# Aequivalent zu show-replication.sh in den PG-Stacks.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

for n in "${GALERA_NODES[@]}"; do
	echo "--- ${n} ---"
	dc exec -T "${n}" mariadb -uroot -p"${ROOT_PW}" -e "
		SHOW STATUS WHERE Variable_name IN (
			'wsrep_local_state_comment',
			'wsrep_cluster_size',
			'wsrep_cluster_status',
			'wsrep_local_recv_queue',
			'wsrep_local_recv_queue_avg',
			'wsrep_flow_control_paused',
			'wsrep_flow_control_sent',
			'wsrep_local_bf_aborts',
			'wsrep_local_cert_failures',
			'wsrep_local_commits',
			'wsrep_last_committed'
		)
	" 2>/dev/null || echo "(${n} antwortet nicht)"
	echo
done
