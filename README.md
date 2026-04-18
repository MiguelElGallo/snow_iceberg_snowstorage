# Snowflake Storage for Apache Iceberg — DuckDB demo

This repo is a one-command, reproducible integration test for **Snowflake Storage for Apache Iceberg**.

It creates a Snowflake-managed Iceberg v3 table, writes two rows, and then proves DuckDB can read that table through the **Snowflake Horizon Catalog** (the Iceberg REST catalog that Snowflake hosts for you, selected with `CATALOG = 'SNOWFLAKE'`).

No bucket of your own. No external Glue, Polaris, or Nessie catalog.

## How it works

Snowflake now does two jobs for this table.

It **stores** the Iceberg files itself. And it **exposes** the Iceberg metadata through the **Snowflake Horizon Catalog** — an Iceberg REST catalog that you select with `CATALOG = 'SNOWFLAKE'`.

```mermaid
flowchart LR
    subgraph SF["Snowflake account"]
        W["Warehouse<br/>(compute)"]
        K["Snowflake Horizon Catalog<br/>(Iceberg REST catalog)"]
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
```text
## Run started: 2026-04-18 20:26:41 UTC
Snowflake credentials: loaded from environment
Database: ICEBERG_DEMO_DB
Mode: drop all -> run -> validate (Snowflake + DuckDB)

1) Dropping Snowflake objects
Dropping Snowflake demo objects using environment credentials
drop database if exists ICEBERG_DEMO_DB;
| status                                |
| ICEBERG_DEMO_DB successfully dropped. |

2) Running Snowflake create/load/validate
create database if not exists ICEBERG_DEMO_DB;
| status                                         |
| Database ICEBERG_DEMO_DB successfully created. |
create schema if not exists ICEBERG_DEMO_DB.INTERNAL;
| status                                |
| Schema INTERNAL successfully created. |
create or replace iceberg table ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS (
  event_id integer,
  event_ts timestamp_ltz(6),
  event_payload variant
)
  catalog = 'SNOWFLAKE'
  external_volume = 'SNOWFLAKE_MANAGED'
  iceberg_version = 3;
| status                                |
| Table V3_EVENTS successfully created. |
insert into ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS values
  (1, current_timestamp(), null),
  (2, current_timestamp(), null);
| number of rows inserted |
update ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS
  set event_payload = parse_json('{"type":"alpha","source":"plan-run"}')
  where event_id = 1;
| number of rows updated | number of multi-joined rows updated |
update ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS
  set event_payload = parse_json('{"type":"beta","source":"plan-run"}')
  where event_id = 2;
| number of rows updated | number of multi-joined rows updated |
show iceberg tables in schema ICEBERG_DEMO_DB.INTERNAL;
[table output omitted in compact mode: 71 lines]
describe iceberg table ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS;
[table output omitted in compact mode: 34 lines]
select * from ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS order by event_id;
[table output omitted in compact mode: 12 lines]
select count(*) as row_count from ICEBERG_DEMO_DB.INTERNAL.V3_EVENTS;
| ROW_COUNT |

3) DuckDB load + query check
│ Success │
│ duck_events_row_count │

4) README updated with this run output
```

## Full cleaned log

See: .artifacts/iceberg_demo_run_20260418_232641_clean.log

## Log artifacts

- Run log: .artifacts/iceberg_demo_run_20260418_232641.log
- Clean log: .artifacts/iceberg_demo_run_20260418_232641_clean.log
- Compact clean log: .artifacts/iceberg_demo_run_20260418_232641_clean_compact.log

