#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

echo "=== Compose-Services ==="
dc ps

echo
echo "=== pg_autoctl show state ==="
pgaf_show_state

echo
echo "=== Aktueller Primary (eigene Probe) ==="
echo "  $(current_primary)"

echo
echo "=== Barman ==="
dc exec -T barman su -s /bin/bash barman -c "barman list-server" 2>&1 || true
dc exec -T barman su -s /bin/bash barman -c "barman status pgaf-demo" 2>&1 || true
