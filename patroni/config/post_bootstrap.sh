#!/usr/bin/env bash
# Patroni 4.x bootstrap.post_bootstrap-Hook.
# Wird einmalig nach dem ersten erfolgreichen Cluster-Init aufgerufen.
# Argument $1 ist eine libpq-Connection-URL als superuser.

set -euo pipefail

DB_URL="$1"

psql "${DB_URL}" -v ON_ERROR_STOP=1 <<'SQL'
do $$ begin
    if not exists (select 1 from pg_roles where rolname='app') then
        create role app login password 'app' createdb;
    end if;
    if not exists (select 1 from pg_roles where rolname='barman') then
        create role barman login superuser password 'barmanpw';
    end if;
    if not exists (select 1 from pg_roles where rolname='streaming_barman') then
        create role streaming_barman login replication password 'barmanpw';
    end if;
end $$;
SQL

# appdb anlegen, falls noch nicht da
psql "${DB_URL}" -v ON_ERROR_STOP=1 -tAc \
    "select 1 from pg_database where datname='appdb'" | grep -q 1 \
    || psql "${DB_URL}" -v ON_ERROR_STOP=1 -c "create database appdb owner app"

# Extensions + Grants
APPDB_URL="$(echo "${DB_URL}" | sed -E 's:/[^/?]+(\?|$):/appdb\1:')"
psql "${APPDB_URL}" -v ON_ERROR_STOP=1 -c "create extension if not exists pg_stat_statements"
psql "${APPDB_URL}" -v ON_ERROR_STOP=1 -c "grant all privileges on schema public to app"

# Replication-Slot fuer Barman-WAL-Streaming (persistent, auf Primary)
psql "${DB_URL}" -v ON_ERROR_STOP=1 -tAc \
    "select 1 from pg_replication_slots where slot_name='barman'" | grep -q 1 \
    || psql "${DB_URL}" -v ON_ERROR_STOP=1 -c \
       "select pg_create_physical_replication_slot('barman')"

echo "post_bootstrap: appdb + users + slot ok"
