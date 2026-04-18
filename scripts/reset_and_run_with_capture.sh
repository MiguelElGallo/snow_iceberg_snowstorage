#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="$PROJECT_ROOT/.env"
DB_PATH="$PROJECT_ROOT/duck.db"
LOG_DIR="$PROJECT_ROOT/.artifacts"
README_FILE="$PROJECT_ROOT/README.md"
RUN_LOG="$LOG_DIR/iceberg_demo_run_$(date +%Y%m%d_%H%M%S).log"
DEDUP_LOG="${RUN_LOG%.log}_clean.log"
COMPACT_LOG="${RUN_LOG%.log}_clean_compact.log"

mkdir -p "$LOG_DIR"
: > "$RUN_LOG"

tee_file() {
  while IFS= read -r line; do
    printf '%s\n' "$line" | tee -a "$RUN_LOG"
  done
}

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

normalize_and_dedupe_log() {
  local source_file=$1
  local dedup_file=$2
  local formatter="$PROJECT_ROOT/.venv/bin/python"
  local formatter_script="$SCRIPT_DIR/format_capture_log.py"

  if [[ ! -x "$formatter" ]]; then
    printf '%s\n' "Missing .venv python at $formatter"
    exit 1
  fi

  if [[ ! -f "$formatter_script" ]]; then
    printf '%s\n' "Missing formatter script at $formatter_script"
    exit 1
  fi

  "$formatter" "$formatter_script" "$source_file" "$dedup_file"
}

compact_capture_log() {
  local source_file=$1
  local compact_file=$2

  "$PROJECT_ROOT/.venv/bin/python" - "$source_file" "$compact_file" <<'PY'
import re
import sys


def is_table_line(line: str) -> bool:
    return bool(re.match(r"^\s*[+|┌┐└┘├┤┬┴┼─│]", line))


def is_interesting_table_line(line: str) -> bool:
    lowered = line.lower()
    return any(
        keyword in lowered
        for keyword in (
            "status",
            "number of rows",
            "row_count",
            "duck_events_row_count",
            "database",
            "schema",
            "success",
            "table v3_events",
        )
    )


def append_line(out_lines: list[str], line: str) -> None:
    if out_lines and out_lines[-1] == "" and line == "":
        return
    out_lines.append(line)


def summarize_table(lines: list[str], out_lines: list[str]) -> None:
    interesting = [line for line in lines if is_interesting_table_line(line)]
    if interesting:
        out_lines.extend(interesting[:8])
        if len(interesting) > 8:
            out_lines.append(f"... {len(interesting) - 8} additional table lines omitted in compact mode ...")
        return

    out_lines.append(f"[table output omitted in compact mode: {len(lines)} lines]")


def build_compact_lines(lines: list[str]) -> list[str]:
    out_lines: list[str] = []
    table_buffer: list[str] = []
    in_table = False

    for line in lines:
        stripped = line.rstrip("\n")

        if is_table_line(stripped):
            in_table = True
            table_buffer.append(stripped)
            continue

        if in_table:
            summarize_table(table_buffer, out_lines)
            table_buffer = []
            in_table = False

        append_line(out_lines, stripped)

    if in_table:
        summarize_table(table_buffer, out_lines)

    return out_lines


def compact(source_path: str, destination_path: str) -> None:
    with open(source_path, "r", encoding="utf-8", errors="replace") as source:
        raw_lines = source.read().splitlines()

    compact_lines = build_compact_lines(raw_lines)

    with open(destination_path, "w", encoding="utf-8") as destination:
        destination.write("\n".join(compact_lines) + "\n")


compact(sys.argv[1], sys.argv[2])
PY
}

{
  printf '%s\n' "## Run started: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  printf '%s\n' "Snowflake credentials: loaded from environment"
  printf '%s\n' "Database: ICEBERG_DEMO_DB"
  printf '%s\n' "Mode: drop all -> run -> validate (Snowflake + DuckDB)"

  printf '%s\n' ""
  printf '%s\n' "1) Dropping Snowflake objects"
  bash "$SCRIPT_DIR/drop_iceberg_demo.sh" | \
    sed -E 's#/Users/[^ ]+#[USER_HOME]#g; s#/Volumes/[^ ]+#[VOLUME_ROOT]#g' | \
    grep -v '^\[Snowflake Ext INFO\]' | \
    tee -a "$RUN_LOG"

  printf '%s\n' ""
  printf '%s\n' "2) Running Snowflake create/load/validate"
  bash "$SCRIPT_DIR/run_iceberg_demo.sh" | \
    sed -E 's#/Users/[^ ]+#[USER_HOME]#g; s#/Volumes/[^ ]+#[VOLUME_ROOT]#g' | \
    grep -v '^\[Snowflake Ext INFO\]' | \
    tee -a "$RUN_LOG"

  printf '%s\n' ""
  printf '%s\n' "3) DuckDB load + query check"
  duckdb -batch "$DB_PATH" 2>&1 <<SQL | \
    sed -E 's#/Users/[^ ]+#[USER_HOME]#g; s#/Volumes/[^ ]+#[VOLUME_ROOT]#g' | \
    grep -v '^\[Snowflake Ext INFO\]' | \
    tee -a "$RUN_LOG"
INSTALL snowflake FROM community;
LOAD snowflake;
CREATE OR REPLACE SECRET sf_secret (
  TYPE snowflake,
  ACCOUNT '${SNOWFLAKE_ACCOUNT}',
  USER '${SNOWFLAKE_USER}',
  PASSWORD '${SNOWFLAKE_PASSWORD}',
  DATABASE 'ICEBERG_DEMO_DB',
  SCHEMA 'INTERNAL',
  WAREHOUSE 'COMPUTE_WH',
  ROLE 'ACCOUNTADMIN'
);
ATTACH '' AS sf_conn (TYPE snowflake, SECRET sf_secret, READ_ONLY);
SELECT event_id, event_ts, event_payload FROM sf_conn.INTERNAL.V3_EVENTS ORDER BY event_id;
SELECT * FROM snowflake_query(
  'SELECT event_id, event_ts FROM ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS ORDER BY event_id',
  'sf_secret'
);
CREATE OR REPLACE TABLE duck_events AS
  SELECT event_id, event_ts, event_payload FROM sf_conn.INTERNAL.V3_EVENTS ORDER BY event_id;
SELECT event_id, event_ts, event_payload FROM duck_events ORDER BY event_id;
SELECT COUNT(*) AS duck_events_row_count FROM duck_events;
SELECT event_id, event_ts, event_payload FROM duck_events ORDER BY event_id;
SQL

  printf '%s\n' ""
  printf '%s\n' "4) README updated with this run output"
  :
} | tee -a "$RUN_LOG"

normalize_and_dedupe_log "$RUN_LOG" "$DEDUP_LOG"
compact_capture_log "$DEDUP_LOG" "$COMPACT_LOG"

cat <<'EOF_HEADER' > "$README_FILE"
# Snowflake Storage for Apache Iceberg — DuckDB demo

This repo is a one-command, reproducible integration test for **Snowflake Storage for Apache Iceberg**.

It creates a Snowflake-managed Iceberg v3 table, writes two rows, and then proves DuckDB can read that table through the **Snowflake Horizon Catalog** (the Iceberg REST catalog that Snowflake hosts for you, selected with `CATALOG = 'SNOWFLAKE'`).

No bucket of your own. No external Glue, Polaris, or Nessie catalog.

## The big idea

Snowflake now does two jobs for this table.

It **stores** the Iceberg files itself. And it **exposes** the Iceberg metadata through the **Snowflake Horizon Catalog** — an Iceberg REST catalog that you select with `CATALOG = 'SNOWFLAKE'`.

```mermaid
flowchart LR
    subgraph SF["Snowflake account"]
        W["Warehouse<br/>(compute)"]
        K["Snowflake Horizon Catalog<br/>(Iceberg REST, CATALOG = 'SNOWFLAKE')"]
        S[("Snowflake-managed storage<br/>Parquet + manifests")]
        W -- "writes table" --> K
        K -- "points to files" --> S
    end

    subgraph PC["Your laptop"]
        D["DuckDB<br/>+ snowflake extension"]
    end

    D -- "REST over HTTPS:<br/>where is V3_EVENTS?" --> K
    K -- "file paths" --> D
    S -- "Parquet bytes" --> D
```

Snowflake compute (your warehouse) writes the table through the **Snowflake Horizon Catalog**. That is the catalog you select with `CATALOG = 'SNOWFLAKE'`.

Horizon Catalog is an **Iceberg REST catalog** that Snowflake hosts for you. It holds the metadata pointers for the Iceberg table.

The Parquet files and manifests live in Snowflake-managed storage, also inside your Snowflake account.

DuckDB runs on your laptop with the `snowflake` extension. It calls Horizon Catalog over HTTPS to find `V3_EVENTS`, then pulls the Parquet bytes straight from Snowflake-managed storage.

> **Info**
>
> The point of this demo is simple: the outside engine is not reading from your own object store, and it is not talking to your own catalog. It reads a Snowflake-managed Iceberg table through the Snowflake Horizon Catalog.

## What you need

A few local tools:

- `snow` CLI
- `duckdb`
- A Python virtual environment at `.venv`
- A Snowflake account that can create and drop `ICEBERG_DEMO_DB`

And a `.env` file with these values:

```dotenv
SNOWFLAKE_ACCOUNT=...
SNOWFLAKE_USER=...
SNOWFLAKE_PASSWORD=...
```

The scripts read those credentials from `.env`.

> **Tip**
>
> You set the credentials once in `.env`, then the full demo uses them end to end.

## Run it

One command:

```bash
bash scripts/reset_and_run_with_capture.sh
```

Here is what that command does:

1. Drops `ICEBERG_DEMO_DB` if it already exists.
2. Creates `ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS` as a Snowflake-managed Iceberg v3 table.
3. Inserts two rows.
4. Updates those two rows with JSON payloads for `alpha` and `beta`.
5. Validates the table in Snowflake with `SHOW ICEBERG TABLES`, `DESCRIBE ICEBERG TABLE`, and `SELECT COUNT(*)`.
6. Validates the same table from DuckDB by attaching Snowflake, reading `sf_conn.INTERNAL.V3_EVENTS`, materializing a local `duck_events` table, and counting `2` rows.
7. Refreshes this README capture and writes raw, clean, and compact logs under `.artifacts/iceberg_demo_run_<ts>.log` and sibling cleaned files.

That's it.

## What gets created in Snowflake

The main object is this table:

```sql
CREATE OR REPLACE ICEBERG TABLE ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS (
  event_id INTEGER,
  event_ts TIMESTAMP_LTZ(6),
  event_payload VARIANT
)
  CATALOG = 'SNOWFLAKE'
  EXTERNAL_VOLUME = 'SNOWFLAKE_MANAGED'
  ICEBERG_VERSION = 3;
```

This is the important part.

The table is still Iceberg. But Snowflake owns the storage for the Iceberg files (`EXTERNAL_VOLUME = 'SNOWFLAKE_MANAGED'`), and Snowflake exposes the table through its built-in `SNOWFLAKE` catalog (`CATALOG = 'SNOWFLAKE'`). You write through Snowflake compute, then read the same table from outside Snowflake with DuckDB.

## How DuckDB reads it

DuckDB uses the community Snowflake extension:

```sql
INSTALL snowflake FROM community;
LOAD snowflake;

CREATE OR REPLACE SECRET sf_secret (
  TYPE snowflake,
  ACCOUNT '<your-account>',
  USER '<your-user>',
  PASSWORD '<your-password>',
  DATABASE 'ICEBERG_DEMO_DB',
  SCHEMA 'INTERNAL',
  WAREHOUSE 'COMPUTE_WH',
  ROLE 'ACCOUNTADMIN'
);

ATTACH '' AS sf_conn (TYPE snowflake, SECRET sf_secret, READ_ONLY);

SELECT event_id, event_ts, event_payload
FROM sf_conn.INTERNAL.V3_EVENTS
ORDER BY event_id;

CREATE OR REPLACE TABLE duck_events AS
SELECT event_id, event_ts, event_payload
FROM sf_conn.INTERNAL.V3_EVENTS
ORDER BY event_id;

SELECT COUNT(*) AS duck_events_row_count
FROM duck_events;
```

The interesting step is `ATTACH '' AS sf_conn`.

DuckDB connects to Snowflake, resolves `INTERNAL.V3_EVENTS` through the Snowflake Horizon Catalog, and reads the Iceberg table from there. It is not discovering a separate external catalog. It is not reading from your own S3 bucket. It is following Horizon Catalog's pointers to Snowflake-managed Iceberg storage.

## How we know it worked

- Snowflake `SHOW ICEBERG TABLES` shows `ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS`.
- Snowflake `DESCRIBE ICEBERG TABLE ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS` returns column metadata.
- Snowflake `SELECT COUNT(*)` returns `2`.
- DuckDB can run `SELECT ... FROM sf_conn.INTERNAL.V3_EVENTS`.
- DuckDB materializes a local `duck_events` table.
- DuckDB `SELECT COUNT(*) FROM duck_events` returns `2`.

> **Note**
>
> The validation is deliberately boring. That is what you want in an integration test.

## What it costs

Snowflake exposes request history for Snowflake-managed Iceberg storage.

You can inspect recent activity like this:

```sql
SELECT
  START_TIME,
  END_TIME,
  OPERATION_TYPE,
  COUNT
FROM SNOWFLAKE.ACCOUNT_USAGE.STORAGE_REQUEST_HISTORY
WHERE START_TIME >= DATEADD('hour', -2, CURRENT_TIMESTAMP())
ORDER BY START_TIME DESC;
```

And aggregate it like this:

```sql
SELECT
  OPERATION_TYPE,
  SUM(COUNT) AS TOTAL_REQUESTS
FROM SNOWFLAKE.ACCOUNT_USAGE.STORAGE_REQUEST_HISTORY
WHERE START_TIME >= DATEADD('day', -7, CURRENT_TIMESTAMP())
GROUP BY OPERATION_TYPE
ORDER BY OPERATION_TYPE;
```

For this demo, the request history shows `CLASS_2` operations.

Because DuckDB runs on a laptop in this setup, Snowflake bills the egress as `Data Transfer To Different Cloud Provider or Internet (per TB)`.

Read the Snowflake docs here:

- [Request cost details](https://docs.snowflake.com/en/user-guide/tables-iceberg-internal-storage#request-cost)
- [Data transfer cost details](https://docs.snowflake.com/en/user-guide/tables-iceberg-internal-storage#data-transfer-cost)
- [Credit Consumption Table (PDF)](https://www.snowflake.com/legal-files/CreditConsumptionTable.pdf)

## The scripts

- [scripts/reset_and_run_with_capture.sh](scripts/reset_and_run_with_capture.sh) runs the full workflow and refreshes the README capture.
- [scripts/drop_iceberg_demo.sh](scripts/drop_iceberg_demo.sh) drops `ICEBERG_DEMO_DB`.
- [scripts/run_iceberg_demo.sh](scripts/run_iceberg_demo.sh) creates the schema and table, loads the two rows, and runs the Snowflake validation steps.

## `Last run output`
EOF_HEADER

{
  printf '%s\n' '```text'
  cat "$COMPACT_LOG"
  printf '%s\n' '```'
  printf '%s\n' ""
  printf '%s\n' "## Full cleaned log"
  printf '%s\n' ""
  printf '%s\n' "See: .artifacts/$(basename "$DEDUP_LOG")"
  printf '%s\n' ""
  printf '%s\n' "## Log artifacts"
  printf '%s\n' ""
  printf '%s\n' "- Run log: .artifacts/$(basename "$RUN_LOG")"
  printf '%s\n' "- Clean log: .artifacts/$(basename "$DEDUP_LOG")"
  printf '%s\n' "- Compact clean log: .artifacts/$(basename "$COMPACT_LOG")"
  printf '%s\n' ""
} >> "$README_FILE"
