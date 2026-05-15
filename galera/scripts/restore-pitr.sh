#!/usr/bin/env bash
# Point-in-Time Recovery aus dem letzten Full-Backup + Binlog-Replay.
# Ergebnis: ephemerer MariaDB-Container auf Host-Port 33099 mit den Daten bis "TARGET".
#
# Aufwand-Hinweis: Galera-PITR ist deutlich umstaendlicher als Postgres mit Barman.
# Mariabackup liefert nur den Datenstand des Voll-Backups; Binlogs muessen separat
# mit mysqlbinlog | mariadb bis zum gewuenschten Stop-Datum repliziert werden.
# Siehe Report §V/Backup-Operations.
#
# Usage:
#   ./restore-pitr.sh "2026-05-15 12:34:56"

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

TARGET="${1:-}"
if [[ -z ${TARGET} ]]; then
	echo "Usage: $0 \"<YYYY-MM-DD HH:MM:SS>\" (UTC)"
	exit 2
fi

# Letztes Full-Backup ermitteln
LATEST=$(dc exec -T node2 bash -c "ls -1 /backup/ 2>/dev/null | grep -E '^full-' | sort | tail -n1" | tr -d '\r')
if [[ -z ${LATEST} ]]; then
	echo "Kein Full-Backup im backup-data-Volume gefunden. Vorher ./scripts/backup.sh ausfuehren."
	exit 1
fi
echo "Verwendetes Full-Backup: ${LATEST}"
echo "Ziel-Zeitpunkt (UTC):    ${TARGET}"

# Frueheren Restore-Container entfernen
docker rm -f pg-ha-galera-restore 2>/dev/null || true

# Restore-Phase:
#   1. mariabackup --prepare auf einer Kopie des Backups
#   2. mariadb-Server in einem neuen Container starten
#   3. binlogs einspielen
echo "Starte ephemeren Restore-Container ..."
docker run -d \
	--name pg-ha-galera-restore \
	--network "${NET_NAME}" \
	-e MARIADB_ROOT_PASSWORD="${ROOT_PW}" \
	-e MARIADB_DATABASE=appdb \
	-e MARIADB_USER=app \
	-e MARIADB_PASSWORD=app \
	-v "pg-ha-galera_backup-data:/backup:ro" \
	-p "33099:3306" \
	mariadb:11.4 \
	mariadbd --skip-networking=0 --skip-grant-tables=0 \
	>/dev/null
sleep 5

# Datadir aufbauen: prepare + copy-back
docker exec pg-ha-galera-restore bash -c "
    set -euo pipefail
    rm -rf /tmp/prepared
    cp -r /backup/${LATEST} /tmp/prepared
    mariabackup --prepare --target-dir=/tmp/prepared
    mariadb-admin -uroot -p${ROOT_PW} shutdown
    sleep 2
    rm -rf /var/lib/mysql/*
    cp -a /tmp/prepared/. /var/lib/mysql/
    chown -R mysql:mysql /var/lib/mysql
"

docker start pg-ha-galera-restore >/dev/null
sleep 8

# Binlog-Replay bis TARGET
echo "Spiele Binlogs bis ${TARGET} ein ..."
docker exec pg-ha-galera-restore bash -c "
    set -euo pipefail
    if ls /backup/${LATEST}/binlogs/mysql-bin.* >/dev/null 2>&1; then
        mysqlbinlog --stop-datetime=\"${TARGET}\" /backup/${LATEST}/binlogs/mysql-bin.* \
            | mariadb -uroot -p${ROOT_PW}
        echo \"Binlogs eingespielt.\"
    else
        echo \"Keine Binlogs im Backup gefunden - nur Voll-Backup-Stand.\"
    fi
"

echo
echo "Restore-Container laeuft auf Host-Port 33099. Beispiel-Abfrage:"
echo "  mariadb -h127.0.0.1 -P33099 -uroot -p${ROOT_PW} -e 'SELECT count(*), max(ts), min(ts) FROM appdb.demo;'"
echo
echo "Aufraeumen: docker rm -f pg-ha-galera-restore"
