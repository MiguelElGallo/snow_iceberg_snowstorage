#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="$PROJECT_ROOT/.env"

load_env() {
  local line key val
  while IFS='=' read -r key val || [[ -n "$key" ]]; do
    # Skip empty lines and comments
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

printf 'Dropping Snowflake demo objects using environment credentials\n'

SNOWFLAKE_PASSWORD="$SNOWFLAKE_PASSWORD" \
SNOWFLAKE_ACCOUNT="$SNOWFLAKE_ACCOUNT" \
SNOWFLAKE_USER="$SNOWFLAKE_USER" \
snow sql -c my_example_connection -q "drop database if exists ICEBERG_DEMO_DB;"
