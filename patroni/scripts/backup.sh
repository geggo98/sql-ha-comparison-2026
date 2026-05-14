#!/usr/bin/env bash
# Erzeugt ein manuelles Full-Backup via Barman.
# Backup-Methode 'postgres' (pg_basebackup) - zielt automatisch auf den Server,
# den Barman gerade per streaming_conninfo erreicht.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

echo "Starte barman backup pg-demo ..."
dc exec -T barman su -s /bin/bash barman -c "barman backup pg-demo"
echo
echo "Resultat:"
dc exec -T barman su -s /bin/bash barman -c "barman list-backup pg-demo"
