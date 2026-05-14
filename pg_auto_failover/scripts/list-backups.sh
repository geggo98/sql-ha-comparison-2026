#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

echo "=== list-backup ==="
dc exec -T barman su -s /bin/bash barman -c "barman list-backup pgaf-demo"
echo
echo "=== status ==="
dc exec -T barman su -s /bin/bash barman -c "barman status pgaf-demo"
echo
echo "=== check ==="
dc exec -T barman su -s /bin/bash barman -c "barman check pgaf-demo"
