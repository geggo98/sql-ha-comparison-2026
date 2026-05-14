#!/usr/bin/env bash
# Geplanter Rollenwechsel via Monitor.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

echo "Vor Switchover:"
pgaf_show_state

dc exec -T monitor pg_autoctl perform switchover --pgdata /var/lib/postgresql/data/pgdata
sleep 3

echo
echo "Nach Switchover:"
pgaf_show_state
