#!/usr/bin/env bash
# Wartet kurz auf etcd, dann patroni mit der gemounteten /etc/patroni.yml.
set -euo pipefail

ETCD_HOSTS="${PATRONI_ETCD3_HOSTS:-etcd1:2379,etcd2:2379,etcd3:2379}"

echo "[patroni-entrypoint] node=${PATRONI_NAME:-?} scope=${PATRONI_SCOPE:-?}"
echo "[patroni-entrypoint] warte auf etcd-Cluster: ${ETCD_HOSTS}"

# 60s timeout fuer etcd-Erreichbarkeit
deadline=$(( $(date +%s) + 60 ))
IFS=',' read -r -a HOSTS <<< "${ETCD_HOSTS}"
ok=0
while (( $(date +%s) < deadline )); do
    ok=0
    for h in "${HOSTS[@]}"; do
        # /version endpoint ist ohne Auth abrufbar
        if curl -fsS "http://${h}/version" >/dev/null 2>&1; then
            ok=$(( ok + 1 ))
        fi
    done
    if (( ok >= 2 )); then
        break
    fi
    sleep 1
done
echo "[patroni-entrypoint] etcd-Knoten erreichbar: ${ok}/${#HOSTS[@]}"

# PGDATA muss patroni gehoeren und leer sein, sonst startet patroni nicht clean.
mkdir -p "${PGDATA:-/var/lib/postgresql/data}"
chmod 0700 "${PGDATA:-/var/lib/postgresql/data}"

exec patroni /etc/patroni.yml
