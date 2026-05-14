#!/usr/bin/env bash
# Zeigt pg_stat_replication am aktuellen Leader.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

LEADER="$(current_leader)"
if [[ -z "${LEADER}" ]]; then
    echo "Kein Leader sichtbar."
    exit 1
fi

dc exec -T "${LEADER}" psql -U postgres -d postgres -x <<'SQL'
select application_name,
       client_addr::text,
       state,
       sync_state,
       sent_lsn,
       write_lsn,
       flush_lsn,
       replay_lsn,
       write_lag,
       flush_lag,
       replay_lag,
       backend_xmin
  from pg_stat_replication
 order by application_name;
SQL
