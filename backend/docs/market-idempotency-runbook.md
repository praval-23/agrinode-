# AgriNode local market idempotency fixture

This runbook describes a future local test run. **The PostgreSQL cluster has not been started, migrations have not been applied, and the SQL fixture has not been executed. Run those steps only after separate approval.**

## Coverage and limitations

The SQL fixture applies the exact repository migrations 002 and 003 to a disposable PostgreSQL 17 database and calls the real replay, lease, run-registration, page-commit, and lease-release RPCs. It performs four completed replay passes with distinct replay IDs and checks source identity sets, deterministic price and dimension values, row ID and timestamp preservation, counters, reporting-date coverage, original-state isolation, lease cleanup, and completed-ID protection. It also checks malformed-row and mismatched-date failures against complete before/after price-row snapshots.

[market-idempotency-fixture.test.ts](../test/market-idempotency-fixture.test.ts) separately passes fixed synthetic records through the production normalizer. It checks canonical identity, legitimate price variants, exact duplicates, malformed values, normalization failures, source-key collisions, and date mismatch. Existing engine tests exercise engine collision handling with an in-memory fake database.

This is **not** full TypeScript engine/repository integration coverage. The SQL fixture invokes PostgreSQL RPCs directly; it does not run `MarketSyncEngine`, normalization in the database fixture, or the Supabase/PostgREST repository. SQL fixture keys are deterministic test keys satisfying database constraints; they are not generated from the TypeScript raw-record fingerprint. Physical storage and PostgreSQL tuple/WAL statistics are diagnostic, not logical idempotency assertions. The repository has no PostgreSQL driver or local Supabase test stack, and this work adds no package dependency.

## Authentication and safety

- The cluster is initialized with `--auth-local=scram-sha-256` and `--auth-host=scram-sha-256`; the `postgres` role password is initialized using `initdb --pwfile`.
- Passwords are generated randomly in memory. The password is never printed, placed on a command line, committed, or written to a log. The temporary `initdb` password file and persistent libpq password file are created with an owner-only Windows ACL. PostgreSQL's libpq password file contains the password in cleartext, so the script verifies its ACL before use. The `initdb` file is removed after initialization; the libpq file is removed only after a verified successful `Stop`.
- The libpq credential file is kept under `%LOCALAPPDATA%\AgriNode\market-idempotency-pg17\` while the isolated cluster is running, and its path is set internally as `PGPASSFILE`. Externally configured PostgreSQL/Supabase/API variables, including `PGPASSWORD` and `PGPASSFILE`, are rejected without printing their values.
- Every harness connection uses host `127.0.0.1`, port `55432`, user `postgres`, and database `postgres` or `agrinode_market_idempotency_test`. The harness accepts no database URL.
- Before database operations, the script verifies the PostgreSQL 17 server executable, PID, command line, loopback listener, port, database identity, SCRAM password type, SCRAM-only parsed host/local authentication rules, and exact isolated data directory. SQL independently verifies database, address, port, server major version, and data directory.
- `Stop` does not require the fixture database. It verifies the isolated cluster through the `postgres` maintenance database and process identity, then stops only the verified dedicated data directory. It does not inspect, stop, or modify the default PostgreSQL service on port 5432.
- The default Windows service `postgresql-x64-17` must remain untouched. No API credentials, Supabase credentials, external network requests, or government API calls are used.
- `Start` refuses an existing data directory, credential file, or occupied test port. If `initdb` fails, its temporary password file and unused libpq credential file are removed while any partial data directory is retained for inspection. If initialization succeeds but server startup or identity verification fails, the protected libpq file is retained for recovery. `Stop` removes that file only after verified shutdown and intentionally retains cluster data and logs.
- Fixture setup requires an empty migration-only market database. The harness has no cleanup, pruning, `VACUUM`, `REINDEX`, or drop operation.

## Migration integrity

Before applying either migration, `ApplyMigrations` computes and verifies both SHA-256 checksums. It aborts before applying either migration if one is missing or differs. `Run` repeats this checksum preflight so the RPC tests cannot silently run against changed migration files:

| File | Required SHA-256 |
|---|---|
| `002_market_intelligence.sql` | `1F888B5179B39BBE79F15061DE2D367E9CF434E1F9172544E7852DC449D1CF56` |
| `003_market_historical_replay.sql` | `52A132E17292A1D6C99B7F1FA80A9716CF0DDE92E0E2415DC35DD8485B053278` |

Both supplied migration files were checked during this correction and match those hashes. They are not modified by the harness.

## RPC compatibility and fixture values

Before setup or any replay pass, the fixture resolves all six RPC signatures with `to_regprocedure`, checks each declared result type/set-returning shape against `pg_proc`, and checks the deterministic date range against the migration's date restrictions. Calls use the migration 003 signatures and positional argument order:

| RPC | Arguments in fixture order | Return / checked behavior |
|---|---|---|
| `market_initialize_historical_replay` | `(uuid replay_id, date start, date through)` | Table result; `initialized` must be true. Reusing completed IDs must raise SQLSTATE `55000`. |
| `market_get_historical_replay_window` | `(uuid replay_id)` | Table result; verifies the registered immutable window through the RPC because the replay table is not directly granted to `service_role`. |
| `market_claim_historical_replay_lease` | `(text sync_key, uuid owner, integer seconds)` | `bigint` generation; fixture uses 120 seconds, within the migration’s 30–3600 range. |
| `market_begin_historical_replay_run` | `(text sync_key, uuid owner, bigint generation, uuid run_id, date required_from, date required_through)` | `boolean`; must be true for exact registered window. |
| `market_commit_sync_page` | `(text sync_key, uuid owner, bigint generation, uuid run_id, date expected_date, integer offset, bigint source_total, integer returned_count, integer rejected_count, integer deduplicated_count, jsonb records, date next_date, integer next_offset)` | `integer` upsert count. Each page’s JSON rows plus rejected and deduplicated counts equal returned rows; replay pages have zero rejects, complete single-page date coverage, offset zero, and no more than 1,000 upstream rows. |
| `market_release_sync_lease` | `(text sync_key, uuid owner, bigint generation, uuid run_id, text final_status, text error_code, text error_message, timestamptz next_attempt_at)` | `boolean`; successful passes require full range completion, no failed pages/rejections, and release the lease. Invalid-input passes finish as partial and release the lease. |

The three completed dates are 2025-11-18 through 2025-11-20 (a three-day inclusive window, less than the migration’s seven-day maximum and earlier than the current reporting cutoff). Each successful per-date call uses `source_total = returned_count`, offset 0, `next_reporting_date = expected_reporting_date + 1`, and next offset 0. Deduplication counts match the exact duplicate raw rows; the JSON array contains only unique normalized fixture identities. The malformed-row assertion expects SQLSTATE `23502`; the mismatched-date assertion expects `22023`. Existing migration constraints are not weakened.

Synthetic UUIDs are valid UUID values. Commodity and location IDs are inserted before price commits and satisfy their foreign keys. Source is `data.gov.in`; resource ID, source keys, and observation keys are non-empty and satisfy migration checks; composite identity is unique. Unit verification is false, so `original_unit` may be present without violating the unit check. Price rows use only the defined schema fields and fixed decimal values.

## Expected results and diagnostics

| Pass | Unique stored identities | Raw input rows | Exact duplicates |
|---|---:|---:|---:|
| 1 — initial | 4 | 4 | 0 |
| 2 — reordered, with repeated rows | 4 | 7 | 3 |
| 3 — one new identity | 5 | 5 | 0 |
| 4 — reordered expanded set, with repeated rows | 5 | 9 | 4 |

Every successful run must exist, finish successfully, and contain exactly three requested/succeeded pages, zero failed pages/rejections, the expected received/upserted/deduplicated counts, and reporting/required date coverage from 2025-11-18 through 2025-11-20. Each replay state must finish at 2025-11-21 with offset zero, latest date 2025-11-20, successful freshness metadata, and no lease owner or expiry. The original `state:karnataka` row image must remain byte-for-byte identical through setup, every pass, and invalid-input handling.

The fixture compares the complete expected source-identity set after each pass and every persisted price business value to the static records. It preserves row IDs and `first_retrieved_at` across repeated identities; it expects `last_retrieved_at`, `last_sync_run_id`, and dimension `last_seen_at` to advance under current SQL behavior. Both Tomato price variants remain distinct despite sharing an observation key.

For each invalid input, the fixture compares every price-row column before and after the failed commit, verifies cursor non-advancement, checks original-state isolation, then verifies a partial run and a released lease. These invalid replay IDs are separate and incomplete; no completed cursor is reset or reused.

Diagnostics report market application tables and tuple statistics separately from `market_idempotency_fixture` harness-table storage and tuple statistics. They capture table/index/total relation bytes, index definitions and use, tuple insert/update/HOT/dead-tuple estimates, run counters, and cluster WAL counters before and after each pass. The database-wide size includes both groups and is reported separately. PostgreSQL statistics can lag and are cumulative; physical sizes or counters are never treated as proof of logical idempotency. Autovacuum is disabled only on the dedicated test cluster.

## Prerequisites

- Windows PowerShell, existing Node.js dependencies under `backend\node_modules`, and PostgreSQL 17 binaries under `C:\Program Files\PostgreSQL\17\bin`.
- Run `initdb` from a non-elevated Windows account.
- Free loopback port 55432 and enough per-user disk space for a disposable cluster.
- A fresh PowerShell process with no external database, Supabase, government API, or libpq connection variables set. The guard reports names only, never values.
- No production or temporary Supabase URL is accepted or used.

## Execution runbook — wait for separate approval

These are instructions only. They were **not** executed during this correction.

### 1. Confirm the default service and test port

```powershell
Set-Location C:\Users\admin\agri
Get-Service postgresql-x64-17 | Select-Object Name, Status
Get-NetTCPConnection -State Listen -LocalPort 55432 -ErrorAction SilentlyContinue
```

The default service may be running; leave it running. Port 55432 must be unused. Do not issue `Stop-Service`, `Restart-Service`, or `pg_ctl` against the default service.

### 2. Create and start the isolated SCRAM-authenticated instance

```powershell
.\backend\scripts\market-idempotency.ps1 -Action Start
.\backend\scripts\market-idempotency.ps1 -Action VerifyCluster
```

Expected output confirms the verified PostgreSQL 17 cluster on `127.0.0.1:55432` and the dedicated `%LOCALAPPDATA%\AgriNode\market-idempotency-pg17\data` directory. `Start` creates SCRAM-SHA-256 local and host rules, uses an owner-only temporary password file for initialization, and binds only to loopback. It does not create a database or apply migrations.

### 3. Bootstrap the disposable database and roles

```powershell
.\backend\scripts\market-idempotency.ps1 -Action Bootstrap
```

This creates only the three `NOLOGIN` compatibility roles and `agrinode_market_idempotency_test` in the verified cluster. It refuses to use an existing target database or compatibility roles.

### 4. Verify migration hashes and apply migrations unchanged

```powershell
.\backend\scripts\market-idempotency.ps1 -Action VerifyCluster
.\backend\scripts\market-idempotency.ps1 -Action ApplyMigrations
```

The action verifies both approved SHA-256 values **before applying either migration**, then applies 002 followed by 003 unchanged. If a checksum differs or a migration fails, preserve the isolated instance for review.

### 5. Run deterministic tests and capture measurements

```powershell
.\backend\scripts\market-idempotency.ps1 -Action Run
```

Expected output includes four pass notices (4, 4, 5, 5 identities) and invalid-input cursor-protection confirmation. Diagnostics are captured before and after each pass, plus after invalid inputs, in a timestamped log under `%LOCALAPPDATA%\AgriNode\market-idempotency-results\`. On fixture failure, the test process aborts immediately; the isolated server remains running and the protected credential file and logs are retained so `Stop` can be used safely.

The normalizer-only test can be run separately without a database or network request:

```powershell
Set-Location C:\Users\admin\agri\backend
.\node_modules\.bin\tsx.cmd --test .\test\market-idempotency-fixture.test.ts
```

This tests the production normalizer, not PostgreSQL or the Supabase repository. Existing engine tests use a fake database.

Read-only diagnostics can be captured again:

```powershell
Set-Location C:\Users\admin\agri
.\backend\scripts\market-idempotency.ps1 -Action Diagnostics
```

### 6. Stop only the verified isolated instance

```powershell
Set-Location C:\Users\admin\agri
.\backend\scripts\market-idempotency.ps1 -Action Stop
```

`Stop` verifies the server through the `postgres` maintenance database and checks `pg_ctl` PID, executable path, command line/data directory, and loopback port ownership. It does not require `agrinode_market_idempotency_test` to exist, so it remains usable after Bootstrap or migration failure. After successful shutdown it removes the protected libpq password file; it retains the data directory and logs. It never controls the default service.

## Identity-policy documentation note

The implementation hashes canonicalized raw record contents, including prices and any provider record ID, to form `source_record_key`; the provider ID is also stored separately in `source_record_id`. The unique database constraint uses `(source, source_resource_id, source_record_key)`. This is not a switch to provider-ID identity. The migration comment wording that suggests provider IDs are used directly does not match actual implementation; clarify it in a separately approved migration/documentation phase. The fixture retains the established identity policy and distinct legitimate price variants.
