\set ON_ERROR_STOP on

BEGIN;
SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY;
SET LOCAL lock_timeout = '5s';

SELECT pg_catalog.set_config(
  'agri.market_idempotency_expected_data_dir',
  :'expected_data_dir',
  true
);

DO $resume_target_guard$
DECLARE
  v_expected_data_dir text;
BEGIN
  v_expected_data_dir := pg_catalog.current_setting(
    'agri.market_idempotency_expected_data_dir'
  );
  IF current_database() IS DISTINCT FROM 'agrinode_market_idempotency_test'
    OR pg_catalog.host(inet_server_addr()) IS DISTINCT FROM '127.0.0.1'
    OR inet_server_port() IS DISTINCT FROM 55432
    OR current_setting('server_version_num') IS DISTINCT FROM '170012'
    OR pg_catalog.lower(
      pg_catalog.replace(current_setting('data_directory'), pg_catalog.chr(92), '/')
    ) IS DISTINCT FROM pg_catalog.lower(
      pg_catalog.replace(v_expected_data_dir, pg_catalog.chr(92), '/')
    )
    OR EXISTS (
      SELECT 1
      FROM pg_catalog.pg_stat_activity AS activity
      WHERE activity.datname = current_database()
        AND activity.pid <> pg_catalog.pg_backend_pid()
        AND activity.backend_type = 'client backend'
    ) THEN
    RAISE EXCEPTION 'Resume refused: target identity mismatch or another client is connected to the test database';
  END IF;
END;
$resume_target_guard$;

DO $pass_one_state_guard$
DECLARE
  v_pass_one_run_id constant uuid := '74000000-0000-4000-8000-000000000001';
  v_pass_one_replay_id constant uuid := '73000000-0000-4000-8000-000000000001';
  v_fixture_relation_names text[];
  v_fixture_index_names text[];
  v_fixture_constraint_names text[];
  v_fixture_schema_oid oid;
  v_fixture_function_count integer;
BEGIN
  IF pg_catalog.to_regnamespace('market_idempotency_fixture') IS NULL
    OR pg_catalog.to_regprocedure('market_idempotency_fixture.run_pass(integer)') IS NULL THEN
    RAISE EXCEPTION 'Resume refused: fixture schema or run_pass(integer) is missing';
  END IF;

  SELECT pg_catalog.array_agg(relation.relname::text ORDER BY relation.relname)
  INTO v_fixture_relation_names
  FROM pg_catalog.pg_class AS relation
  JOIN pg_catalog.pg_namespace AS namespace
    ON namespace.oid = relation.relnamespace
  WHERE namespace.nspname = 'market_idempotency_fixture'
    AND relation.relkind IN ('r', 'p');
  IF v_fixture_relation_names IS DISTINCT FROM ARRAY[
    'dimension_snapshots',
    'original_state_snapshot',
    'pass_inputs',
    'price_snapshots',
    'records'
  ]::text[] OR EXISTS (
    SELECT 1
    FROM pg_catalog.pg_class AS relation
    JOIN pg_catalog.pg_namespace AS namespace
      ON namespace.oid = relation.relnamespace
    WHERE namespace.nspname = 'market_idempotency_fixture'
      AND relation.relkind NOT IN ('r', 'p', 'i')
  ) THEN
    RAISE EXCEPTION 'Resume refused: fixture relation inventory differs from the expected setup';
  END IF;

  v_fixture_schema_oid := pg_catalog.to_regnamespace('market_idempotency_fixture');
  SELECT pg_catalog.array_agg(relation.relname::text ORDER BY relation.relname)
  INTO v_fixture_index_names
  FROM pg_catalog.pg_class AS relation
  WHERE relation.relnamespace = v_fixture_schema_oid
    AND relation.relkind = 'i';
  IF v_fixture_index_names IS DISTINCT FROM ARRAY[
    'dimension_snapshots_pkey',
    'original_state_snapshot_pkey',
    'pass_inputs_pkey',
    'price_snapshots_pkey',
    'records_pkey',
    'records_source_record_key_key'
  ]::text[] THEN
    RAISE EXCEPTION 'Resume refused: fixture index inventory differs from the expected setup';
  END IF;

  SELECT pg_catalog.array_agg(
    relation.relname::text || ':' || constraint_row.conname::text
      || ':' || constraint_row.contype::text
    ORDER BY relation.relname, constraint_row.conname
  )
  INTO v_fixture_constraint_names
  FROM pg_catalog.pg_constraint AS constraint_row
  JOIN pg_catalog.pg_class AS relation
    ON relation.oid = constraint_row.conrelid
  WHERE relation.relnamespace = v_fixture_schema_oid;
  IF v_fixture_constraint_names IS DISTINCT FROM ARRAY[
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
    RAISE EXCEPTION 'Resume refused: fixture constraint inventory differs from the expected setup';
  END IF;

  SELECT count(*)::integer
  INTO v_fixture_function_count
  FROM pg_catalog.pg_proc AS procedure
  JOIN pg_catalog.pg_namespace AS namespace
    ON namespace.oid = procedure.pronamespace
  WHERE namespace.nspname = 'market_idempotency_fixture';
  IF v_fixture_function_count <> 1
    OR NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_proc AS procedure
      WHERE procedure.oid =
        pg_catalog.to_regprocedure('market_idempotency_fixture.run_pass(integer)')
        AND procedure.prorettype = 'void'::regtype
        AND procedure.prolang = (
          SELECT lang.oid
          FROM pg_catalog.pg_language AS lang
          WHERE lang.lanname = 'plpgsql'
        )
        AND NOT procedure.prosecdef
    )
    OR EXISTS (
      SELECT 1
      FROM pg_catalog.pg_trigger AS trigger_row
      JOIN pg_catalog.pg_class AS relation
        ON relation.oid = trigger_row.tgrelid
      JOIN pg_catalog.pg_namespace AS namespace
        ON namespace.oid = relation.relnamespace
      WHERE namespace.nspname = 'market_idempotency_fixture'
        AND NOT trigger_row.tgisinternal
    ) THEN
    RAISE EXCEPTION 'Resume refused: unexpected fixture routine or trigger inventory';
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
      FROM expected AS expected_record
      LEFT JOIN market_idempotency_fixture.records AS actual_record
        USING (identity_key)
      WHERE actual_record.identity_key IS NULL
        OR pg_catalog.to_jsonb(actual_record)
          IS DISTINCT FROM pg_catalog.to_jsonb(expected_record)
    )
  THEN
    RAISE EXCEPTION 'Resume refused: deterministic fixture records differ from the expected five payloads';
  END IF;

  IF (SELECT count(*) FROM market_idempotency_fixture.pass_inputs) <> 25
    OR EXISTS (
      WITH expected(pass_number, ordinal, identity_key) AS (
        VALUES
          (1, 1, 'a'), (1, 2, 'b'), (1, 3, 'c'), (1, 4, 'd'),
          (2, 1, 'b'), (2, 2, 'a'), (2, 3, 'a'), (2, 4, 'c'),
          (2, 5, 'c'), (2, 6, 'd'), (2, 7, 'd'),
          (3, 1, 'a'), (3, 2, 'b'), (3, 3, 'c'), (3, 4, 'd'), (3, 5, 'e'),
          (4, 1, 'e'), (4, 2, 'b'), (4, 3, 'a'), (4, 4, 'a'),
          (4, 5, 'c'), (4, 6, 'c'), (4, 7, 'd'), (4, 8, 'e'), (4, 9, 'd')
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
    )
  THEN
    RAISE EXCEPTION 'Resume refused: pass_inputs differ from the exact 25 expected tuples';
  END IF;

  IF (SELECT count(*) FROM market_idempotency_fixture.price_snapshots) <> 4
    OR EXISTS (
      SELECT 1
      FROM market_idempotency_fixture.price_snapshots AS snapshot
      WHERE snapshot.pass_number <> 1
    )
    OR EXISTS (
      SELECT source_record_key
      FROM market_idempotency_fixture.price_snapshots
      WHERE pass_number = 1
      EXCEPT
      SELECT record.source_record_key
      FROM market_idempotency_fixture.records AS record
      JOIN market_idempotency_fixture.pass_inputs AS input USING (identity_key)
      WHERE input.pass_number = 1
    )
    OR EXISTS (
      SELECT record.source_record_key
      FROM market_idempotency_fixture.records AS record
      JOIN market_idempotency_fixture.pass_inputs AS input USING (identity_key)
      WHERE input.pass_number = 1
      EXCEPT
      SELECT source_record_key
      FROM market_idempotency_fixture.price_snapshots
      WHERE pass_number = 1
    )
    OR (
      SELECT count(DISTINCT row_id)
      FROM market_idempotency_fixture.price_snapshots
      WHERE pass_number = 1
    ) <> 4
    OR EXISTS (
      SELECT 1
      FROM market_idempotency_fixture.price_snapshots AS snapshot
      LEFT JOIN public.market_price_records AS price
        ON price.id = snapshot.row_id
      WHERE snapshot.pass_number = 1
        AND (
          price.id IS NULL
          OR ROW(
            price.source_record_key, price.id, price.commodity_id,
            price.market_location_id, price.variety, price.grade,
            price.reporting_date, price.minimum_price, price.maximum_price,
            price.modal_price, price.original_unit, price.unit_verified,
            price.source, price.source_resource_id, price.source_record_id,
            price.observation_key, price.first_retrieved_at,
            price.last_retrieved_at, price.last_sync_run_id
          ) IS DISTINCT FROM ROW(
            snapshot.source_record_key, snapshot.row_id, snapshot.commodity_id,
            snapshot.market_location_id, snapshot.variety, snapshot.grade,
            snapshot.reporting_date, snapshot.minimum_price,
            snapshot.maximum_price, snapshot.modal_price,
            snapshot.original_unit, snapshot.unit_verified, snapshot.source,
            snapshot.source_resource_id, snapshot.source_record_id,
            snapshot.observation_key, snapshot.first_retrieved_at,
            snapshot.last_retrieved_at, snapshot.last_sync_run_id
          )
        )
    )
  THEN
    RAISE EXCEPTION 'Resume refused: Pass 1 price snapshots, stable row IDs, or retrieval metadata differ';
  END IF;

  IF (SELECT count(*) FROM market_idempotency_fixture.dimension_snapshots) <> 4
    OR EXISTS (
      SELECT 1
      FROM market_idempotency_fixture.dimension_snapshots AS snapshot
      WHERE snapshot.pass_number <> 1
    )
    OR EXISTS (
      WITH expected(entity_type, natural_key) AS (
        VALUES
          ('commodity', 'tomato'),
          ('commodity', 'onion'),
          ('location', 'fixture-location-bangarpet'),
          ('location', 'fixture-location-kolar')
      )
      SELECT 1
      FROM (
        SELECT 1
        FROM (
          SELECT entity_type, natural_key
          FROM market_idempotency_fixture.dimension_snapshots
          WHERE pass_number = 1
          EXCEPT
          SELECT entity_type, natural_key FROM expected
        ) AS unexpected_snapshot
        UNION ALL
        SELECT 1
        FROM (
          SELECT entity_type, natural_key FROM expected
          EXCEPT
          SELECT entity_type, natural_key
          FROM market_idempotency_fixture.dimension_snapshots
          WHERE pass_number = 1
        ) AS missing_snapshot
      ) AS difference
    )
    OR EXISTS (
      SELECT 1
      FROM market_idempotency_fixture.dimension_snapshots AS snapshot
      LEFT JOIN public.market_commodities AS commodity
        ON snapshot.entity_type = 'commodity'
       AND commodity.normalized_name = snapshot.natural_key
      LEFT JOIN public.market_locations AS location
        ON snapshot.entity_type = 'location'
       AND location.location_key = snapshot.natural_key
      WHERE snapshot.pass_number = 1
        AND CASE snapshot.entity_type
          WHEN 'commodity' THEN commodity.id IS NULL
            OR (pg_catalog.to_jsonb(commodity) - 'first_seen_at' - 'last_seen_at')
              IS DISTINCT FROM snapshot.business_values
            OR commodity.first_seen_at IS DISTINCT FROM snapshot.first_seen_at
            OR commodity.last_seen_at IS DISTINCT FROM snapshot.last_seen_at
          WHEN 'location' THEN location.id IS NULL
            OR (pg_catalog.to_jsonb(location) - 'first_seen_at' - 'last_seen_at')
              IS DISTINCT FROM snapshot.business_values
            OR location.first_seen_at IS DISTINCT FROM snapshot.first_seen_at
            OR location.last_seen_at IS DISTINCT FROM snapshot.last_seen_at
          ELSE true
        END
    )
  THEN
    RAISE EXCEPTION 'Resume refused: Pass 1 dimension snapshots or timestamps differ';
  END IF;

  IF (SELECT count(*) FROM public.market_commodities) <> 2
    OR (SELECT count(*) FROM public.market_commodity_aliases) <> 0
    OR (SELECT count(*) FROM public.market_locations) <> 2
    OR NOT EXISTS (
      SELECT 1 FROM public.market_commodities
      WHERE id = '71000000-0000-4000-8000-000000000001'
        AND canonical_name = 'Tomato' AND normalized_name = 'tomato'
    )
    OR NOT EXISTS (
      SELECT 1 FROM public.market_commodities
      WHERE id = '71000000-0000-4000-8000-000000000002'
        AND canonical_name = 'Onion' AND normalized_name = 'onion'
    )
    OR NOT EXISTS (
      SELECT 1 FROM public.market_locations
      WHERE id = '72000000-0000-4000-8000-000000000001'
        AND location_key = 'fixture-location-bangarpet'
        AND market_name = 'Bangarpet APMC'
        AND normalized_market_name = 'bangarpet apmc'
        AND district = 'Kolar' AND normalized_district = 'kolar'
        AND state = 'Karnataka' AND normalized_state = 'karnataka'
        AND market_code IS NULL AND district_code IS NULL AND state_code IS NULL
        AND latitude IS NULL AND longitude IS NULL AND source = 'data.gov.in'
    )
    OR NOT EXISTS (
      SELECT 1 FROM public.market_locations
      WHERE id = '72000000-0000-4000-8000-000000000002'
        AND location_key = 'fixture-location-kolar'
        AND market_name = 'Kolar APMC'
        AND normalized_market_name = 'kolar apmc'
        AND district = 'Kolar' AND normalized_district = 'kolar'
        AND state = 'Karnataka' AND normalized_state = 'karnataka'
        AND market_code IS NULL AND district_code IS NULL AND state_code IS NULL
        AND latitude IS NULL AND longitude IS NULL AND source = 'data.gov.in'
    )
  THEN
    RAISE EXCEPTION 'Resume refused: commodity or location dimensions differ from the deterministic Pass 1 state';
  END IF;

  IF (SELECT count(*) FROM public.market_price_records) <> 4
    OR EXISTS (
      SELECT source, source_resource_id, source_record_key
      FROM public.market_price_records
      EXCEPT
      SELECT 'data.gov.in'::text, 'phase-3o-b-local-fixture'::text,
        record.source_record_key
      FROM market_idempotency_fixture.records AS record
      JOIN market_idempotency_fixture.pass_inputs AS input USING (identity_key)
      WHERE input.pass_number = 1
    )
    OR EXISTS (
      SELECT 'data.gov.in'::text, 'phase-3o-b-local-fixture'::text,
        record.source_record_key
      FROM market_idempotency_fixture.records AS record
      JOIN market_idempotency_fixture.pass_inputs AS input USING (identity_key)
      WHERE input.pass_number = 1
      EXCEPT
      SELECT source, source_resource_id, source_record_key
      FROM public.market_price_records
    )
    OR EXISTS (
      SELECT 1
      FROM market_idempotency_fixture.records AS record
      JOIN market_idempotency_fixture.pass_inputs AS input USING (identity_key)
      LEFT JOIN public.market_price_records AS price
        ON price.source = 'data.gov.in'
       AND price.source_resource_id = 'phase-3o-b-local-fixture'
       AND price.source_record_key = record.source_record_key
      WHERE input.pass_number = 1
        AND (
          price.id IS NULL
          OR ROW(
            price.commodity_id, price.market_location_id, price.variety,
            price.grade, price.reporting_date, price.minimum_price,
            price.maximum_price, price.modal_price, price.original_unit,
            price.unit_verified, price.source, price.source_resource_id,
            price.source_record_id, price.observation_key,
            price.source_record_key, price.last_sync_run_id
          ) IS DISTINCT FROM ROW(
            record.commodity_id, record.location_id, record.variety,
            record.grade, record.reporting_date, record.minimum_price,
            record.maximum_price, record.modal_price, record.original_unit,
            false, 'data.gov.in'::text, 'phase-3o-b-local-fixture'::text,
            record.source_record_id, record.observation_key,
            record.source_record_key, v_pass_one_run_id
          )
        )
    )
    OR (
      SELECT count(*)
      FROM public.market_price_records
      WHERE source_resource_id = 'phase-3o-b-local-fixture'
        AND observation_key = 'fixture-observation-tomato-bangarpet-2025-11-18'
        AND modal_price IN (1250, 1300)
    ) <> 2
  THEN
    RAISE EXCEPTION 'Resume refused: Pass 1 price identities, business values, variants, or run attribution differ';
  END IF;

  IF (SELECT count(*) FROM public.market_sync_runs) <> 1
    OR NOT EXISTS (
      SELECT 1
      FROM public.market_sync_runs AS run
      WHERE run.id = v_pass_one_run_id
        AND run.sync_key = 'test:market-replay:73000000-0000-4000-8000-000000000001'
        AND run.scope = 'state'
        AND run.state_name = 'Karnataka'
        AND run.status = 'succeeded'
        AND run.pages_requested = 3
        AND run.pages_succeeded = 3
        AND run.pages_failed = 0
        AND run.records_received = 4
        AND run.records_upserted = 4
        AND run.records_deduplicated = 0
        AND run.records_rejected = 0
        AND run.required_from_date = DATE '2025-11-18'
        AND run.required_through_date = DATE '2025-11-20'
        AND run.from_reporting_date = DATE '2025-11-18'
        AND run.through_reporting_date = DATE '2025-11-20'
        AND run.started_at IS NOT NULL
        AND run.completed_at IS NOT NULL
        AND run.parent_run_id IS NULL
        AND run.error_code IS NULL
        AND run.error_message IS NULL
    )
    OR (SELECT count(*) FROM public.market_sync_replay_windows) <> 1
    OR NOT EXISTS (
      SELECT 1
      FROM public.market_sync_replay_windows AS replay_window
      WHERE replay_window.replay_id = v_pass_one_replay_id
        AND replay_window.sync_key = 'test:market-replay:73000000-0000-4000-8000-000000000001'
        AND replay_window.start_date = DATE '2025-11-18'
        AND replay_window.through_date = DATE '2025-11-20'
    )
    OR (SELECT count(*) FROM public.market_sync_state) <> 2
    OR EXISTS (
      SELECT 1
      FROM public.market_sync_state AS state
      WHERE state.lease_owner IS NOT NULL
        OR state.lease_expires_at IS NOT NULL
        OR state.status = 'running'
    )
    OR NOT EXISTS (
      SELECT 1
      FROM public.market_sync_state AS replay_state
      JOIN public.market_sync_runs AS run
        ON run.id = v_pass_one_run_id
      WHERE replay_state.sync_key = 'test:market-replay:73000000-0000-4000-8000-000000000001'
        AND replay_state.scope = 'state'
        AND replay_state.state_name = 'Karnataka'
        AND replay_state.status = 'succeeded'
        AND replay_state.next_reporting_date = DATE '2025-11-21'
        AND replay_state.next_offset = 0
        AND replay_state.latest_reporting_date = DATE '2025-11-20'
        AND replay_state.last_success_at IS NOT NULL
        AND replay_state.last_success_at > run.started_at
        AND replay_state.last_attempt_at IS NOT NULL
        AND replay_state.next_attempt_at IS NULL
        AND replay_state.last_run_id = v_pass_one_run_id
        AND replay_state.failure_count = 0
        AND replay_state.lease_generation = 1
        AND replay_state.lease_owner IS NULL
        AND replay_state.lease_expires_at IS NULL
    )
  THEN
    RAISE EXCEPTION 'Resume refused: Pass 1 run, replay window, cursor, or lease state differs';
  END IF;

  IF (SELECT count(*) FROM market_idempotency_fixture.original_state_snapshot) <> 1
    OR NOT EXISTS (
      SELECT 1
      FROM market_idempotency_fixture.original_state_snapshot AS snapshot
      JOIN public.market_sync_state AS original_state
        USING (sync_key)
      WHERE snapshot.sync_key = 'state:karnataka'
        AND snapshot.row_image - 'updated_at'
          = pg_catalog.to_jsonb(original_state) - 'updated_at'
        AND (snapshot.row_image ->> 'updated_at')::timestamptz
          = original_state.updated_at
        AND original_state.scope = 'state'
        AND original_state.state_name = 'Karnataka'
        AND original_state.status = 'idle'
        AND original_state.next_reporting_date = DATE '2025-11-18'
        AND original_state.next_offset = 0
        AND original_state.latest_reporting_date IS NULL
        AND original_state.last_attempt_at IS NULL
        AND original_state.last_success_at IS NULL
        AND original_state.next_attempt_at IS NULL
        AND original_state.failure_count = 0
        AND original_state.last_error_code IS NULL
        AND original_state.last_error_message IS NULL
        AND original_state.last_run_id IS NULL
        AND original_state.lease_owner IS NULL
        AND original_state.lease_expires_at IS NULL
        AND original_state.lease_generation = 0
        AND original_state.updated_at =
          TIMESTAMPTZ '2026-11-26 22:07:32.494047+05:30'
    )
    OR EXISTS (
      SELECT 1
      FROM public.market_sync_state AS state
      WHERE state.sync_key NOT IN (
        'state:karnataka',
        'test:market-replay:73000000-0000-4000-8000-000000000001'
      )
    )
  THEN
    RAISE EXCEPTION 'Resume refused: original Karnataka synchronization state differs from its complete baseline';
  END IF;

  IF EXISTS (
    WITH expected(function_identity, definition_md5) AS (
      VALUES
        ('public.market_begin_sync_run(text,uuid,bigint,uuid,date)',
         '314c5f720a9c96924caaff8b7ae07ecf'),
        ('public.market_claim_sync_lease(text,text,text,uuid,integer)',
         '17815c530c1ae3e5f5b0098cd8ef0b1f'),
        ('public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)',
         '92a4e4424c3e826b539e435e23d3e3ec'),
        ('public.market_release_sync_lease(text,uuid,bigint,uuid,text,text,text,timestamptz)',
         'ebaf7f8688d20d7f5e30b1ee9621e6b1')
    ),
    differences AS (
      SELECT expected.function_identity, expected.definition_md5
      FROM expected
      LEFT JOIN public.market_sync_replay_function_backup AS backup
        USING (function_identity)
      WHERE backup.function_identity IS NULL
        OR pg_catalog.md5(pg_catalog.to_jsonb(backup)::text)
          <> expected.definition_md5
      UNION ALL
      SELECT backup.function_identity,
        pg_catalog.md5(pg_catalog.to_jsonb(backup)::text)
      FROM public.market_sync_replay_function_backup AS backup
      LEFT JOIN expected USING (function_identity)
      WHERE expected.function_identity IS NULL
    )
    SELECT 1 FROM differences
  ) OR (
    SELECT count(*) FROM public.market_sync_replay_function_backup
  ) <> 4
  THEN
    RAISE EXCEPTION 'Resume refused: migration backup function identities or MD5 fingerprints differ';
  END IF;

  RAISE NOTICE 'PASS: strict read-only preflight verified the exact completed Pass 1 state.';
END;
$pass_one_state_guard$;

COMMIT;
