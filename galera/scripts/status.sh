#!/usr/bin/env bash
# Gesamt-Statusuebersicht des Galera-Stacks.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

echo "=== Compose-Services ==="
dc ps

echo
for n in "${GALERA_NODES[@]}"; do
	echo "=== Wsrep-Status ${n} ==="
	wsrep_status "${n}"
	echo
done

echo "=== SYNCED-Nodes ==="
echo "  $(cluster_synced_count) / ${#GALERA_NODES[@]} (garbd nicht mitgezaehlt - haelt keine Daten)"
echo
echo "=== HAProxy-Writer (rw_pool) ==="
echo "  $(current_writer)"
echo
echo "=== HAProxy-Stats UI ==="
echo "  http://localhost:33080/"
