#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

echo "=== Compose-Services ==="
dc ps

echo
echo "=== Patroni-Cluster ==="
patronictl_list

echo
echo "=== Aktueller Leader ==="
echo "  $(current_leader)"

echo
echo "=== etcd-Member ==="
dc exec -T etcd1 etcdctl --endpoints=http://etcd1:2379,http://etcd2:2379,http://etcd3:2379 \
    --command-timeout=2s member list -w table 2>&1 || true

echo
echo "=== Barman ==="
dc exec -T barman su -s /bin/bash barman -c "barman list-server" 2>&1 || true
dc exec -T barman su -s /bin/bash barman -c "barman status pg-demo" 2>&1 || true
