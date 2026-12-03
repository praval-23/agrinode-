\set ON_ERROR_STOP on

\if :{?recovery_mode}
\else
\set recovery_mode rehearsal
\endif
\if :{?authorize_permanent_recovery}
\else
\set authorize_permanent_recovery no
\endif

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '45s';

SELECT
  set_config('agri.recovery_mode', :'recovery_mode', true) AS recovery_mode_config,
  set_config(
    'agri.recovery_authorization',
    :'authorize_permanent_recovery',
    true
  ) AS recovery_authorization_config,
  set_config(
    'agri.recovery_expected_data_dir',
    :'expected_data_dir',
    true
  ) AS recovery_data_directory_config
\gset

DO $recovery_mode_guard$
BEGIN
  IF NOT (
    current_setting('agri.recovery_mode') = 'rehearsal'
    OR (
      current_setting('agri.recovery_mode') = 'permanent'
      AND current_setting('agri.recovery_authorization')
        = 'I_AUTHORIZE_PERMANENT_RECOVERY'
    )
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'Recovery refused: use rehearsal mode, or explicitly authorize permanent recovery.';
  END IF;
END;
$recovery_mode_guard$;

SELECT CASE
  WHEN current_setting('agri.recovery_mode') = 'rehearsal' THEN 'true'
  ELSE 'false'
END AS recovery_is_rehearsal
\gset

DO $recovery_target_guard$
BEGIN
  IF (
    current_database() = 'agrinode_market_idempotency_test'
    AND host(inet_server_addr()) = '127.0.0.1'
    AND inet_server_port() = 55432
    AND current_setting('server_version_num')::integer = 170012
    AND replace(current_setting('data_directory'), chr(92), '/')
      = replace(current_setting('agri.recovery_expected_data_dir'), chr(92), '/')
  ) IS DISTINCT FROM TRUE THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = 'Recovery refused: database, address, port, PostgreSQL version, or data directory did not match.';
  END IF;
END;
$recovery_target_guard$;

LOCK TABLE
  public.market_commodities,
  public.market_commodity_aliases,
  public.market_locations,
  public.market_price_records,
  public.market_sync_runs,
  public.market_sync_state,
  public.market_sync_replay_windows,
  public.market_sync_replay_function_backup
IN ACCESS EXCLUSIVE MODE;

LOCK TABLE
  market_idempotency_fixture.records,
  market_idempotency_fixture.pass_inputs,
  market_idempotency_fixture.price_snapshots,
  market_idempotency_fixture.dimension_snapshots,
  market_idempotency_fixture.original_state_snapshot
IN ACCESS EXCLUSIVE MODE;

DO $recovery$
DECLARE
  v_schema_oid oid;
  v_table_names text[];
  v_index_names text[];
  v_column_names text[];
  v_constraint_names text[];
  v_backup_ids text[];
  v_backup_before jsonb;
  v_backup_after jsonb;
  v_rows_deleted bigint;
BEGIN
  SELECT n.oid
  INTO v_schema_oid
  FROM pg_catalog.pg_namespace AS n
  WHERE n.nspname = 'market_idempotency_fixture'
    AND n.nspowner = 'postgres'::regrole;
  IF v_schema_oid IS NULL THEN
    RAISE EXCEPTION 'Recovery refused: fixture schema is missing or has an unexpected owner';
  END IF;

  SELECT pg_catalog.array_agg(c.relname::text ORDER BY c.relname)
  INTO v_table_names
  FROM pg_catalog.pg_class AS c
  WHERE c.relnamespace = v_schema_oid
    AND c.relkind = 'r';
  IF v_table_names IS DISTINCT FROM ARRAY[
    'dimension_snapshots',
    'original_state_snapshot',
    'pass_inputs',
    'price_snapshots',
    'records'
  ]::text[] OR EXISTS (
    SELECT 1
    FROM pg_catalog.pg_class AS c
    WHERE c.relnamespace = v_schema_oid
      AND c.relkind NOT IN ('r', 'i')
  ) OR EXISTS (
    SELECT 1
    FROM pg_catalog.pg_proc AS p
    WHERE p.pronamespace = v_schema_oid
  ) THEN
    RAISE EXCEPTION 'Recovery refused: fixture relation or function inventory is unexpected';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_catalog.pg_class AS c
    WHERE c.relnamespace = v_schema_oid
      AND c.relkind = 'r'
      AND c.relowner <> 'postgres'::regrole
  ) OR (
    SELECT count(*)
    FROM pg_catalog.pg_class AS c
    WHERE c.relnamespace = v_schema_oid
      AND c.relkind = 'i'
  ) <> 6 OR EXISTS (
    SELECT 1
    FROM pg_catalog.pg_index AS i
    JOIN pg_catalog.pg_class AS index_class ON index_class.oid = i.indexrelid
    WHERE index_class.relnamespace = v_schema_oid
      AND NOT i.indisunique
  ) THEN
    RAISE EXCEPTION 'Recovery refused: fixture table ownership or index inventory is unexpected';
  END IF;

  SELECT pg_catalog.array_agg(c.relname::text ORDER BY c.relname)
  INTO v_index_names
  FROM pg_catalog.pg_class AS c
  WHERE c.relnamespace = v_schema_oid
    AND c.relkind = 'i';
  IF v_index_names IS DISTINCT FROM ARRAY[
    'dimension_snapshots_pkey',
    'original_state_snapshot_pkey',
    'pass_inputs_pkey',
    'price_snapshots_pkey',
    'records_pkey',
    'records_source_record_key_key'
  ]::text[] THEN
    RAISE EXCEPTION 'Recovery refused: fixture index names differ from the source definition';
  END IF;

  SELECT pg_catalog.array_agg(
    a.attname::text || ':' || pg_catalog.format_type(a.atttypid, a.atttypmod)
      || ':' || CASE WHEN a.attnotnull THEN 'not null' ELSE 'nullable' END
    ORDER BY a.attnum
  )
  INTO v_column_names
  FROM pg_catalog.pg_attribute AS a
  WHERE a.attrelid = 'market_idempotency_fixture.records'::regclass
    AND a.attnum > 0
    AND NOT a.attisdropped;
  IF v_column_names IS DISTINCT FROM ARRAY[
    'identity_key:text:not null',
    'commodity_id:uuid:not null',
    'commodity_name:text:not null',
    'normalized_commodity_name:text:not null',
    'location_id:uuid:not null',
    'location_key:text:not null',
    'market_name:text:not null',
    'district:text:not null',
    'reporting_date:date:not null',
    'minimum_price:numeric:not null',
    'maximum_price:numeric:not null',
    'modal_price:numeric:not null',
    'original_unit:text:not null',
    'source_record_id:text:not null',
    'observation_key:text:not null',
    'source_record_key:text:not null',
    'variety:text:not null',
    'grade:text:not null'
  ]::text[] THEN
    RAISE EXCEPTION 'Recovery refused: fixture records table columns differ from the source definition';
  END IF;

  SELECT pg_catalog.array_agg(
    a.attname::text || ':' || pg_catalog.format_type(a.atttypid, a.atttypmod)
      || ':' || CASE WHEN a.attnotnull THEN 'not null' ELSE 'nullable' END
    ORDER BY a.attnum
  )
  INTO v_column_names
  FROM pg_catalog.pg_attribute AS a
  WHERE a.attrelid = 'market_idempotency_fixture.pass_inputs'::regclass
    AND a.attnum > 0
    AND NOT a.attisdropped;
  IF v_column_names IS DISTINCT FROM ARRAY[
    'pass_number:integer:not null',
    'ordinal:integer:not null',
    'identity_key:text:not null'
  ]::text[] THEN
    RAISE EXCEPTION 'Recovery refused: fixture pass_inputs columns differ from the source definition';
  END IF;

  SELECT pg_catalog.array_agg(
    a.attname::text || ':' || pg_catalog.format_type(a.atttypid, a.atttypmod)
      || ':' || CASE WHEN a.attnotnull THEN 'not null' ELSE 'nullable' END
    ORDER BY a.attnum
  )
  INTO v_column_names
  FROM pg_catalog.pg_attribute AS a
  WHERE a.attrelid = 'market_idempotency_fixture.price_snapshots'::regclass
    AND a.attnum > 0
    AND NOT a.attisdropped;
  IF v_column_names IS DISTINCT FROM ARRAY[
    'pass_number:integer:not null',
    'source_record_key:text:not null',
    'row_id:uuid:not null',
    'commodity_id:uuid:not null',
    'market_location_id:uuid:not null',
    'variety:text:not null',
    'grade:text:nullable',
    'reporting_date:date:not null',
    'minimum_price:numeric:nullable',
    'maximum_price:numeric:nullable',
    'modal_price:numeric:nullable',
    'original_unit:text:nullable',
    'unit_verified:boolean:not null',
    'source:text:not null',
    'source_resource_id:text:not null',
    'source_record_id:text:nullable',
    'observation_key:text:not null',
    'first_retrieved_at:timestamp with time zone:not null',
    'last_retrieved_at:timestamp with time zone:not null',
    'last_sync_run_id:uuid:nullable'
  ]::text[] THEN
    RAISE EXCEPTION 'Recovery refused: fixture price_snapshots columns differ from the source definition';
  END IF;

  SELECT pg_catalog.array_agg(
    a.attname::text || ':' || pg_catalog.format_type(a.atttypid, a.atttypmod)
      || ':' || CASE WHEN a.attnotnull THEN 'not null' ELSE 'nullable' END
    ORDER BY a.attnum
  )
  INTO v_column_names
  FROM pg_catalog.pg_attribute AS a
  WHERE a.attrelid = 'market_idempotency_fixture.dimension_snapshots'::regclass
    AND a.attnum > 0
    AND NOT a.attisdropped;
  IF v_column_names IS DISTINCT FROM ARRAY[
    'pass_number:integer:not null',
    'entity_type:text:not null',
    'natural_key:text:not null',
    'business_values:jsonb:not null',
    'first_seen_at:timestamp with time zone:not null',
    'last_seen_at:timestamp with time zone:not null'
  ]::text[] THEN
    RAISE EXCEPTION 'Recovery refused: fixture dimension_snapshots columns differ from the source definition';
  END IF;

  SELECT pg_catalog.array_agg(
    a.attname::text || ':' || pg_catalog.format_type(a.atttypid, a.atttypmod)
      || ':' || CASE WHEN a.attnotnull THEN 'not null' ELSE 'nullable' END
    ORDER BY a.attnum
  )
  INTO v_column_names
  FROM pg_catalog.pg_attribute AS a
  WHERE a.attrelid = 'market_idempotency_fixture.original_state_snapshot'::regclass
    AND a.attnum > 0
    AND NOT a.attisdropped;
  IF v_column_names IS DISTINCT FROM ARRAY[
    'sync_key:text:not null',
    'row_image:jsonb:not null'
  ]::text[] THEN
    RAISE EXCEPTION 'Recovery refused: fixture original_state_snapshot columns differ from the source definition';
  END IF;

  IF (
    SELECT count(*)
    FROM pg_catalog.pg_attrdef AS d
    JOIN pg_catalog.pg_attribute AS a
      ON a.attrelid = d.adrelid
     AND a.attnum = d.adnum
    WHERE d.adrelid = 'market_idempotency_fixture.records'::regclass
  ) <> 2 OR NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_attrdef AS d
    JOIN pg_catalog.pg_attribute AS a
      ON a.attrelid = d.adrelid
     AND a.attnum = d.adnum
    WHERE d.adrelid = 'market_idempotency_fixture.records'::regclass
      AND a.attname = 'variety'
      AND pg_catalog.pg_get_expr(d.adbin, d.adrelid) = '''Local''::text'
  ) OR NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_attrdef AS d
    JOIN pg_catalog.pg_attribute AS a
      ON a.attrelid = d.adrelid
     AND a.attnum = d.adnum
    WHERE d.adrelid = 'market_idempotency_fixture.records'::regclass
      AND a.attname = 'grade'
      AND pg_catalog.pg_get_expr(d.adbin, d.adrelid) = '''FAQ''::text'
  ) THEN
    RAISE EXCEPTION 'Recovery refused: fixture record defaults differ from the source definition';
  END IF;

  SELECT pg_catalog.array_agg(
    table_class.relname::text || ':' || c.conname::text || ':' || c.contype::text
    ORDER BY table_class.relname, c.conname
  )
  INTO v_constraint_names
  FROM pg_catalog.pg_constraint AS c
  JOIN pg_catalog.pg_class AS table_class ON table_class.oid = c.conrelid
  WHERE table_class.relnamespace = v_schema_oid;
  IF v_constraint_names IS DISTINCT FROM ARRAY[
    'dimension_snapshots:dimension_snapshots_entity_type_check:c',
    'dimension_snapshots:dimension_snapshots_pkey:p',
    'original_state_snapshot:original_state_snapshot_pkey:p',
    'pass_inputs:pass_inputs_identity_key_fkey:f',
    'pass_inputs:pass_inputs_pass_number_check:c',
    'pass_inputs:pass_inputs_pkey:p',
    'price_snapshots:price_snapshots_pkey:p',
    'records:records_pkey:p',
    'records:records_source_record_key_key:u'
  ]::text[] THEN
    RAISE EXCEPTION 'Recovery refused: fixture constraints differ from the source definition';
  END IF;

  IF (
    SELECT count(*)
    FROM pg_catalog.pg_constraint AS c
    WHERE c.conrelid IN (
      SELECT rel.oid
      FROM pg_catalog.pg_class AS rel
      WHERE rel.relnamespace = v_schema_oid
        AND rel.relkind = 'r'
    )
  ) <> 9 OR (
    SELECT count(*)
    FROM pg_catalog.pg_constraint AS c
    WHERE c.contype = 'f'
      AND c.conrelid IN (
        SELECT rel.oid
        FROM pg_catalog.pg_class AS rel
        WHERE rel.relnamespace = v_schema_oid
          AND rel.relkind = 'r'
      )
  ) <> 1 OR NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_constraint AS c
    WHERE c.contype = 'f'
      AND c.conrelid = 'market_idempotency_fixture.pass_inputs'::regclass
      AND c.confrelid = 'market_idempotency_fixture.records'::regclass
      AND c.conkey = ARRAY[3]::smallint[]
      AND c.confkey = ARRAY[1]::smallint[]
  ) OR EXISTS (
    SELECT 1
    FROM pg_catalog.pg_constraint AS c
    WHERE c.contype = 'f'
      AND c.confrelid IN (
        SELECT rel.oid
        FROM pg_catalog.pg_class AS rel
        WHERE rel.relnamespace = v_schema_oid
          AND rel.relkind = 'r'
      )
      AND c.conrelid NOT IN (
        SELECT rel.oid
        FROM pg_catalog.pg_class AS rel
        WHERE rel.relnamespace = v_schema_oid
          AND rel.relkind = 'r'
      )
  ) OR EXISTS (
    SELECT 1
    FROM pg_catalog.pg_trigger AS t
    WHERE t.tgrelid IN (
      SELECT rel.oid
      FROM pg_catalog.pg_class AS rel
      WHERE rel.relnamespace = v_schema_oid
        AND rel.relkind = 'r'
    )
      AND NOT t.tgisinternal
  ) THEN
    RAISE EXCEPTION 'Recovery refused: fixture constraints, foreign-key dependencies, or triggers are unexpected';
  END IF;

  IF NOT pg_catalog.has_schema_privilege(
    'service_role', 'market_idempotency_fixture', 'USAGE'
  ) OR EXISTS (
    SELECT 1
    FROM pg_catalog.pg_class AS c
    WHERE c.relnamespace = v_schema_oid
      AND c.relkind = 'r'
      AND (
        NOT pg_catalog.has_table_privilege('service_role', c.oid, 'SELECT')
        OR NOT pg_catalog.has_table_privilege('service_role', c.oid, 'INSERT')
      )
  ) THEN
    RAISE EXCEPTION 'Recovery refused: fixture service_role grants differ from setup';
  END IF;

  IF (SELECT count(*) FROM market_idempotency_fixture.records) <> 5
    OR EXISTS (
      WITH expected(
        identity_key, commodity_id, commodity_name,
        normalized_commodity_name, location_id, location_key,
        market_name, district, reporting_date, minimum_price,
        maximum_price, modal_price, original_unit, source_record_id,
        observation_key, source_record_key, variety, grade
      ) AS (
        VALUES
          ('a', '71000000-0000-4000-8000-000000000001'::uuid, 'Tomato', 'tomato',
           '72000000-0000-4000-8000-000000000001'::uuid,
           'fixture-location-bangarpet', 'Bangarpet APMC', 'Kolar',
           DATE '2025-11-18', 1000::numeric, 1500::numeric, 1250::numeric,
           'quintal', 'synthetic-tomato-a',
           'fixture-observation-tomato-bangarpet-2025-11-18', 'fixture-source-a',
           'Local', 'FAQ'),
          ('b', '71000000-0000-4000-8000-000000000001'::uuid, 'Tomato', 'tomato',
           '72000000-0000-4000-8000-000000000001'::uuid,
           'fixture-location-bangarpet', 'Bangarpet APMC', 'Kolar',
           DATE '2025-11-18', 1050::numeric, 1550::numeric, 1300::numeric,
           'quintal', 'synthetic-tomato-b',
           'fixture-observation-tomato-bangarpet-2025-11-18', 'fixture-source-b',
           'Local', 'FAQ'),
          ('c', '71000000-0000-4000-8000-000000000002'::uuid, 'Onion', 'onion',
           '72000000-0000-4000-8000-000000000002'::uuid,
           'fixture-location-kolar', 'Kolar APMC', 'Kolar',
           DATE '2025-11-19', 700::numeric, 900::numeric, 800::numeric,
           'quintal', 'synthetic-onion-c',
           'fixture-observation-onion-kolar-2025-11-19', 'fixture-source-c',
           'Local', 'FAQ'),
          ('d', '71000000-0000-4000-8000-000000000001'::uuid, 'Tomato', 'tomato',
           '72000000-0000-4000-8000-000000000002'::uuid,
           'fixture-location-kolar', 'Kolar APMC', 'Kolar',
           DATE '2025-11-20', 1100::numeric, 1600::numeric, 1400::numeric,
           'quintal', 'synthetic-tomato-d',
           'fixture-observation-tomato-kolar-2025-11-20', 'fixture-source-d',
           'Local', 'FAQ'),
          ('e', '71000000-0000-4000-8000-000000000002'::uuid, 'Onion', 'onion',
           '72000000-0000-4000-8000-000000000001'::uuid,
           'fixture-location-bangarpet', 'Bangarpet APMC', 'Kolar',
           DATE '2025-11-20', 750::numeric, 950::numeric, 850::numeric,
           'quintal', 'synthetic-onion-e',
           'fixture-observation-onion-bangarpet-2025-11-20', 'fixture-source-e',
           'Local', 'FAQ')
      )
      SELECT 1
      FROM expected AS e
      LEFT JOIN market_idempotency_fixture.records AS r USING (identity_key)
      WHERE r.identity_key IS NULL
        OR pg_catalog.to_jsonb(r) IS DISTINCT FROM pg_catalog.to_jsonb(e)
    ) THEN
    RAISE EXCEPTION 'Recovery refused: fixture record count or synthetic payloads differ';
  END IF;

  IF (SELECT count(*) FROM market_idempotency_fixture.pass_inputs) <> 25
    OR (
      SELECT pg_catalog.array_agg(input.identity_key ORDER BY input.ordinal)
      FROM market_idempotency_fixture.pass_inputs AS input
      WHERE input.pass_number = 1
    ) IS DISTINCT FROM ARRAY['a', 'b', 'c', 'd']::text[]
    OR (
      SELECT pg_catalog.array_agg(input.identity_key ORDER BY input.ordinal)
      FROM market_idempotency_fixture.pass_inputs AS input
      WHERE input.pass_number = 2
    ) IS DISTINCT FROM ARRAY['b', 'a', 'a', 'c', 'c', 'd', 'd']::text[]
    OR (
      SELECT pg_catalog.array_agg(input.identity_key ORDER BY input.ordinal)
      FROM market_idempotency_fixture.pass_inputs AS input
      WHERE input.pass_number = 3
    ) IS DISTINCT FROM ARRAY['a', 'b', 'c', 'd', 'e']::text[]
    OR (
      SELECT pg_catalog.array_agg(input.identity_key ORDER BY input.ordinal)
      FROM market_idempotency_fixture.pass_inputs AS input
      WHERE input.pass_number = 4
    ) IS DISTINCT FROM ARRAY['e', 'b', 'a', 'a', 'c', 'c', 'd', 'e', 'd']::text[] THEN
    RAISE EXCEPTION 'Recovery refused: pass_inputs do not contain the exact 25 fixture rows';
  END IF;

  IF EXISTS (
    WITH expected(pass_number, ordinal, identity_key) AS (
      VALUES
        (1, 1, 'a'), (1, 2, 'b'), (1, 3, 'c'), (1, 4, 'd'),
        (2, 1, 'b'), (2, 2, 'a'), (2, 3, 'a'), (2, 4, 'c'),
        (2, 5, 'c'), (2, 6, 'd'), (2, 7, 'd'),
        (3, 1, 'a'), (3, 2, 'b'), (3, 3, 'c'), (3, 4, 'd'),
        (3, 5, 'e'),
        (4, 1, 'e'), (4, 2, 'b'), (4, 3, 'a'), (4, 4, 'a'),
        (4, 5, 'c'), (4, 6, 'c'), (4, 7, 'd'), (4, 8, 'e'),
        (4, 9, 'd')
    ),
    differences AS (
      SELECT 1 AS mismatch
      FROM (
        SELECT pass_number, ordinal, identity_key FROM expected
        EXCEPT ALL
        SELECT pass_number, ordinal, identity_key
        FROM market_idempotency_fixture.pass_inputs
      ) AS missing
      UNION ALL
      SELECT 1 AS mismatch
      FROM (
        SELECT pass_number, ordinal, identity_key
        FROM market_idempotency_fixture.pass_inputs
        EXCEPT ALL
        SELECT pass_number, ordinal, identity_key FROM expected
      ) AS unexpected
    )
    SELECT 1 FROM differences
  ) THEN
    RAISE EXCEPTION 'Recovery refused: pass_inputs differ from the exact 25 expected tuples';
  END IF;

  IF (SELECT count(*) FROM market_idempotency_fixture.price_snapshots) <> 0
    OR (SELECT count(*) FROM market_idempotency_fixture.dimension_snapshots) <> 0
    OR (SELECT count(*) FROM market_idempotency_fixture.original_state_snapshot) <> 1
    OR NOT EXISTS (
      SELECT 1
      FROM market_idempotency_fixture.original_state_snapshot AS snapshot
      JOIN public.market_sync_state AS state_row USING (sync_key)
      WHERE snapshot.sync_key = 'state:karnataka'
        AND snapshot.row_image - 'updated_at'
          = pg_catalog.to_jsonb(state_row) - 'updated_at'
        AND (snapshot.row_image ->> 'updated_at')::timestamptz
          = state_row.updated_at
    ) THEN
    RAISE EXCEPTION 'Recovery refused: fixture snapshots differ from the expected setup';
  END IF;

  IF (SELECT count(*) FROM public.market_sync_state) <> 1
    OR NOT EXISTS (
      SELECT 1
      FROM public.market_sync_state AS state_row
      WHERE state_row.sync_key = 'state:karnataka'
        AND state_row.scope = 'state'
        AND state_row.state_name = 'Karnataka'
        AND state_row.status = 'idle'
        AND state_row.next_reporting_date = DATE '2025-11-18'
        AND state_row.next_offset = 0
        AND state_row.latest_reporting_date IS NULL
        AND state_row.last_attempt_at IS NULL
        AND state_row.last_success_at IS NULL
        AND state_row.next_attempt_at IS NULL
        AND state_row.failure_count = 0
        AND state_row.last_error_code IS NULL
        AND state_row.last_error_message IS NULL
        AND state_row.last_run_id IS NULL
        AND state_row.lease_owner IS NULL
        AND state_row.lease_expires_at IS NULL
        AND state_row.lease_generation = 0
        AND state_row.updated_at =
          TIMESTAMPTZ '2026-11-26 20:28:31.493026+05:30'
    ) THEN
    RAISE EXCEPTION 'Recovery refused: the complete synthetic Karnataka state differs from the verified row';
  END IF;

  IF EXISTS (SELECT 1 FROM public.market_commodities)
    OR EXISTS (SELECT 1 FROM public.market_commodity_aliases)
    OR EXISTS (SELECT 1 FROM public.market_locations)
    OR EXISTS (SELECT 1 FROM public.market_price_records)
    OR EXISTS (SELECT 1 FROM public.market_sync_runs)
    OR EXISTS (SELECT 1 FROM public.market_sync_replay_windows) THEN
    RAISE EXCEPTION 'Recovery refused: market data, aliases, runs, or replay windows are not empty';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_catalog.pg_trigger AS trigger_row
    WHERE trigger_row.tgrelid = 'public.market_sync_state'::regclass
      AND (trigger_row.tgtype::integer & 8) <> 0
      AND NOT trigger_row.tgisinternal
  ) OR EXISTS (
    SELECT 1
    FROM pg_catalog.pg_rewrite AS rewrite_row
    WHERE rewrite_row.ev_class = 'public.market_sync_state'::regclass
      AND rewrite_row.ev_type = '4'
  ) THEN
    RAISE EXCEPTION 'Recovery refused: market_sync_state has a DELETE trigger or rule';
  END IF;

  IF (
    SELECT count(*)
    FROM pg_catalog.pg_constraint AS foreign_key
    WHERE foreign_key.contype = 'f'
      AND (
        foreign_key.conrelid = 'public.market_sync_state'::regclass
        OR foreign_key.confrelid = 'public.market_sync_state'::regclass
      )
  ) <> 2 OR NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_constraint AS foreign_key
    WHERE foreign_key.contype = 'f'
      AND foreign_key.conrelid = 'public.market_sync_state'::regclass
      AND foreign_key.confrelid = 'public.market_sync_runs'::regclass
      AND foreign_key.conname = 'market_sync_state_last_run_id_fkey'
      AND foreign_key.conkey = ARRAY[14]::smallint[]
      AND foreign_key.confkey = ARRAY[1]::smallint[]
      AND foreign_key.confdeltype = 'n'
      AND NOT foreign_key.condeferrable
      AND foreign_key.convalidated
  ) OR NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_constraint AS foreign_key
    WHERE foreign_key.contype = 'f'
      AND foreign_key.conrelid = 'public.market_sync_replay_windows'::regclass
      AND foreign_key.confrelid = 'public.market_sync_state'::regclass
      AND foreign_key.conname = 'market_sync_replay_windows_state_fk'
      AND foreign_key.conkey = ARRAY[2]::smallint[]
      AND foreign_key.confkey = ARRAY[1]::smallint[]
      AND foreign_key.confdeltype = 'a'
      AND foreign_key.condeferrable
      AND foreign_key.condeferred
      AND foreign_key.convalidated
  ) THEN
    RAISE EXCEPTION 'Recovery refused: market_sync_state foreign-key dependencies differ from migrations 002 and 003';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_constraint AS identity_constraint
    WHERE identity_constraint.conrelid = 'public.market_price_records'::regclass
      AND identity_constraint.conname = 'market_price_records_source_key_unique'
      AND identity_constraint.contype = 'u'
      AND pg_catalog.pg_get_constraintdef(identity_constraint.oid)
        = 'UNIQUE (source, source_resource_id, source_record_key)'
      AND identity_constraint.conindid
        = 'public.market_price_records_source_key_unique'::regclass
  ) THEN
    RAISE EXCEPTION 'Recovery refused: market price identity constraint differs from migration 002';
  END IF;

  SELECT pg_catalog.array_agg(b.function_identity ORDER BY b.function_identity),
         pg_catalog.jsonb_agg(pg_catalog.to_jsonb(b) ORDER BY b.function_identity)
  INTO v_backup_ids, v_backup_before
  FROM public.market_sync_replay_function_backup AS b;
  IF v_backup_ids IS DISTINCT FROM ARRAY[
    'public.market_begin_sync_run(text,uuid,bigint,uuid,date)',
    'public.market_claim_sync_lease(text,text,text,uuid,integer)',
    'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)',
    'public.market_release_sync_lease(text,uuid,bigint,uuid,text,text,text,timestamptz)'
  ]::text[] OR EXISTS (
    SELECT 1
    FROM public.market_sync_replay_function_backup AS b
    WHERE pg_catalog.btrim(b.function_definition) = ''
      OR b.function_acl IS NULL
      OR b.function_owner IS NULL
  ) THEN
    RAISE EXCEPTION 'Recovery refused: the four migration function backup records differ from the verified set';
  END IF;

  DELETE FROM public.market_sync_state
  WHERE sync_key = 'state:karnataka';
  GET DIAGNOSTICS v_rows_deleted = ROW_COUNT;
  IF v_rows_deleted <> 1 THEN
    RAISE EXCEPTION 'Recovery refused: expected to remove exactly one synthetic Karnataka state row';
  END IF;

  EXECUTE 'DROP TABLE market_idempotency_fixture.pass_inputs';
  EXECUTE 'DROP TABLE market_idempotency_fixture.price_snapshots';
  EXECUTE 'DROP TABLE market_idempotency_fixture.dimension_snapshots';
  EXECUTE 'DROP TABLE market_idempotency_fixture.original_state_snapshot';
  EXECUTE 'DROP TABLE market_idempotency_fixture.records';
  EXECUTE 'DROP SCHEMA market_idempotency_fixture';

  IF pg_catalog.to_regnamespace('market_idempotency_fixture') IS NOT NULL
    OR EXISTS (SELECT 1 FROM public.market_commodities)
    OR EXISTS (SELECT 1 FROM public.market_commodity_aliases)
    OR EXISTS (SELECT 1 FROM public.market_locations)
    OR EXISTS (SELECT 1 FROM public.market_price_records)
    OR EXISTS (SELECT 1 FROM public.market_sync_runs)
    OR EXISTS (SELECT 1 FROM public.market_sync_state)
    OR EXISTS (SELECT 1 FROM public.market_sync_replay_windows)
    OR pg_catalog.to_regclass('public.market_sync_replay_function_backup') IS NULL
    OR NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_constraint AS identity_constraint
      WHERE identity_constraint.conrelid = 'public.market_price_records'::regclass
        AND identity_constraint.conname = 'market_price_records_source_key_unique'
        AND identity_constraint.contype = 'u'
        AND pg_catalog.pg_get_constraintdef(identity_constraint.oid)
          = 'UNIQUE (source, source_resource_id, source_record_key)'
        AND identity_constraint.conindid
          = 'public.market_price_records_source_key_unique'::regclass
    )
    OR pg_catalog.to_regprocedure(
      'public.market_initialize_historical_replay(uuid,date,date)'
    ) IS NULL THEN
    RAISE EXCEPTION 'Recovery postcondition failed; all changes must roll back';
  END IF;

  SELECT pg_catalog.array_agg(b.function_identity ORDER BY b.function_identity),
         pg_catalog.jsonb_agg(pg_catalog.to_jsonb(b) ORDER BY b.function_identity)
  INTO v_backup_ids, v_backup_after
  FROM public.market_sync_replay_function_backup AS b;
  IF v_backup_ids IS DISTINCT FROM ARRAY[
    'public.market_begin_sync_run(text,uuid,bigint,uuid,date)',
    'public.market_claim_sync_lease(text,text,text,uuid,integer)',
    'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)',
    'public.market_release_sync_lease(text,uuid,bigint,uuid,text,text,text,timestamptz)'
  ]::text[] OR v_backup_after IS DISTINCT FROM v_backup_before THEN
    RAISE EXCEPTION 'Recovery postcondition failed: migration backup contents changed';
  END IF;
END;
$recovery$;

\if :recovery_is_rehearsal
ROLLBACK;
\echo 'Recovery rehearsal passed; all changes were rolled back.'
\else
COMMIT;
\echo 'Permanent recovery committed.'
\endif
