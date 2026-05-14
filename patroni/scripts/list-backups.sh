#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

echo "=== list-backup ==="
dc exec -T barman su -s /bin/bash barman -c "barman list-backup pg-demo"
echo
echo "=== status ==="
dc exec -T barman su -s /bin/bash barman -c "barman status pg-demo"
echo
echo "=== check ==="
dc exec -T barman su -s /bin/bash barman -c "barman check pg-demo"
echo
echo "=== show-server ==="
dc exec -T barman su -s /bin/bash barman -c "barman show-server pg-demo" | head -40
