#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="$PROJECT_ROOT/.env"

load_env() {
  local line key val
  while IFS='=' read -r key val || [[ -n "$key" ]]; do
    [[ -z "$key" || "$key" == \#* ]] && continue
    key="${key%$'\r'}"
    val="${val%$'\r'}"

    case "$key" in
      SNOWFLAKE_ACCOUNT)
        export SNOWFLAKE_ACCOUNT="$val"
        ;;
      SNOWFLAKE_USER)
        export SNOWFLAKE_USER="$val"
        ;;
      SNOWFLAKE_PASSWORD)
        export SNOWFLAKE_PASSWORD="$val"
        ;;
    esac
  done < "$ENV_FILE"

  : "${SNOWFLAKE_ACCOUNT:?Missing SNOWFLAKE_ACCOUNT in $ENV_FILE}"
  : "${SNOWFLAKE_USER:?Missing SNOWFLAKE_USER in $ENV_FILE}"
  : "${SNOWFLAKE_PASSWORD:?Missing SNOWFLAKE_PASSWORD in $ENV_FILE}"
}

load_env

SQL_FILE="$(mktemp)"
trap 'rm -f "$SQL_FILE"' EXIT
cat <<'SQL' > "$SQL_FILE"
create database if not exists ICEBERG_DEMO_DB;
create schema if not exists ICEBERG_DEMO_DB.INTERNAL;
create or replace iceberg table ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS (
  event_id integer,
  event_ts timestamp_ltz(6),
  event_payload variant
)
  catalog = 'SNOWFLAKE'
  external_volume = 'SNOWFLAKE_MANAGED'
  iceberg_version = 3;
insert into ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS values
  (1, current_timestamp(), null),
  (2, current_timestamp(), null);
update ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS
  set event_payload = parse_json('{"type":"alpha","source":"plan-run"}')
  where event_id = 1;
update ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS
  set event_payload = parse_json('{"type":"beta","source":"plan-run"}')
  where event_id = 2;
show iceberg tables in schema ICEBERG_DEMO_DB.INTERNAL;
describe iceberg table ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS;
select * from ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS order by event_id;
select count(*) as row_count from ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS;
SQL

SNOWFLAKE_PASSWORD="$SNOWFLAKE_PASSWORD" \
SNOWFLAKE_ACCOUNT="$SNOWFLAKE_ACCOUNT" \
SNOWFLAKE_USER="$SNOWFLAKE_USER" \
snow sql --filename "$SQL_FILE" -c my_example_connection
rm -f "$SQL_FILE"
