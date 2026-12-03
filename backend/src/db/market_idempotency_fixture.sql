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
\echo 'Refusing fixture execution: database, address, port, PostgreSQL version, or data directory did not match.'
\quit 3
\endif

SELECT :'phase' IN ('setup', 'pass1', 'pass2', 'pass3', 'pass4', 'invalid') AS fixture_phase_ok
\gset
\if :fixture_phase_ok
\else
\echo 'Refusing fixture execution: unknown phase.'
\quit 3
\endif

DO $rpc_contract$
DECLARE
  v_contract record;
  v_function_oid regprocedure;
BEGIN
  FOR v_contract IN
    SELECT expected.signature, expected.result_type, expected.returns_set
    FROM (VALUES
      (
        'public.market_initialize_historical_replay(uuid,date,date)',
        'record', true
      ),
      (
        'public.market_get_historical_replay_window(uuid)',
        'record', true
      ),
      (
        'public.market_claim_historical_replay_lease(text,uuid,integer)',
        'bigint', false
      ),
      (
        'public.market_begin_historical_replay_run(text,uuid,bigint,uuid,date,date)',
        'boolean', false
      ),
      (
        'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)',
        'integer', false
      ),
      (
        'public.market_release_sync_lease(text,uuid,bigint,uuid,text,text,text,timestamptz)',
        'boolean', false
      )
    ) AS expected(signature, result_type, returns_set)
  LOOP
    v_function_oid := pg_catalog.to_regprocedure(v_contract.signature);
    IF v_function_oid IS NULL OR NOT EXISTS (
      SELECT 1
      FROM pg_catalog.pg_proc AS procedure
      WHERE procedure.oid = v_function_oid
        AND procedure.prorettype = pg_catalog.to_regtype(v_contract.result_type)
        AND procedure.proretset = v_contract.returns_set
    ) THEN
      RAISE EXCEPTION 'Required RPC contract is missing or incompatible: %',
        v_contract.signature;
    END IF;
  END LOOP;

  IF DATE '2025-11-18' > DATE '2025-11-20'
    OR DATE '2025-11-20' - DATE '2025-11-18' >= 7
    OR DATE '2025-11-20'
      > (pg_catalog.clock_timestamp() AT TIME ZONE 'Asia/Kolkata')::date - 1 THEN
    RAISE EXCEPTION 'Synthetic replay dates do not satisfy the migration historical-range restriction';
  END IF;
END;
$rpc_contract$;

SELECT :'phase' = 'setup' AS run_setup
\gset
\if :run_setup
BEGIN;

DO $setup_preflight$
BEGIN
  IF pg_catalog.to_regnamespace('market_idempotency_fixture') IS NOT NULL THEN
    RAISE EXCEPTION 'Fixture schema already exists; use a fresh isolated database';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.market_commodities
  ) OR EXISTS (
    SELECT 1 FROM public.market_commodity_aliases
  ) OR EXISTS (
    SELECT 1 FROM public.market_locations
  ) OR EXISTS (
    SELECT 1 FROM public.market_price_records
  ) OR EXISTS (
    SELECT 1 FROM public.market_sync_runs
  ) OR EXISTS (
    SELECT 1 FROM public.market_sync_state
  ) OR EXISTS (
    SELECT 1 FROM public.market_sync_replay_windows
  ) THEN
    RAISE EXCEPTION 'Fixture requires a fresh migration-only database with empty market tables';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM public.market_sync_state
    WHERE sync_key = 'state:karnataka'
  ) THEN
    RAISE EXCEPTION 'Fixture preflight found the original Karnataka state before baseline setup';
  END IF;
END;
$setup_preflight$;

CREATE SCHEMA market_idempotency_fixture;

CREATE TABLE market_idempotency_fixture.records (
  identity_key text PRIMARY KEY,
  commodity_id uuid NOT NULL,
  commodity_name text NOT NULL,
  normalized_commodity_name text NOT NULL,
  location_id uuid NOT NULL,
  location_key text NOT NULL,
  market_name text NOT NULL,
  district text NOT NULL,
  reporting_date date NOT NULL,
  minimum_price numeric NOT NULL,
  maximum_price numeric NOT NULL,
  modal_price numeric NOT NULL,
  original_unit text NOT NULL,
  source_record_id text NOT NULL,
  observation_key text NOT NULL,
  source_record_key text NOT NULL UNIQUE,
  variety text NOT NULL DEFAULT 'Local',
  grade text NOT NULL DEFAULT 'FAQ'
);

CREATE TABLE market_idempotency_fixture.pass_inputs (
  pass_number integer NOT NULL CHECK (pass_number BETWEEN 1 AND 4),
  ordinal integer NOT NULL,
  identity_key text NOT NULL REFERENCES market_idempotency_fixture.records(identity_key),
  PRIMARY KEY (pass_number, ordinal)
);

CREATE TABLE market_idempotency_fixture.price_snapshots (
  pass_number integer NOT NULL,
  source_record_key text NOT NULL,
  row_id uuid NOT NULL,
  commodity_id uuid NOT NULL,
  market_location_id uuid NOT NULL,
  variety text NOT NULL,
  grade text,
  reporting_date date NOT NULL,
  minimum_price numeric,
  maximum_price numeric,
  modal_price numeric,
  original_unit text,
  unit_verified boolean NOT NULL,
  source text NOT NULL,
  source_resource_id text NOT NULL,
  source_record_id text,
  observation_key text NOT NULL,
  first_retrieved_at timestamptz NOT NULL,
  last_retrieved_at timestamptz NOT NULL,
  last_sync_run_id uuid,
  PRIMARY KEY (pass_number, source_record_key)
);

CREATE TABLE market_idempotency_fixture.dimension_snapshots (
  pass_number integer NOT NULL,
  entity_type text NOT NULL CHECK (entity_type IN ('commodity', 'location')),
  natural_key text NOT NULL,
  business_values jsonb NOT NULL,
  first_seen_at timestamptz NOT NULL,
  last_seen_at timestamptz NOT NULL,
  PRIMARY KEY (pass_number, entity_type, natural_key)
);

CREATE TABLE market_idempotency_fixture.original_state_snapshot (
  sync_key text PRIMARY KEY,
  row_image jsonb NOT NULL
);

INSERT INTO public.market_sync_state (
  sync_key, scope, state_name, status, next_reporting_date, next_offset
)
VALUES (
  'state:karnataka', 'state', 'Karnataka', 'idle', DATE '2025-11-18', 0
);

INSERT INTO market_idempotency_fixture.original_state_snapshot
SELECT sync_key, pg_catalog.to_jsonb(state)
FROM public.market_sync_state AS state
WHERE sync_key = 'state:karnataka';

DO $setup_state_assertion$
BEGIN
  IF (
    SELECT pg_catalog.to_jsonb(state)
    FROM public.market_sync_state AS state
    WHERE state.sync_key = 'state:karnataka'
  ) IS DISTINCT FROM (
    SELECT snapshot.row_image
    FROM market_idempotency_fixture.original_state_snapshot AS snapshot
    WHERE snapshot.sync_key = 'state:karnataka'
  ) THEN
    RAISE EXCEPTION 'Fixture setup did not preserve the original Karnataka synchronization state';
  END IF;
END;
$setup_state_assertion$;

INSERT INTO market_idempotency_fixture.records (
  identity_key, commodity_id, commodity_name, normalized_commodity_name,
  location_id, location_key, market_name, district, reporting_date,
  minimum_price, maximum_price, modal_price, original_unit,
  source_record_id, observation_key, source_record_key
)
VALUES
  (
    'a', '71000000-0000-4000-8000-000000000001', 'Tomato', 'tomato',
    '72000000-0000-4000-8000-000000000001',
    'fixture-location-bangarpet', 'Bangarpet APMC', 'Kolar',
    DATE '2025-11-18', 1000, 1500, 1250, 'quintal',
    'synthetic-tomato-a', 'fixture-observation-tomato-bangarpet-2025-11-18',
    'fixture-source-a'
  ),
  (
    'b', '71000000-0000-4000-8000-000000000001', 'Tomato', 'tomato',
    '72000000-0000-4000-8000-000000000001',
    'fixture-location-bangarpet', 'Bangarpet APMC', 'Kolar',
    DATE '2025-11-18', 1050, 1550, 1300, 'quintal',
    'synthetic-tomato-b', 'fixture-observation-tomato-bangarpet-2025-11-18',
    'fixture-source-b'
  ),
  (
    'c', '71000000-0000-4000-8000-000000000002', 'Onion', 'onion',
    '72000000-0000-4000-8000-000000000002',
    'fixture-location-kolar', 'Kolar APMC', 'Kolar',
    DATE '2025-11-19', 700, 900, 800, 'quintal',
    'synthetic-onion-c', 'fixture-observation-onion-kolar-2025-11-19',
    'fixture-source-c'
  ),
  (
    'd', '71000000-0000-4000-8000-000000000001', 'Tomato', 'tomato',
    '72000000-0000-4000-8000-000000000002',
    'fixture-location-kolar', 'Kolar APMC', 'Kolar',
    DATE '2025-11-20', 1100, 1600, 1400, 'quintal',
    'synthetic-tomato-d', 'fixture-observation-tomato-kolar-2025-11-20',
    'fixture-source-d'
  ),
  (
    'e', '71000000-0000-4000-8000-000000000002', 'Onion', 'onion',
    '72000000-0000-4000-8000-000000000001',
    'fixture-location-bangarpet', 'Bangarpet APMC', 'Kolar',
    DATE '2025-11-20', 750, 950, 850, 'quintal',
    'synthetic-onion-e', 'fixture-observation-onion-bangarpet-2025-11-20',
    'fixture-source-e'
  );

INSERT INTO market_idempotency_fixture.pass_inputs (pass_number, ordinal, identity_key)
VALUES
  (1, 1, 'a'), (1, 2, 'b'), (1, 3, 'c'), (1, 4, 'd'),
  (2, 1, 'b'), (2, 2, 'a'), (2, 3, 'a'), (2, 4, 'c'),
  (2, 5, 'c'), (2, 6, 'd'), (2, 7, 'd'),
  (3, 1, 'a'), (3, 2, 'b'), (3, 3, 'c'), (3, 4, 'd'), (3, 5, 'e'),
  (4, 1, 'e'), (4, 2, 'b'), (4, 3, 'a'), (4, 4, 'a'),
  (4, 5, 'c'), (4, 6, 'c'), (4, 7, 'd'), (4, 8, 'e'), (4, 9, 'd');

GRANT USAGE ON SCHEMA market_idempotency_fixture TO service_role;
GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA market_idempotency_fixture TO service_role;

CREATE FUNCTION market_idempotency_fixture.run_pass(p_pass_number integer)
RETURNS void
LANGUAGE plpgsql
AS $run_pass$
DECLARE
  v_replay_ids uuid[] := ARRAY[
    '73000000-0000-4000-8000-000000000001'::uuid,
    '73000000-0000-4000-8000-000000000002'::uuid,
    '73000000-0000-4000-8000-000000000003'::uuid,
    '73000000-0000-4000-8000-000000000004'::uuid
  ];
  v_run_ids uuid[] := ARRAY[
    '74000000-0000-4000-8000-000000000001'::uuid,
    '74000000-0000-4000-8000-000000000002'::uuid,
    '74000000-0000-4000-8000-000000000003'::uuid,
    '74000000-0000-4000-8000-000000000004'::uuid
  ];
  v_owner_ids uuid[] := ARRAY[
    '75000000-0000-4000-8000-000000000001'::uuid,
    '75000000-0000-4000-8000-000000000002'::uuid,
    '75000000-0000-4000-8000-000000000003'::uuid,
    '75000000-0000-4000-8000-000000000004'::uuid
  ];
  v_expected_unique integer[] := ARRAY[4, 4, 5, 5];
  v_expected_raw integer[] := ARRAY[4, 7, 5, 9];
  v_expected_deduplicated integer[] := ARRAY[0, 3, 0, 4];
  v_replay_id uuid;
  v_run_id uuid;
  v_owner_id uuid;
  v_sync_key text;
  v_generation bigint;
  v_initialized boolean;
  v_ok boolean;
  v_day record;
  v_raw_count integer;
  v_unique_count integer;
  v_upserted integer;
  v_records jsonb;
  v_stored_count integer;
  v_distinct_count integer;
  v_previous_pass integer;
  v_reuse_rejected boolean;
  v_run public.market_sync_runs%rowtype;
BEGIN
  IF p_pass_number NOT BETWEEN 1 AND 4 THEN
    RAISE EXCEPTION 'Invalid fixture pass number';
  END IF;

  v_replay_id := v_replay_ids[p_pass_number];
  v_run_id := v_run_ids[p_pass_number];
  v_owner_id := v_owner_ids[p_pass_number];
  v_sync_key := 'test:market-replay:' || v_replay_id::text;
  v_previous_pass := CASE WHEN p_pass_number = 4 THEN 3 ELSE 1 END;

  SELECT result.initialized
  INTO v_initialized
  FROM public.market_initialize_historical_replay(
    v_replay_id, DATE '2025-11-18', DATE '2025-11-20'
  ) AS result;
  IF v_initialized IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Pass % did not initialize a fresh replay ID', p_pass_number;
  END IF;

  v_generation := public.market_claim_historical_replay_lease(v_sync_key, v_owner_id, 120);
  IF v_generation IS NULL THEN
    RAISE EXCEPTION 'Pass % could not acquire its replay lease', p_pass_number;
  END IF;

  INSERT INTO public.market_sync_runs (
    id, sync_key, scope, state_name, status
  )
  VALUES (v_run_id, v_sync_key, 'state', 'Karnataka', 'running');

  SELECT public.market_begin_historical_replay_run(
    v_sync_key, v_owner_id, v_generation, v_run_id,
    DATE '2025-11-18', DATE '2025-11-20'
  )
  INTO v_ok;
  IF v_ok IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Pass % could not register its immutable replay range', p_pass_number;
  END IF;

  INSERT INTO public.market_commodities (
    id, canonical_name, normalized_name, last_seen_at
  )
  SELECT DISTINCT ON (normalized_commodity_name)
    commodity_id, commodity_name, normalized_commodity_name, pg_catalog.clock_timestamp()
  FROM market_idempotency_fixture.records AS record
  JOIN market_idempotency_fixture.pass_inputs AS input
    USING (identity_key)
  WHERE input.pass_number = p_pass_number
  ORDER BY normalized_commodity_name, commodity_name
  ON CONFLICT (normalized_name) DO UPDATE
  SET canonical_name = EXCLUDED.canonical_name,
      last_seen_at = EXCLUDED.last_seen_at;

  INSERT INTO public.market_locations (
    id, location_key, market_name, normalized_market_name,
    district, normalized_district, state, normalized_state, source, last_seen_at
  )
  SELECT DISTINCT ON (location_key)
    location_id, location_key, market_name, lower(market_name),
    district, lower(district), 'Karnataka', 'karnataka',
    'data.gov.in', pg_catalog.clock_timestamp()
  FROM market_idempotency_fixture.records AS record
  JOIN market_idempotency_fixture.pass_inputs AS input
    USING (identity_key)
  WHERE input.pass_number = p_pass_number
  ORDER BY location_key, market_name
  ON CONFLICT (location_key) DO UPDATE
  SET market_name = EXCLUDED.market_name,
      normalized_market_name = EXCLUDED.normalized_market_name,
      district = EXCLUDED.district,
      normalized_district = EXCLUDED.normalized_district,
      state = EXCLUDED.state,
      normalized_state = EXCLUDED.normalized_state,
      source = EXCLUDED.source,
      last_seen_at = EXCLUDED.last_seen_at;

  FOR v_day IN
    SELECT DISTINCT record.reporting_date
    FROM market_idempotency_fixture.pass_inputs AS input
    JOIN market_idempotency_fixture.records AS record USING (identity_key)
    WHERE input.pass_number = p_pass_number
    ORDER BY record.reporting_date
  LOOP
    SELECT count(*), count(DISTINCT record.identity_key)
    INTO v_raw_count, v_unique_count
    FROM market_idempotency_fixture.pass_inputs AS input
    JOIN market_idempotency_fixture.records AS record USING (identity_key)
    WHERE input.pass_number = p_pass_number
      AND record.reporting_date = v_day.reporting_date;

    SELECT pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'commodity_id', record.commodity_id,
        'market_location_id', record.location_id,
        'variety', record.variety,
        'grade', record.grade,
        'reporting_date', pg_catalog.to_char(record.reporting_date, 'YYYY-MM-DD'),
        'minimum_price', record.minimum_price,
        'maximum_price', record.maximum_price,
        'modal_price', record.modal_price,
        'original_unit', record.original_unit,
        'unit_verified', false,
        'source', 'data.gov.in',
        'source_resource_id', 'phase-3o-b-local-fixture',
        'source_record_id', record.source_record_id,
        'observation_key', record.observation_key,
        'source_record_key', record.source_record_key
      )
      ORDER BY selected.first_ordinal
    )
    INTO v_records
    FROM (
      SELECT input.identity_key, min(input.ordinal) AS first_ordinal
      FROM market_idempotency_fixture.pass_inputs AS input
      JOIN market_idempotency_fixture.records AS record USING (identity_key)
      WHERE input.pass_number = p_pass_number
        AND record.reporting_date = v_day.reporting_date
      GROUP BY input.identity_key
    ) AS selected
    JOIN market_idempotency_fixture.records AS record
      USING (identity_key);

    v_upserted := public.market_commit_sync_page(
      v_sync_key,
      v_owner_id,
      v_generation,
      v_run_id,
      v_day.reporting_date,
      0,
      v_raw_count,
      v_raw_count,
      0,
      v_raw_count - v_unique_count,
      v_records,
      v_day.reporting_date + 1,
      0
    );
    IF v_upserted IS DISTINCT FROM v_unique_count THEN
      RAISE EXCEPTION 'Pass % day % returned % upserts; expected %',
        p_pass_number, v_day.reporting_date, v_upserted, v_unique_count;
    END IF;
  END LOOP;

  SELECT public.market_release_sync_lease(
    v_sync_key, v_owner_id, v_generation, v_run_id,
    'succeeded', NULL, NULL, NULL
  )
  INTO v_ok;
  IF v_ok IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Pass % did not release its lease as succeeded', p_pass_number;
  END IF;

  SELECT count(*), count(DISTINCT source_record_key)
  INTO v_stored_count, v_distinct_count
  FROM public.market_price_records
  WHERE source_resource_id = 'phase-3o-b-local-fixture';
  IF v_stored_count IS DISTINCT FROM v_expected_unique[p_pass_number]
    OR v_distinct_count IS DISTINCT FROM v_expected_unique[p_pass_number] THEN
    RAISE EXCEPTION 'Pass % stored % rows and % identities; expected %',
      p_pass_number, v_stored_count, v_distinct_count,
      v_expected_unique[p_pass_number];
  END IF;
  IF EXISTS (
    SELECT 1
    FROM public.market_price_records
    WHERE source_resource_id = 'phase-3o-b-local-fixture'
    GROUP BY source, source_resource_id, source_record_key
    HAVING count(*) > 1
  ) THEN
    RAISE EXCEPTION 'Pass % created a duplicate composite source identity', p_pass_number;
  END IF;

  IF EXISTS (
    SELECT
      'data.gov.in'::text,
      'phase-3o-b-local-fixture'::text,
      record.source_record_key
    FROM market_idempotency_fixture.pass_inputs AS input
    JOIN market_idempotency_fixture.records AS record USING (identity_key)
    WHERE input.pass_number = p_pass_number
    EXCEPT
    SELECT price.source, price.source_resource_id, price.source_record_key
    FROM public.market_price_records AS price
    WHERE price.source_resource_id = 'phase-3o-b-local-fixture'
  ) OR EXISTS (
    SELECT price.source, price.source_resource_id, price.source_record_key
    FROM public.market_price_records AS price
    WHERE price.source_resource_id = 'phase-3o-b-local-fixture'
    EXCEPT
    SELECT
      'data.gov.in'::text,
      'phase-3o-b-local-fixture'::text,
      record.source_record_key
    FROM market_idempotency_fixture.pass_inputs AS input
    JOIN market_idempotency_fixture.records AS record USING (identity_key)
    WHERE input.pass_number = p_pass_number
  ) THEN
    RAISE EXCEPTION 'Pass % stored a source identity set different from its deterministic fixture input',
      p_pass_number;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM market_idempotency_fixture.pass_inputs AS input
    JOIN market_idempotency_fixture.records AS record USING (identity_key)
    LEFT JOIN public.market_price_records AS price
      ON price.source = 'data.gov.in'
     AND price.source_resource_id = 'phase-3o-b-local-fixture'
     AND price.source_record_key = record.source_record_key
    WHERE input.pass_number = p_pass_number
      AND (
        price.id IS NULL
        OR ROW(
          price.commodity_id, price.market_location_id, price.variety, price.grade,
          price.reporting_date, price.minimum_price, price.maximum_price,
          price.modal_price, price.original_unit, price.unit_verified, price.source,
          price.source_resource_id, price.source_record_id, price.observation_key,
          price.source_record_key, price.last_sync_run_id
        ) IS DISTINCT FROM ROW(
          record.commodity_id, record.location_id, record.variety, record.grade,
          record.reporting_date, record.minimum_price, record.maximum_price,
          record.modal_price, record.original_unit, false, 'data.gov.in'::text,
          'phase-3o-b-local-fixture'::text, record.source_record_id,
          record.observation_key, record.source_record_key, v_run_id
        )
      )
  ) THEN
    RAISE EXCEPTION 'Pass % stored business values differ from deterministic fixture values',
      p_pass_number;
  END IF;

  IF (
    SELECT count(*) FROM public.market_commodities
  ) <> 2 OR (
    SELECT count(*) FROM public.market_locations
  ) <> 2 OR (
    SELECT count(*) FROM public.market_commodity_aliases
  ) <> 0 OR NOT EXISTS (
    SELECT 1
    FROM public.market_commodities
    WHERE id = '71000000-0000-4000-8000-000000000001'
      AND canonical_name = 'Tomato'
      AND normalized_name = 'tomato'
  ) OR NOT EXISTS (
    SELECT 1
    FROM public.market_commodities
    WHERE id = '71000000-0000-4000-8000-000000000002'
      AND canonical_name = 'Onion'
      AND normalized_name = 'onion'
  ) OR NOT EXISTS (
    SELECT 1
    FROM public.market_locations
    WHERE id = '72000000-0000-4000-8000-000000000001'
      AND location_key = 'fixture-location-bangarpet'
      AND market_name = 'Bangarpet APMC'
      AND normalized_market_name = 'bangarpet apmc'
      AND district = 'Kolar'
      AND normalized_district = 'kolar'
      AND state = 'Karnataka'
      AND normalized_state = 'karnataka'
      AND market_code IS NULL
      AND district_code IS NULL
      AND state_code IS NULL
      AND latitude IS NULL
      AND longitude IS NULL
      AND source = 'data.gov.in'
  ) OR NOT EXISTS (
    SELECT 1
    FROM public.market_locations
    WHERE id = '72000000-0000-4000-8000-000000000002'
      AND location_key = 'fixture-location-kolar'
      AND market_name = 'Kolar APMC'
      AND normalized_market_name = 'kolar apmc'
      AND district = 'Kolar'
      AND normalized_district = 'kolar'
      AND state = 'Karnataka'
      AND normalized_state = 'karnataka'
      AND market_code IS NULL
      AND district_code IS NULL
      AND state_code IS NULL
      AND latitude IS NULL
      AND longitude IS NULL
      AND source = 'data.gov.in'
  ) THEN
    RAISE EXCEPTION 'Pass % stored dimension rows or business values differ from the deterministic fixture',
      p_pass_number;
  END IF;

  SELECT run.*
  INTO v_run
  FROM public.market_sync_runs AS run
  WHERE run.id = v_run_id
    AND run.sync_key = v_sync_key
    AND run.scope = 'state'
    AND run.state_name = 'Karnataka';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pass % expected synchronization run does not exist', p_pass_number;
  END IF;
  IF v_run.status IS DISTINCT FROM 'succeeded'
    OR v_run.pages_requested IS DISTINCT FROM 3
    OR v_run.pages_succeeded IS DISTINCT FROM 3
    OR v_run.pages_failed IS DISTINCT FROM 0
    OR v_run.records_received IS DISTINCT FROM v_expected_raw[p_pass_number]
    OR v_run.records_upserted IS DISTINCT FROM v_expected_unique[p_pass_number]
    OR v_run.records_deduplicated IS DISTINCT FROM v_expected_deduplicated[p_pass_number]
    OR v_run.records_rejected IS DISTINCT FROM 0
    OR v_run.required_from_date IS DISTINCT FROM DATE '2025-11-18'
    OR v_run.required_through_date IS DISTINCT FROM DATE '2025-11-20'
    OR v_run.from_reporting_date IS DISTINCT FROM DATE '2025-11-18'
    OR v_run.through_reporting_date IS DISTINCT FROM DATE '2025-11-20'
    OR v_run.started_at IS NULL
    OR v_run.completed_at IS NULL
    OR v_run.parent_run_id IS NOT NULL
    OR v_run.error_code IS NOT NULL
    OR v_run.error_message IS NOT NULL THEN
    RAISE EXCEPTION 'Pass % run existence, counters, date coverage, or completion metadata were incorrect',
      p_pass_number;
  END IF;

  IF p_pass_number IN (2, 3, 4) THEN
    IF EXISTS (
      SELECT 1
      FROM market_idempotency_fixture.price_snapshots AS snapshot
      LEFT JOIN public.market_price_records AS price
        ON price.source_resource_id = 'phase-3o-b-local-fixture'
       AND price.source_record_key = snapshot.source_record_key
      WHERE snapshot.pass_number = v_previous_pass
        AND (
          price.id IS NULL
          OR ROW(
            price.id, price.commodity_id, price.market_location_id, price.variety,
            price.grade, price.reporting_date, price.minimum_price,
            price.maximum_price, price.modal_price, price.original_unit,
            price.unit_verified, price.source, price.source_resource_id,
            price.source_record_id, price.observation_key, price.source_record_key,
            price.first_retrieved_at
          ) IS DISTINCT FROM ROW(
            snapshot.row_id, snapshot.commodity_id, snapshot.market_location_id,
            snapshot.variety, snapshot.grade, snapshot.reporting_date,
            snapshot.minimum_price, snapshot.maximum_price, snapshot.modal_price,
            snapshot.original_unit, snapshot.unit_verified, snapshot.source,
            snapshot.source_resource_id, snapshot.source_record_id,
            snapshot.observation_key, snapshot.source_record_key,
            snapshot.first_retrieved_at
          )
          OR price.last_retrieved_at <= snapshot.last_retrieved_at
          OR price.last_sync_run_id IS DISTINCT FROM v_run_id
        )
    ) THEN
      RAISE EXCEPTION 'Pass % changed business data or failed to refresh expected price metadata',
        p_pass_number;
    END IF;

    IF EXISTS (
      SELECT 1
      FROM market_idempotency_fixture.dimension_snapshots AS snapshot
      LEFT JOIN public.market_commodities AS commodity
        ON snapshot.entity_type = 'commodity'
       AND commodity.normalized_name = snapshot.natural_key
      LEFT JOIN public.market_locations AS location
        ON snapshot.entity_type = 'location'
       AND location.location_key = snapshot.natural_key
      WHERE snapshot.pass_number = v_previous_pass
        AND (
          CASE snapshot.entity_type
            WHEN 'commodity' THEN commodity.id IS NULL
              OR (pg_catalog.to_jsonb(commodity) - 'first_seen_at' - 'last_seen_at')
                IS DISTINCT FROM snapshot.business_values
              OR commodity.first_seen_at IS DISTINCT FROM snapshot.first_seen_at
              OR commodity.last_seen_at <= snapshot.last_seen_at
            ELSE location.id IS NULL
              OR (pg_catalog.to_jsonb(location) - 'first_seen_at' - 'last_seen_at')
                IS DISTINCT FROM snapshot.business_values
              OR location.first_seen_at IS DISTINCT FROM snapshot.first_seen_at
              OR location.last_seen_at <= snapshot.last_seen_at
          END
        )
    ) THEN
      RAISE EXCEPTION 'Pass % changed dimension business data or failed to refresh dimension metadata',
        p_pass_number;
    END IF;
  END IF;

  IF (
    SELECT count(*)
    FROM public.market_price_records
    WHERE source_resource_id = 'phase-3o-b-local-fixture'
      AND observation_key = 'fixture-observation-tomato-bangarpet-2025-11-18'
      AND modal_price IN (1250, 1300)
  ) <> 2 THEN
    RAISE EXCEPTION 'Pass % did not preserve both legitimate tomato price variants',
      p_pass_number;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.market_sync_state AS state
    WHERE state.sync_key = v_sync_key
      AND state.scope = 'state'
      AND state.state_name = 'Karnataka'
      AND state.status = 'succeeded'
      AND state.next_reporting_date = DATE '2025-11-21'
      AND state.next_offset = 0
      AND state.latest_reporting_date = DATE '2025-11-20'
      AND state.last_success_at IS NOT NULL
      AND state.last_success_at > v_run.started_at
      AND state.last_attempt_at IS NOT NULL
      AND state.next_attempt_at IS NULL
      AND state.last_run_id = v_run_id
      AND state.failure_count = 0
      AND state.lease_generation = 1
      AND state.lease_owner IS NULL
      AND state.lease_expires_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Pass % replay cursor, freshness metadata, or lease completion was incorrect',
      p_pass_number;
  END IF;

  IF p_pass_number = 3 AND NOT EXISTS (
    SELECT 1
    FROM public.market_price_records AS price
    WHERE price.source_resource_id = 'phase-3o-b-local-fixture'
      AND price.source_record_key = 'fixture-source-e'
      AND price.last_sync_run_id = v_run_id
  ) THEN
    RAISE EXCEPTION 'The fifth identity was not inserted and attributed to pass 3';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.market_get_historical_replay_window(v_replay_id) AS replay_window
    WHERE replay_window.replay_id = v_replay_id
      AND replay_window.sync_key = v_sync_key
      AND replay_window.start_date = DATE '2025-11-18'
      AND replay_window.through_date = DATE '2025-11-20'
  ) THEN
    RAISE EXCEPTION 'Pass % immutable replay window did not match its requested three-day range',
      p_pass_number;
  END IF;

  IF (
    SELECT pg_catalog.to_jsonb(state)
    FROM public.market_sync_state AS state
    WHERE state.sync_key = 'state:karnataka'
  ) IS DISTINCT FROM (
    SELECT row_image
    FROM market_idempotency_fixture.original_state_snapshot
    WHERE sync_key = 'state:karnataka'
  ) THEN
    RAISE EXCEPTION 'Pass % changed the original Karnataka synchronization state',
      p_pass_number;
  END IF;

  IF p_pass_number IN (1, 3) THEN
    INSERT INTO market_idempotency_fixture.price_snapshots
    SELECT
      p_pass_number, price.source_record_key, price.id, price.commodity_id,
      price.market_location_id, price.variety, price.grade, price.reporting_date,
      price.minimum_price, price.maximum_price, price.modal_price,
      price.original_unit, price.unit_verified, price.source,
      price.source_resource_id, price.source_record_id, price.observation_key,
      price.first_retrieved_at, price.last_retrieved_at, price.last_sync_run_id
    FROM public.market_price_records AS price
    WHERE price.source_resource_id = 'phase-3o-b-local-fixture';

    INSERT INTO market_idempotency_fixture.dimension_snapshots
    SELECT
      p_pass_number, 'commodity', commodity.normalized_name,
      pg_catalog.to_jsonb(commodity) - 'first_seen_at' - 'last_seen_at',
      commodity.first_seen_at, commodity.last_seen_at
    FROM public.market_commodities AS commodity
    WHERE commodity.normalized_name IN ('tomato', 'onion');

    INSERT INTO market_idempotency_fixture.dimension_snapshots
    SELECT
      p_pass_number, 'location', location.location_key,
      pg_catalog.to_jsonb(location) - 'first_seen_at' - 'last_seen_at',
      location.first_seen_at, location.last_seen_at
    FROM public.market_locations AS location
    WHERE location.location_key IN (
      'fixture-location-bangarpet', 'fixture-location-kolar'
    );
  END IF;

  v_reuse_rejected := false;
  BEGIN
    PERFORM 1
    FROM public.market_initialize_historical_replay(
      v_replay_id, DATE '2025-11-18', DATE '2025-11-20'
    );
  EXCEPTION WHEN SQLSTATE '55000' THEN
    v_reuse_rejected := true;
  END;
  IF NOT v_reuse_rejected THEN
    RAISE EXCEPTION 'Completed replay ID % was accepted for reinitialization',
      v_replay_id;
  END IF;

  RAISE NOTICE 'PASS: deterministic PostgreSQL idempotency pass %, % unique price rows',
    p_pass_number, v_expected_unique[p_pass_number];
END;
$run_pass$;

GRANT EXECUTE ON FUNCTION market_idempotency_fixture.run_pass(integer) TO service_role;

SELECT 'Fixture schema and deterministic records prepared.' AS result;
COMMIT;
\endif

SELECT :'phase' = 'pass1' AS run_pass_1
\gset
\if :run_pass_1
SET ROLE service_role;
SELECT market_idempotency_fixture.run_pass(1);
RESET ROLE;
\endif

SELECT :'phase' = 'pass2' AS run_pass_2
\gset
\if :run_pass_2
SET ROLE service_role;
SELECT market_idempotency_fixture.run_pass(2);
RESET ROLE;
\endif

SELECT :'phase' = 'pass3' AS run_pass_3
\gset
\if :run_pass_3
SET ROLE service_role;
SELECT market_idempotency_fixture.run_pass(3);
RESET ROLE;
\endif

SELECT :'phase' = 'pass4' AS run_pass_4
\gset
\if :run_pass_4
SET ROLE service_role;
SELECT market_idempotency_fixture.run_pass(4);
RESET ROLE;
\endif

SELECT :'phase' = 'invalid' AS run_invalid_cases
\gset
\if :run_invalid_cases
SET ROLE service_role;
DO $invalid_cases$
DECLARE
  v_ids uuid[] := ARRAY[
    '76000000-0000-4000-8000-000000000001'::uuid,
    '76000000-0000-4000-8000-000000000002'::uuid
  ];
  v_run_ids uuid[] := ARRAY[
    '77000000-0000-4000-8000-000000000001'::uuid,
    '77000000-0000-4000-8000-000000000002'::uuid
  ];
  v_owner_ids uuid[] := ARRAY[
    '78000000-0000-4000-8000-000000000001'::uuid,
    '78000000-0000-4000-8000-000000000002'::uuid
  ];
  v_day date := DATE '2025-11-21';
  v_sync_key text;
  v_generation bigint;
  v_ok boolean;
  v_rejected boolean;
  v_records jsonb;
  v_index integer;
  v_before_rows jsonb;
BEGIN
  FOR v_index IN 1..2 LOOP
    v_sync_key := 'test:market-replay:' || v_ids[v_index]::text;
    SELECT coalesce(
      pg_catalog.jsonb_agg(pg_catalog.to_jsonb(price) ORDER BY price.id),
      '[]'::jsonb
    )
    INTO v_before_rows
    FROM public.market_price_records AS price;

    PERFORM 1 FROM public.market_initialize_historical_replay(
      v_ids[v_index], v_day, v_day
    );
    v_generation := public.market_claim_historical_replay_lease(
      v_sync_key, v_owner_ids[v_index], 120
    );
    IF v_generation IS NULL THEN
      RAISE EXCEPTION 'Invalid-input case % failed to acquire its lease', v_index;
    END IF;
    INSERT INTO public.market_sync_runs (
      id, sync_key, scope, state_name, status
    )
    VALUES (v_run_ids[v_index], v_sync_key, 'state', 'Karnataka', 'running');
    SELECT public.market_begin_historical_replay_run(
      v_sync_key, v_owner_ids[v_index], v_generation, v_run_ids[v_index],
      v_day, v_day
    ) INTO v_ok;
    IF v_ok IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'Invalid-input case % failed to register its range', v_index;
    END IF;

    IF v_index = 1 THEN
      v_records := pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'market_location_id', '72000000-0000-4000-8000-000000000001',
          'variety', 'Local',
          'grade', 'FAQ',
          'reporting_date', '2025-11-21',
          'minimum_price', 10,
          'maximum_price', 20,
          'modal_price', 15,
          'original_unit', 'quintal',
          'unit_verified', false,
          'source', 'data.gov.in',
          'source_resource_id', 'phase-3o-b-local-fixture',
          'source_record_id', 'malformed-missing-commodity',
          'observation_key', 'invalid-observation',
          'source_record_key', 'invalid-malformed-key'
        )
      );
      v_rejected := false;
      BEGIN
        PERFORM public.market_commit_sync_page(
          v_sync_key, v_owner_ids[v_index], v_generation, v_run_ids[v_index],
          v_day, 0, 1, 1, 0, 0, v_records, v_day + 1, 0
        );
      EXCEPTION WHEN SQLSTATE '23502' THEN
        v_rejected := true;
      END;
      IF NOT v_rejected THEN
        RAISE EXCEPTION 'Malformed database record was not rejected';
      END IF;
    ELSE
      SELECT pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
        'commodity_id', '71000000-0000-4000-8000-000000000001',
        'market_location_id', '72000000-0000-4000-8000-000000000001',
        'variety', 'Local',
        'grade', 'FAQ',
        'reporting_date', '2025-11-22',
        'minimum_price', 10,
        'maximum_price', 20,
        'modal_price', 15,
        'original_unit', 'quintal',
        'unit_verified', false,
        'source', 'data.gov.in',
        'source_resource_id', 'phase-3o-b-local-fixture',
        'source_record_id', 'mismatched-reporting-date',
        'observation_key', 'invalid-observation-date',
        'source_record_key', 'invalid-date-key'
      ))
      INTO v_records;
      v_rejected := false;
      BEGIN
        PERFORM public.market_commit_sync_page(
          v_sync_key, v_owner_ids[v_index], v_generation, v_run_ids[v_index],
          v_day, 0, 1, 1, 0, 0, v_records, v_day + 1, 0
        );
      EXCEPTION WHEN SQLSTATE '22023' THEN
        v_rejected := true;
      END;
      IF NOT v_rejected THEN
        RAISE EXCEPTION 'Mismatched reporting date was not rejected';
      END IF;
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.market_sync_state AS state
      WHERE state.sync_key = v_sync_key
        AND state.next_reporting_date = v_day
        AND state.next_offset = 0
        AND state.lease_owner = v_owner_ids[v_index]
        AND state.lease_generation = v_generation
    ) THEN
      RAISE EXCEPTION 'Invalid-input case % changed the replay cursor before lease release', v_index;
    END IF;

    IF (
      SELECT coalesce(
        pg_catalog.jsonb_agg(pg_catalog.to_jsonb(price) ORDER BY price.id),
        '[]'::jsonb
      )
      FROM public.market_price_records AS price
    ) IS DISTINCT FROM v_before_rows THEN
      RAISE EXCEPTION 'Invalid-input case % changed any existing price-row column', v_index;
    END IF;

    IF (
      SELECT pg_catalog.to_jsonb(state)
      FROM public.market_sync_state AS state
      WHERE state.sync_key = 'state:karnataka'
    ) IS DISTINCT FROM (
      SELECT snapshot.row_image
      FROM market_idempotency_fixture.original_state_snapshot AS snapshot
      WHERE snapshot.sync_key = 'state:karnataka'
    ) THEN
      RAISE EXCEPTION 'Invalid-input case % changed the original Karnataka synchronization state',
        v_index;
    END IF;

    SELECT public.market_release_sync_lease(
      v_sync_key, v_owner_ids[v_index], v_generation, v_run_ids[v_index],
      'partial', 'fixture_invalid_input', 'Expected fixture rejection', NULL
    )
    INTO v_ok;
    IF v_ok IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'Invalid-input case % did not safely release its lease', v_index;
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.market_sync_runs AS run
      WHERE run.id = v_run_ids[v_index]
        AND run.sync_key = v_sync_key
        AND run.scope = 'state'
        AND run.state_name = 'Karnataka'
        AND run.status = 'partial'
        AND run.error_code = 'fixture_invalid_input'
        AND run.error_message = 'Expected fixture rejection'
        AND run.completed_at IS NOT NULL
        AND run.pages_requested = 0
        AND run.pages_succeeded = 0
        AND run.pages_failed = 0
        AND run.records_received = 0
        AND run.records_upserted = 0
        AND run.records_deduplicated = 0
        AND run.records_rejected = 0
        AND run.required_from_date = v_day
        AND run.required_through_date = v_day
    ) THEN
      RAISE EXCEPTION 'Invalid-input case % run status, error, counters, or range were incorrect',
        v_index;
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.market_sync_state AS state
      WHERE state.sync_key = v_sync_key
        AND state.scope = 'state'
        AND state.state_name = 'Karnataka'
        AND state.status = 'partial'
        AND state.next_reporting_date = v_day
        AND state.next_offset = 0
        AND state.last_run_id = v_run_ids[v_index]
        AND state.failure_count = 1
        AND state.last_error_code = 'fixture_invalid_input'
        AND state.next_attempt_at IS NULL
        AND state.lease_owner IS NULL
        AND state.lease_expires_at IS NULL
        AND state.lease_generation = v_generation
    ) THEN
      RAISE EXCEPTION 'Invalid-input case % did not leave a partial cursor with a safely released lease',
        v_index;
    END IF;

    IF (
      SELECT coalesce(
        pg_catalog.jsonb_agg(pg_catalog.to_jsonb(price) ORDER BY price.id),
        '[]'::jsonb
      )
      FROM public.market_price_records AS price
    ) IS DISTINCT FROM v_before_rows THEN
      RAISE EXCEPTION 'Invalid-input case % changed existing price rows while releasing the lease',
        v_index;
    END IF;

    IF (
      SELECT pg_catalog.to_jsonb(state)
      FROM public.market_sync_state AS state
      WHERE state.sync_key = 'state:karnataka'
    ) IS DISTINCT FROM (
      SELECT snapshot.row_image
      FROM market_idempotency_fixture.original_state_snapshot AS snapshot
      WHERE snapshot.sync_key = 'state:karnataka'
    ) THEN
      RAISE EXCEPTION 'Invalid-input case % changed the original Karnataka synchronization state after release',
        v_index;
    END IF;
  END LOOP;

  RAISE NOTICE 'PASS: malformed SQL row and mismatched reporting-date cursor protection';
END;
$invalid_cases$;
RESET ROLE;
\endif

SELECT
  source_resource_id,
  count(*) AS stored_price_rows,
  count(DISTINCT source_record_key) AS unique_source_identities
FROM public.market_price_records
WHERE source_resource_id = 'phase-3o-b-local-fixture'
GROUP BY source_resource_id;
