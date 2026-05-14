#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

echo "Starte barman backup pgaf-demo ..."
dc exec -T barman su -s /bin/bash barman -c "barman backup pgaf-demo"
echo
echo "Resultat:"
dc exec -T barman su -s /bin/bash barman -c "barman list-backup pgaf-demo"
