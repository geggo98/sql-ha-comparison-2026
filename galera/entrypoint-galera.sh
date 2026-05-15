#!/usr/bin/env bash
# Wrapper-Entrypoint:
#   1. startet socat-basierten HTTP-Listener auf :9200 (clustercheck)
#   2. delegiert an das offizielle docker-entrypoint.sh von mariadb:11.4
#
# Tini (-g) sorgt dafuer, dass socat beim Shutdown mitstirbt.

set -euo pipefail

# socat als root, vor dem User-Switch durch docker-entrypoint -> gosu mysql.
# fork: ein clustercheck-Aufruf pro Connection; reuseaddr: schneller Neustart.
socat TCP-LISTEN:9200,reuseaddr,fork EXEC:/usr/local/bin/clustercheck &

exec /usr/local/bin/docker-entrypoint.sh "$@"
