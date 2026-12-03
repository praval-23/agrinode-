# Phase 3O-C local validation and benchmark

This is a proposal, not authorization to execute. The implementation and static validation are offline-only. Do not execute SQL, connect to a database, start/stop PostgreSQL, or use external APIs until separately approved.

## Isolated clusters and identities

Never use or inspect the Phase 3O-B cluster on port `55432`. It must remain untouched. Provision separate PostgreSQL 17.12 clusters, on distinct data directories and loopback ports:

| Purpose | Port | Data directory (example) | Database identity |
| --- | ---: | --- | --- |
| Legacy reference | `55442` | `C:\pgdata\phase3oc\reference-rN` | `agrinode_market_write_reference_{5|10000|50000}_r{1|2|3}` |
| Migration 004 treatment | `55443` | `C:\pgdata\phase3oc\treatment-rN` | `agrinode_market_write_treatment_{5|10000|50000}_r{1|2|3}` |
| Rollback/reapplication rehearsal | `55444` | `C:\pgdata\phase3oc\rollback-r1` | `agrinode_market_write_rollback_r1` |

`N` in the example paths is the replication number. The paths must be different, outside the repository, and match the actual `data_directory` reported by each target. Confirm exact server/database/data-directory identity during the separately approved setup. The benchmark harness refuses to provision, start, stop, restart, or delete clusters or databases. The reference and treatment databases must be empty and have migrations 002 and 003 only before the benchmark. The rollback database is a separate rehearsal target, never a benchmark target.

Reference and treatment paired databases use identical PostgreSQL build `170012`, relevant server settings, scale, replication number, fixture data, pass order, duplicate placement, per-date page calls, and one transaction per page. Reference uses [market_idempotency_reference_fixture.sql](../src/db/market_idempotency_reference_fixture.sql) and the legacy integer RPC. Treatment applies [004_market_ingestion_write_optimization.sql](../src/db/004_market_ingestion_write_optimization.sql), runs [004_market_ingestion_write_optimization_validation.sql](../src/db/004_market_ingestion_write_optimization_validation.sql), then uses [market_idempotency_optimized_fixture.sql](../src/db/market_idempotency_optimized_fixture.sql). The treatment fixture itself requires migration 004; the reference fixture rejects V2 functions and requires the legacy integer result. Do not use the Phase 3O-B fixture or logs.

## Separate approval-gated provisioning

[market-ingestion-write-optimization-provision.ps1](../scripts/market-ingestion-write-optimization-provision.ps1) is a separate provisioning utility; it is not called by the benchmark harness and has not been run. It is intentionally capable of creating directories, running `initdb`, starting new servers, creating databases, and applying only migrations 002 and 003. Execute it only after separate explicit approval. It requires `-AuthorizeProvisioning`, a non-empty audit authorization ID, and the exact interactive confirmation `PROVISION-PHASE-3O-C-CLUSTERS`.

Provisioning requires a new empty data root and an already-existing, separate log root, both outside the repository. The approved PostgreSQL binary directory must be a single PostgreSQL 17.12 installation. It refuses to reuse any of its three exact data-directory names, occupied target ports, non-private credential files, external connection environment variables, a PostgreSQL executable other than 17.12, or baseline migration checksum mismatches. It uses only ports 55442, 55443, and 55444, listens on `127.0.0.1` only, and verifies PID file, exact executable path, process command line, port, and listener ownership before database setup. It does not inspect, connect to, or alter ports 55432 or 5432.

Pass absolute paths for one approved PostgreSQL 17.12 `bin` directory, the new data root, the existing log root, an ACL-restricted `initdb` password file, and a separate ACL-restricted libpq passfile. The passfile must contain local `postgres` credentials for each approved port; the password file and passfile must grant protected full control only to the current Windows user. Do not put either credential file, its contents, or passwords in the repository, logs, or ZIP. The script creates nine paired reference/treatment databases (three scales by three replications) plus one rollback database, all with migrations 002 and 003. It never removes data or stops a cluster. Any failure can leave a partially initialized directory or started server; the audit JSON and split stdout/stderr logs record the state, and cleanup is deliberately manual and separately approved.

Example command shape, not authorization to run:

```powershell
.\backend\scripts\market-ingestion-write-optimization-provision.ps1 `
  -PostgresBinDirectory 'C:\approved\pgsql-17.12\bin' `
  -DataRoot 'C:\pgdata\phase3oc' `
  -LogRoot 'C:\pglogs\phase3oc' `
  -InitdbPasswordFile 'C:\secure\phase3oc-initdb.txt' `
  -CredentialPassfile 'C:\secure\phase3oc.pgpass' `
  -AuthorizationId '<approved-id>' `
  -AuthorizeProvisioning
```

## Approval-gated harness

After separate written approval, run the provisioning procedure above, then run [market-ingestion-write-optimization-benchmark.ps1](../scripts/market-ingestion-write-optimization-benchmark.ps1) from PowerShell with:

- the absolute `psql.exe` and `postgres.exe` paths from the approved PostgreSQL 17.12 installation, an approved local role, and the private local passfile (the harness uses `psql -w` and stores no passwords);
- scale and replication number;
- exact reference/treatment data-directory paths;
- an existing, separate log root outside the repository;
- both `-AuthorizeDatabaseExecution` and `-AuthorizeBenchmarkRun`, plus the approval ID;
- the exact interactive confirmation `RUN-PHASE-3O-C-LOCAL-BENCHMARK`.

Before any SQL command, the benchmark harness checks the required SQL SHA-256 values, distinct existing data directories, and listeners on `55442`/`55443`. It never addresses port `55432` or `5432`, and it does not provision, start, stop, or remove databases or data files. It verifies database, port, server version, loopback address, actual `data_directory`, PID-file identity, exact server executable and process command line, and loopback-only listener ownership on each target. Treatment must be a clean migrations-002/003-only database with empty market tables before migration 004 runs. Any checksum, identity, SQL, or native-process failure stops the sequence. Each native process has separately captured stdout and stderr under a unique run directory; successful stderr notices are retained without being treated as failures, nonzero exits fail explicitly, and prior logs are never overwritten. Both harnesses clear inherited `PG*` variables during native database operations, set only the approved passfile/application name, and restore the original process environment even on exceptions.

The benchmark runs each arm's fixture setup once, then four passes with one transaction per date page. It alternates arm order by replication number. Use three fresh paired database sets for the 10,000- and 50,000-identity measurements; do not reuse fixture schemas or pass identities. The small five-identity treatment run also invokes behavioral validation. The harness does not run rollback; rollback/reapplication is a separate clone-only rehearsal.

## Fixture parity and expected counters

The deterministic reference fixture is based only on migrations 002 and 003. The reference and optimized fixtures use the same canonical source identities, all business values, price variants, dimension identities/values, page boundaries, input order, duplicates, transaction boundaries, and scale. The fixture schemas and RPC handling differ by design. Each scale and replication number requires a fresh pair.

Scale five follows the established four-pass case: raw input counts `4, 7, 5, 9`, candidate counts `4, 4, 5, 5`, and within-pass duplicates `0, 3, 0, 4`.

| Pass | Raw inputs | Valid candidates | Treatment inserts | Treatment updates | Treatment unchanged | Within-pass duplicates | Final unique identities |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 4 | 4 | 4 | 0 | 0 | 0 | 4 |
| 2 | 7 | 4 | 0 | 0 | 4 | 3 | 4 |
| 3 | 5 | 5 | 1 | 0 | 4 | 0 | 5 |
| 4 | 9 | 5 | 0 | 0 | 5 | 4 | 5 |
| **Total** | **25** | **18** | **5** | **0** | **13** | **7** | **5** |

These are expected assertions, not measured results. Required small-fixture aggregate: 25 raw inputs, 7 within-pass duplicates, 18 valid unique candidates, 5 actual inserts, 0 updates, 13 unchanged candidates, 5 final unique identities, and 0 duplicate stored identities. The reference legacy RPC must continue returning committed valid unique candidates, not actual mutations. For 10,000 and 50,000 identities, every pass submits every identity once: pass 1 inserts all, passes 2–4 leave all unchanged. No scale is permitted to change identity or business values between arms.

## Measurements and correctness gates

Automatically capture before pass 1 and after every pass on both arms: database size; price heap, table, index, and total sizes; storage for every `market_%` table relation; cluster WAL records, full-page images, and bytes; live/dead tuple estimates; inserts, updates, HOT updates; index scan/read/fetch counts and index sizes; vacuum/analyze activity and modification estimates; run counters; and duplicate identity count and rows. `pg_stat_wal` is cluster-wide: use otherwise idle, separate clusters and report deltas without resetting statistics. Note autovacuum/analyze activity; do not disable it or run `VACUUM`, `REINDEX`, or statistics resets.

The harness writes page-level and pass-level elapsed durations as separate records to each arm's `timings.csv`. Timers stop before the diagnostic snapshot; snapshot collection has separate native-process logs and is excluded from both measurements. Report arm, scale, replication, pass/page, server settings, elapsed time, and diagnostic measurement time. Compare median and p95 latency over at least three fresh paired runs at the two larger scales. Do not state a performance improvement until repeated measurements establish variance.

Correctness acceptance includes:

1. The scale-five aggregate and per-pass results above.
2. Stable canonical source identities, observation keys, price variants, IDs, and `first_retrieved_at`; `last_retrieved_at` and `last_sync_run_id` change only on insert/material price writes and are **not exact last-observed metadata** after migration 004.
3. Material changes yield one update; null-safe unchanged values and NULL/default-equivalent `variety` and `unit_verified` payloads stay unchanged.
4. Empty completed dates advance only explicitly named checked-date coverage, not latest price availability or price-bearing reporting dates.
5. Invalid candidates remain invalid even when their identity already exists; stale lease generations, invalid candidates, failed multi-record pages, and uncertain/retried commits do not advance counters or cursors inconsistently.
6. Legacy RPC return values preserve committed candidate semantics; historical mutation counters remain `NULL` until known, and are invalidated when post-rollback legacy synchronization changes `records_upserted`.
7. Conditional dimension RPCs preserve unchanged timestamps and resolve every requested ID, including concurrent insert conflicts.
8. Existing indexes and service-role write restrictions remain unchanged.

## Controlled concurrency plan

Use only a fresh, isolated treatment database with approved test roles and no production credentials. After verifying the standard lease-generation and page-cursor preconditions, synchronize two client sessions so both submit the same candidate identity concurrently while holding valid independent leases for distinct sync keys. Repeat with a material variant and with an unchanged candidate. Assert exactly one stored identity per unique key, accurate aggregate inserted/updated/unchanged counts, stable ID/first-retrieved timestamp, and no lost cursor/run updates. In a separate case, hold one transaction after candidate classification while the other waits on the existing advisory lock; prove the second classifies only after the first commit. A stale lease generation must be rejected. A failure injected before commit must leave both page data and cursor/counters unchanged. Capture SQLSTATEs and lock-wait observations. Do not remove or bypass lease fencing, advisory locking, or permission restrictions. This is a proposed test sequence; concurrency behavior remains unmeasured until approved.

## Rollback and reapplication rehearsal

Use only the separate port-`55444` rollback cluster and database. Before migration 004, run [004_market_ingestion_write_optimization_rollback_seed.sql](../src/db/004_market_ingestion_write_optimization_rollback_seed.sql) to create a completed pre-migration historical run under `test:phase-3oc-rollback-historical:`. Then apply migration 004 and run the catalog checks. Run [004_market_ingestion_write_optimization_rollback_rehearsal_seed.sql](../src/db/004_market_ingestion_write_optimization_rollback_rehearsal_seed.sql) to add a known run with actual counters and coverage, so rollback clearing and legacy invalidation are testable. After separate approval, run [004_market_ingestion_write_optimization_rollback.sql](../src/db/004_market_ingestion_write_optimization_rollback.sql), followed by [004_market_ingestion_write_optimization_rollback_validation.sql](../src/db/004_market_ingestion_write_optimization_rollback_validation.sql) with `validation_phase=post_rollback`. That validator checks the legacy integer RPC and service-role-only grant, removal of V2 endpoints, cleared coverage, removed last-material-write comments, preserved `NULL` historical counters, and the counter-invalidation trigger. Inside a transaction that it rolls back, it changes one run's `records_upserted` and asserts all actual-mutation counters become `NULL`.

Then reapply migration 004 once on the same rehearsal clone and run the rollback validator with `validation_phase=post_reapplication`. Verify V2 and wrapper grants, implementation boundary, restored material-write column comments, and continued `NULL` counters/coverage for the specifically seeded historical run. Do not rerun the rollback script against a benchmark arm. Do not claim reapplication safety until both post-state validators pass. All SQL in this section is proposal-only and awaits approval.

## Limitations

The small fixture checks correctness, not realistic latency, lock contention, page splits, index-cache pressure, WAL volume, or autovacuum behavior. The generated 10,000/50,000 workloads remain synthetic. Runtime SQL parsing, PostgreSQL concurrency behavior, rollback/reapplication, provisioning, and benchmark measurements are intentionally unverified offline.
