#!/usr/bin/env bash
# Triggert das Brute-Force-Abort-Szenario (Galera-only, Report §IV/BFAs).
#
# Spawnt mehrere Worker im Galera-Client, die parallel auf node1 und node2
# direkt (HAProxy umgangen) dieselbe Hot-Row (id=1) updaten. Jeder Konflikt
# erzeugt Errno 1213 (Deadlock found); der Client retryt mit exponentiellem
# Backoff + Jitter (Report §VI/Retry-Patterns).
#
# Voraussetzung: client/uv sync ist gelaufen, devenv shell ist aktiv.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

DURATION="${1:-30}"
WORKERS="${2:-8}"

CLIENT_DIR="$(cd "${COMPOSE_DIR}/../client" && pwd)"

echo "BFA-Demo: ${WORKERS} Worker auf node1 + node2 parallel, ${DURATION}s"
echo "Hot-Row: appdb.demo WHERE id=1"
echo

cd "${CLIENT_DIR}" || exit 1
uv run app galera-bfa \
	--duration "${DURATION}" \
	--workers "${WORKERS}" \
	--node1-dsn "mysql://app:app@localhost:33061/appdb" \
	--node2-dsn "mysql://app:app@localhost:33062/appdb"
