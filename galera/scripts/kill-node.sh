#!/usr/bin/env bash
# Toetet einen Galera-Node hart (docker kill -SIGKILL).
#
# Usage:
#   ./kill-node.sh           -> killt den aktuellen HAProxy-Writer
#   ./kill-node.sh node2     -> killt node2 explizit

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

NODE="${1:-}"
if [[ -z ${NODE} ]]; then
	NODE="$(current_writer)"
fi

if [[ -z ${NODE} ]]; then
	echo "Kein Writer sichtbar - Cluster offline?"
	exit 1
fi

echo "Killing node: pg-ha-galera-${NODE} (SIGKILL)"
docker kill -s KILL "pg-ha-galera-${NODE}" >/dev/null
echo "Geclonete Variante zum erneuten Starten: dc start ${NODE}"
