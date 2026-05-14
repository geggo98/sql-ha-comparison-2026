#!/usr/bin/env bash
# Entrypoint fuer den shared Barman-Container.
#
# Erwartete Inputs (alle als ENV):
#   BARMAN_SERVER_NAME      z.B. pg-demo   (oder pgaf-demo)
#   BARMAN_CONNINFO         libpq DSN fuer barman-User (zielt typ. auf RO-Endpoint)
#   BARMAN_STREAMING_CONNINFO  libpq DSN fuer streaming-Replikations-User
#   BARMAN_PGPASS_CONTENT   Inhalt der ~/.pgpass (mehrzeilig); optional, sonst keine Password-Auth
#   BARMAN_WAIT_SECONDS     wie lange auf Postgres warten beim Boot (default 60)

set -euo pipefail

: "${BARMAN_SERVER_NAME:?BARMAN_SERVER_NAME muss gesetzt sein}"
: "${BARMAN_CONNINFO:?BARMAN_CONNINFO muss gesetzt sein}"
: "${BARMAN_STREAMING_CONNINFO:?BARMAN_STREAMING_CONNINFO muss gesetzt sein}"
WAIT="${BARMAN_WAIT_SECONDS:-60}"

# .pgpass fuer den User barman
if [[ -n "${BARMAN_PGPASS_CONTENT:-}" ]]; then
    install -o barman -g barman -m 0600 /dev/null /var/lib/barman/.pgpass
    printf '%s\n' "${BARMAN_PGPASS_CONTENT}" > /var/lib/barman/.pgpass
    chown barman:barman /var/lib/barman/.pgpass
    chmod 0600 /var/lib/barman/.pgpass
fi

# cron-Daemon im Vordergrund-Init starten (tini reapt Zombies)
cron

# Eigene cron-Entry: `barman cron` jede Minute (Paket-Cron ist /etc/cron.d/barman,
# laeuft als User barman; passt schon).

# Auf Postgres warten
echo "[barman-entrypoint] warte bis ${BARMAN_CONNINFO} antwortet (max ${WAIT}s) ..."
deadline=$(( $(date +%s) + WAIT ))
until su -s /bin/bash barman -c "psql '${BARMAN_CONNINFO}' -tAc 'select 1' >/dev/null 2>&1"; do
    if (( $(date +%s) > deadline )); then
        echo "[barman-entrypoint] Postgres nicht erreichbar nach ${WAIT}s - fahre trotzdem fort"
        break
    fi
    sleep 1
done

# Replication-Slot anlegen (idempotent: meckert nur wenn schon vorhanden)
echo "[barman-entrypoint] stelle sicher: replication slot 'barman' auf ${BARMAN_SERVER_NAME}"
su -s /bin/bash barman -c "barman receive-wal --create-slot ${BARMAN_SERVER_NAME}" || true

# Initialen Switch/Check ausloesen
echo "[barman-entrypoint] initialer barman switch-wal + cron"
su -s /bin/bash barman -c "barman switch-wal --force --archive ${BARMAN_SERVER_NAME}" || true
su -s /bin/bash barman -c "barman cron" || true

# Server-Status zur Sichtbarkeit loggen (ist 'OK' wenn alles laeuft)
su -s /bin/bash barman -c "barman check ${BARMAN_SERVER_NAME}" || true

echo "[barman-entrypoint] bereit. Receive-WAL laeuft per cron, manueller Backup via: barman backup ${BARMAN_SERVER_NAME}"
echo "[barman-entrypoint] tail -F barman.log ..."

# Halte den Container am Leben, log streamen
mkdir -p /var/log/barman
touch /var/log/barman/barman.log
exec tail -n +1 -F /var/log/barman/barman.log
