\set ON_ERROR_STOP on

SELECT
  current_database() = 'agrinode_market_idempotency_test'
  AND inet_server_addr() = '127.0.0.1'::inet
  AND inet_server_port() = 55432
  AND current_setting('server_version_num')::integer / 10000 = 17
  AND replace(current_setting('data_directory'), chr(92), '/')
    = replace(:'expected_data_dir', chr(92), '/') AS fixture_target_ok
\gset
\if :fixture_target_ok
\else
\echo 'Refusing diagnostics: database, address, port, PostgreSQL version, or data directory did not match.'
\quit 3
\endif

SELECT pg_catalog.pg_stat_clear_snapshot();

\echo '--- Market relation storage (bytes) ---'
SELECT
  c.relname,
  pg_catalog.pg_relation_size(c.oid) AS main_fork_bytes,
  pg_catalog.pg_table_size(c.oid) AS table_bytes_including_toast,
  pg_catalog.pg_indexes_size(c.oid) AS indexes_bytes,
  pg_catalog.pg_total_relation_size(c.oid) AS total_relation_bytes
FROM pg_catalog.pg_class AS c
JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relname IN (
    'market_commodities', 'market_commodity_aliases', 'market_locations',
    'market_price_records', 'market_sync_runs', 'market_sync_state',
    'market_sync_replay_windows', 'market_sync_replay_function_backup'
  )
ORDER BY c.relname;

\echo '--- Fixture harness relation storage (not market-table storage) ---'
SELECT
  c.relname,
  pg_catalog.pg_relation_size(c.oid) AS main_fork_bytes,
  pg_catalog.pg_table_size(c.oid) AS table_bytes_including_toast,
  pg_catalog.pg_indexes_size(c.oid) AS indexes_bytes,
  pg_catalog.pg_total_relation_size(c.oid) AS total_relation_bytes
FROM pg_catalog.pg_class AS c
JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
WHERE n.nspname = 'market_idempotency_fixture'
  AND c.relkind IN ('r', 'p')
ORDER BY c.relname;

\echo '--- Market application versus fixture harness storage summary ---'
SELECT
  'market_application_tables' AS storage_category,
  coalesce(sum(pg_catalog.pg_table_size(c.oid)), 0) AS table_bytes_including_toast,
  coalesce(sum(pg_catalog.pg_indexes_size(c.oid)), 0) AS indexes_bytes,
  coalesce(sum(pg_catalog.pg_total_relation_size(c.oid)), 0) AS total_relation_bytes
FROM pg_catalog.pg_class AS c
JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relkind IN ('r', 'p')
  AND c.relname IN (
    'market_commodities', 'market_commodity_aliases', 'market_locations',
    'market_price_records', 'market_sync_runs', 'market_sync_state',
    'market_sync_replay_windows', 'market_sync_replay_function_backup'
  )
UNION ALL
SELECT
  'fixture_harness_tables' AS storage_category,
  coalesce(sum(pg_catalog.pg_table_size(c.oid)), 0) AS table_bytes_including_toast,
  coalesce(sum(pg_catalog.pg_indexes_size(c.oid)), 0) AS indexes_bytes,
  coalesce(sum(pg_catalog.pg_total_relation_size(c.oid)), 0) AS total_relation_bytes
FROM pg_catalog.pg_class AS c
JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
WHERE n.nspname = 'market_idempotency_fixture'
  AND c.relkind IN ('r', 'p');

\echo '--- Market-price index definitions, usage, and sizes ---'
SELECT
  i.indexrelid::regclass AS index_name,
  pg_catalog.pg_get_indexdef(i.indexrelid) AS definition,
  i.indisunique AS is_unique,
  i.indisprimary AS is_primary,
  pg_catalog.pg_get_expr(i.indpred, i.indrelid) AS predicate,
  pg_catalog.pg_relation_size(i.indexrelid) AS bytes,
  coalesce(s.idx_scan, 0) AS idx_scan,
  coalesce(s.idx_tup_read, 0) AS idx_tup_read,
  coalesce(s.idx_tup_fetch, 0) AS idx_tup_fetch
FROM pg_catalog.pg_index AS i
JOIN pg_catalog.pg_class AS t ON t.oid = i.indrelid
JOIN pg_catalog.pg_namespace AS n ON n.oid = t.relnamespace
LEFT JOIN pg_catalog.pg_stat_user_indexes AS s ON s.indexrelid = i.indexrelid
WHERE n.nspname = 'public'
  AND t.relname = 'market_price_records'
ORDER BY pg_catalog.pg_relation_size(i.indexrelid) DESC;

\echo '--- Table tuple and dead-tuple statistics ---'
SELECT
  relname,
  n_live_tup,
  n_dead_tup,
  n_tup_ins,
  n_tup_upd,
  n_tup_hot_upd,
  n_tup_del,
  last_autovacuum,
  last_analyze
FROM pg_catalog.pg_stat_user_tables
WHERE schemaname = 'public'
  AND relname LIKE 'market_%'
ORDER BY relname;

\echo '--- Fixture harness tuple statistics (not market data writes) ---'
SELECT
  relname,
  n_live_tup,
  n_dead_tup,
  n_tup_ins,
  n_tup_upd,
  n_tup_hot_upd,
  n_tup_del,
  last_autovacuum,
  last_analyze
FROM pg_catalog.pg_stat_user_tables
WHERE schemaname = 'market_idempotency_fixture'
ORDER BY relname;

\echo '--- Fixture price identity counts ---'
SELECT
  count(*) AS stored_price_rows,
  count(DISTINCT (source, source_resource_id, source_record_key)) AS unique_composite_identities
FROM public.market_price_records
WHERE source_resource_id = 'phase-3o-b-local-fixture';

SELECT source, source_resource_id, source_record_key, count(*) AS copies
FROM public.market_price_records
WHERE source_resource_id = 'phase-3o-b-local-fixture'
GROUP BY source, source_resource_id, source_record_key
HAVING count(*) > 1;

\echo '--- Fixture run counters and date coverage ---'
SELECT
  sync_key,
  status,
  pages_succeeded,
  records_received,
  records_upserted,
  records_deduplicated,
  from_reporting_date,
  through_reporting_date,
  completed_at
FROM public.market_sync_runs
WHERE sync_key LIKE 'test:market-replay:%'
ORDER BY started_at, id;

\echo '--- Isolated-cluster WAL statistics (cumulative) ---'
SELECT wal_records, wal_fpi, wal_bytes, stats_reset
FROM pg_catalog.pg_stat_wal;

\echo '--- Isolated database total size ---'
SELECT pg_catalog.pg_database_size(current_database()) AS database_size_bytes;
