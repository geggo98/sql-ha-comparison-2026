#!/usr/bin/env bash
# Demonstriert die TOI-Blockade (Total Order Isolation) von Galera-DDL:
# Waehrend ein Writer aktiv schreibt, ein direktes ALTER TABLE absetzen.
# Alle Writes blockieren clusterweit, bis das ALTER fertig ist.
#
# Report-Anker: §III/DDL und §V/DDL.
#
# Voraussetzung: client/uv sync, devenv shell.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

CLIENT_DIR="$(cd "${COMPOSE_DIR}/../client" && pwd)"

# Dummy-Spalte fuer den Test (idempotent: bei Re-Run mit kleinem Suffix variieren)
COL_NAME="ddl_marker_$(date +%s)"

echo "Starte Writer-Loop im Hintergrund (60 s)..."
(
	cd "${CLIENT_DIR}" && uv run app galera-write \
		--duration 60 \
		--dsn "mysql://app:app@localhost:33060/appdb"
) &
WRITER_PID=$!

# Etwas warmlaufen lassen
sleep 5

echo
echo ">>> Setze ALTER TABLE appdb.demo ADD COLUMN ${COL_NAME} INT NULL"
echo ">>> (Galera TOI: alle Writes auf demo werden clusterweit blockiert)"
START=$(date +%s.%N)
dc exec -T node1 mariadb -uroot -p"${ROOT_PW}" -e \
	"ALTER TABLE appdb.demo ADD COLUMN ${COL_NAME} INT NULL;"
END=$(date +%s.%N)
DURATION=$(awk "BEGIN { printf \"%.2f\", ${END} - ${START} }")
echo ">>> ALTER fertig nach ${DURATION}s"
echo
echo "Beobachte im Writer-Output, wie lange die RPS auf 0 stand. Bei einer"
echo "leeren demo-Tabelle ist die Blockade kurz; in Production blockt TOI"
echo "ueber Minuten bis Stunden -> Report empfiehlt pt-online-schema-change."

wait "${WRITER_PID}" 2>/dev/null || true
