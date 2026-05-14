#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

PRIMARY="$(current_primary)"
if [[ -z "${PRIMARY}" ]]; then
    echo "Kein Primary sichtbar."; exit 1
fi

dc exec -T "${PRIMARY}" psql -U postgres -d postgres -x <<'SQL'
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
       replay_lag
  from pg_stat_replication
 order by application_name;
SQL
