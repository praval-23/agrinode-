\set ON_ERROR_STOP on
select pg_catalog.set_config('agri.expected_data_dir', :'expected_data_dir', false);

begin;

do $target_guard$
declare
  v_config market_idempotency_optimized.config%rowtype;
  v_expected_data_dir text := replace(
    pg_catalog.current_setting('agri.expected_data_dir'), chr(92), '/'
  );
begin
  select * into v_config
  from market_idempotency_optimized.config;
  if not found
    or pg_catalog.current_database() <> v_config.expected_database
    or pg_catalog.current_database() <> 'agrinode_market_write_treatment_5_r1'
    or pg_catalog.current_setting('port')::integer <> 55443
    or v_config.expected_port <> 55443
    or pg_catalog.current_setting('server_version_num') <> '170012'
    or pg_catalog.inet_server_addr() <> '127.0.0.1'::inet
    or v_config.fixture_scale <> 5
    or v_config.replication <> 1
    or replace(pg_catalog.current_setting('data_directory'), chr(92), '/')
      <> v_expected_data_dir
    or replace(v_config.expected_data_dir, chr(92), '/') <> v_expected_data_dir
    or (select count(*) from market_idempotency_optimized.pass_results) <> 4 then
    raise exception 'Behavioral checks require the exact approved target and four verified fixture passes';
  end if;
end;
$target_guard$;

create temporary table validation_session_marker (
  marker boolean
) on commit drop;

create function pg_temp.start_optimization_validation_run(
  p_sync_key text,
  p_run_id uuid,
  p_owner uuid,
  p_start_date date,
  p_through_date date
) returns bigint
language plpgsql
set search_path = pg_catalog
as $function$
declare
  v_generation bigint;
begin
  insert into public.market_sync_state(
    sync_key, scope, state_name, status, next_reporting_date, next_offset
  ) values (p_sync_key, 'state', 'Karnataka', 'idle', p_start_date, 0);

  v_generation := public.market_claim_sync_lease(
    p_sync_key, 'state', 'Karnataka', p_owner, 600
  );
  if v_generation is null then
    raise exception 'Validation lease claim failed';
  end if;

  insert into public.market_sync_runs(
    id, sync_key, scope, state_name, status,
    price_records_inserted, price_records_updated, price_records_unchanged
  ) values (p_run_id, p_sync_key, 'state', 'Karnataka', 'running', 0, 0, 0);

  if not public.market_begin_sync_run(
    p_sync_key, p_owner, v_generation, p_run_id, p_through_date
  ) then
    raise exception 'Validation run registration failed';
  end if;
  return v_generation;
end;
$function$;

do $behavioral_assertions$
declare
  v_config market_idempotency_optimized.config%rowtype;
  v_commodity public.market_commodities%rowtype;
  v_location public.market_locations%rowtype;
  v_source market_idempotency_optimized.records%rowtype;
  v_price public.market_price_records%rowtype;
  v_generation bigint;
  v_result record;
  v_changed_payload jsonb;
  v_invalid_payload jsonb;
  v_atomic_payload jsonb;
  v_default_payload jsonb;
  v_inserted_count integer;
  v_updated_count integer;
  v_unchanged_count integer;
  v_processed integer;
  v_before_id uuid;
  v_before_first_retrieved timestamptz;
  v_before_last_retrieved timestamptz;
  v_before_modal numeric;
  v_before_run_id uuid;
  v_default_id uuid;
  v_default_first_retrieved timestamptz;
  v_default_last_retrieved timestamptz;
  v_dimension_payload jsonb;
  v_dimension_seen_at timestamptz;
  v_dimension_returned_count integer;
  v_dimension_returned_id uuid;
  v_invalid_location uuid := 'ffffffff-ffff-4fff-8fff-ffffffffffff';
begin
  select * into v_config
  from market_idempotency_optimized.config;

  select * into v_source
  from market_idempotency_optimized.records
  where source_record_key = 'fixture-source-a';
  if not found then
    raise exception 'Behavioral checks require the five-record optimized fixture';
  end if;

  select * into v_price
  from public.market_price_records as price
  where price.source = v_source.source
    and price.source_resource_id = v_source.source_resource_id
    and price.source_record_key = v_source.source_record_key;
  v_before_id := v_price.id;
  v_before_first_retrieved := v_price.first_retrieved_at;
  v_before_last_retrieved := v_price.last_retrieved_at;
  v_before_modal := v_price.modal_price;
  v_before_run_id := v_price.last_sync_run_id;

  v_changed_payload := pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
    'commodity_id', v_price.commodity_id,
    'market_location_id', v_price.market_location_id,
    'variety', v_price.variety,
    'grade', null,
    'reporting_date', v_price.reporting_date,
    'minimum_price', v_price.minimum_price,
    'maximum_price', v_price.maximum_price,
    'modal_price', v_price.modal_price + 1,
    'original_unit', v_price.original_unit,
    'unit_verified', v_price.unit_verified,
    'source', v_price.source,
    'source_resource_id', v_price.source_resource_id,
    'source_record_id', v_price.source_record_id,
    'observation_key', v_price.observation_key,
    'source_record_key', v_price.source_record_key
  ));

  v_generation := pg_temp.start_optimization_validation_run(
    'test:phase-3oc-validation:material',
    '86000000-0000-4000-8000-000000000001',
    '87000000-0000-4000-8000-000000000001',
    date '2025-11-18',
    date '2025-11-18'
  );

  select result.processed_candidates, result.price_records_inserted,
         result.price_records_updated, result.price_records_unchanged
  into v_result
  from public.market_commit_sync_page_v2(
    'test:phase-3oc-validation:material',
    '87000000-0000-4000-8000-000000000001',
    v_generation,
    '86000000-0000-4000-8000-000000000001',
    date '2025-11-18', 0, 1, 1, 0, 0, v_changed_payload, date '2025-11-19', 0
  ) as result;

  if v_result.processed_candidates <> 1
    or v_result.price_records_inserted <> 0
    or v_result.price_records_updated <> 1
    or v_result.price_records_unchanged <> 0 then
    raise exception 'A genuine null-safe material change was not classified as one update';
  end if;
  select * into v_price
  from public.market_price_records as price
  where price.id = v_before_id;
  if v_price.id is distinct from v_before_id
    or v_price.first_retrieved_at is distinct from v_before_first_retrieved
    or v_price.last_retrieved_at <= v_before_last_retrieved
    or v_price.last_sync_run_id is distinct from '86000000-0000-4000-8000-000000000001'::uuid
    or v_price.grade is not null
    or v_price.modal_price is distinct from v_before_modal + 1 then
    raise exception 'Material update did not preserve stable identity/first retrieval or update the changed payload';
  end if;

  if not public.market_release_sync_lease(
    'test:phase-3oc-validation:material',
    '87000000-0000-4000-8000-000000000001',
    v_generation,
    '86000000-0000-4000-8000-000000000001',
    'succeeded', null, null, null
  ) then
    raise exception 'Material update validation run failed to release';
  end if;

  v_generation := pg_temp.start_optimization_validation_run(
    'test:phase-3oc-validation:unchanged',
    '86000000-0000-4000-8000-000000000002',
    '87000000-0000-4000-8000-000000000002',
    date '2025-11-18',
    date '2025-11-18'
  );
  select result.processed_candidates, result.price_records_inserted,
         result.price_records_updated, result.price_records_unchanged
  into v_result
  from public.market_commit_sync_page_v2(
    'test:phase-3oc-validation:unchanged',
    '87000000-0000-4000-8000-000000000002',
    v_generation,
    '86000000-0000-4000-8000-000000000002',
    date '2025-11-18', 0, 1, 1, 0, 0, v_changed_payload, date '2025-11-19', 0
  ) as result;
  if v_result.processed_candidates <> 1
    or v_result.price_records_inserted <> 0
    or v_result.price_records_updated <> 0
    or v_result.price_records_unchanged <> 1 then
    raise exception 'Identical NULL-containing payload was not classified as unchanged';
  end if;
  select price.id, price.first_retrieved_at, price.last_retrieved_at, price.last_sync_run_id
  into v_before_id, v_before_first_retrieved, v_before_last_retrieved, v_before_run_id
  from public.market_price_records as price
  where price.source_record_key = 'fixture-source-a'
    and price.source_resource_id = v_config.source_resource_id;
  if v_before_id is distinct from v_price.id
    or v_before_first_retrieved is distinct from v_price.first_retrieved_at
    or v_before_last_retrieved is distinct from v_price.last_retrieved_at
    or v_before_run_id is distinct from v_price.last_sync_run_id then
    raise exception 'Unchanged price observation rewrote material metadata';
  end if;

  v_default_payload := pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
    'commodity_id', v_price.commodity_id,
    'market_location_id', v_price.market_location_id,
    'variety', null,
    'grade', v_price.grade,
    'reporting_date', v_price.reporting_date,
    'minimum_price', v_price.minimum_price,
    'maximum_price', v_price.maximum_price,
    'modal_price', v_price.modal_price,
    'original_unit', v_price.original_unit,
    'unit_verified', null,
    'source', v_price.source,
    'source_resource_id', v_config.source_resource_id,
    'source_record_id', 'phase-3oc-null-default',
    'observation_key', 'phase-3oc-null-default-observation',
    'source_record_key', 'phase-3oc-null-default'
  ));
  v_generation := pg_temp.start_optimization_validation_run(
    'test:phase-3oc-validation:null-default-seed',
    '86000000-0000-4000-8000-000000000007',
    '87000000-0000-4000-8000-000000000007',
    date '2025-11-18',
    date '2025-11-18'
  );
  select result.processed_candidates, result.price_records_inserted,
         result.price_records_updated, result.price_records_unchanged
  into v_result
  from public.market_commit_sync_page_v2(
    'test:phase-3oc-validation:null-default-seed',
    '87000000-0000-4000-8000-000000000007',
    v_generation,
    '86000000-0000-4000-8000-000000000007',
    date '2025-11-18', 0, 1, 1, 0, 0,
    v_default_payload, date '2025-11-19', 0
  ) as result;
  if v_result.processed_candidates <> 1
    or v_result.price_records_inserted <> 1
    or v_result.price_records_updated <> 0
    or v_result.price_records_unchanged <> 0 then
    raise exception 'NULL default-equivalent candidate was not inserted with normalized values';
  end if;
  if not public.market_release_sync_lease(
    'test:phase-3oc-validation:null-default-seed',
    '87000000-0000-4000-8000-000000000007',
    v_generation,
    '86000000-0000-4000-8000-000000000007',
    'succeeded', null, null, null
  ) then
    raise exception 'NULL default-equivalent seed run failed to release';
  end if;
  select price.id, price.first_retrieved_at, price.last_retrieved_at
  into v_default_id, v_default_first_retrieved, v_default_last_retrieved
  from public.market_price_records as price
  where price.source = v_price.source
    and price.source_resource_id = v_config.source_resource_id
    and price.source_record_key = 'phase-3oc-null-default';

  v_generation := pg_temp.start_optimization_validation_run(
    'test:phase-3oc-validation:explicit-default-retry',
    '86000000-0000-4000-8000-000000000008',
    '87000000-0000-4000-8000-000000000008',
    date '2025-11-18',
    date '2025-11-18'
  );
  select result.processed_candidates, result.price_records_inserted,
         result.price_records_updated, result.price_records_unchanged
  into v_result
  from public.market_commit_sync_page_v2(
    'test:phase-3oc-validation:explicit-default-retry',
    '87000000-0000-4000-8000-000000000008',
    v_generation,
    '86000000-0000-4000-8000-000000000008',
    date '2025-11-18', 0, 1, 1, 0, 0,
    pg_catalog.jsonb_set(
      pg_catalog.jsonb_set(v_default_payload, '{0,variety}', '"Unknown"'::jsonb),
      '{0,unit_verified}', 'false'::jsonb
    ),
    date '2025-11-19', 0
  ) as result;
  if v_result.processed_candidates <> 1
    or v_result.price_records_inserted <> 0
    or v_result.price_records_updated <> 0
    or v_result.price_records_unchanged <> 1 then
    raise exception 'Explicit default values were not classified as unchanged against NULL inputs';
  end if;
  if not public.market_release_sync_lease(
    'test:phase-3oc-validation:explicit-default-retry',
    '87000000-0000-4000-8000-000000000008',
    v_generation,
    '86000000-0000-4000-8000-000000000008',
    'succeeded', null, null, null
  ) then
    raise exception 'Explicit default-equivalent retry run failed to release';
  end if;

  v_generation := pg_temp.start_optimization_validation_run(
    'test:phase-3oc-validation:null-default-retry',
    '86000000-0000-4000-8000-000000000009',
    '87000000-0000-4000-8000-000000000009',
    date '2025-11-18',
    date '2025-11-18'
  );
  select result.processed_candidates, result.price_records_inserted,
         result.price_records_updated, result.price_records_unchanged
  into v_result
  from public.market_commit_sync_page_v2(
    'test:phase-3oc-validation:null-default-retry',
    '87000000-0000-4000-8000-000000000009',
    v_generation,
    '86000000-0000-4000-8000-000000000009',
    date '2025-11-18', 0, 1, 1, 0, 0,
    v_default_payload, date '2025-11-19', 0
  ) as result;
  if v_result.processed_candidates <> 1
    or v_result.price_records_inserted <> 0
    or v_result.price_records_updated <> 0
    or v_result.price_records_unchanged <> 1 then
    raise exception 'Repeated NULL default-equivalent payload was not classified as unchanged';
  end if;
  if not public.market_release_sync_lease(
    'test:phase-3oc-validation:null-default-retry',
    '87000000-0000-4000-8000-000000000009',
    v_generation,
    '86000000-0000-4000-8000-000000000009',
    'succeeded', null, null, null
  ) then
    raise exception 'Repeated NULL default-equivalent run failed to release';
  end if;
  if not exists (
    select 1
    from public.market_price_records as price
    where price.id = v_default_id
      and price.variety = 'Unknown'
      and price.unit_verified = false
      and price.first_retrieved_at = v_default_first_retrieved
      and price.last_retrieved_at = v_default_last_retrieved
      and price.last_sync_run_id = '86000000-0000-4000-8000-000000000007'
  ) then
    raise exception 'Repeated NULL/default-equivalent candidates rewrote stable price metadata';
  end if;

  v_generation := pg_temp.start_optimization_validation_run(
    'test:phase-3oc-validation:legacy-wrapper',
    '86000000-0000-4000-8000-000000000003',
    '87000000-0000-4000-8000-000000000003',
    date '2025-11-18',
    date '2025-11-18'
  );
  select public.market_commit_sync_page(
    'test:phase-3oc-validation:legacy-wrapper',
    '87000000-0000-4000-8000-000000000003',
    v_generation,
    '86000000-0000-4000-8000-000000000003',
    date '2025-11-18', 0, 1, 1, 0, 0, v_changed_payload, date '2025-11-19', 0
  ) into v_processed;
  if v_processed <> 1
    or (select run.records_upserted from public.market_sync_runs as run
        where run.id = '86000000-0000-4000-8000-000000000003') <> 1
    or (select run.price_records_unchanged from public.market_sync_runs as run
        where run.id = '86000000-0000-4000-8000-000000000003') <> 1 then
    raise exception 'Legacy integer-returning RPC wrapper changed its candidate contract';
  end if;

  v_generation := pg_temp.start_optimization_validation_run(
    'test:phase-3oc-validation:empty-date',
    '86000000-0000-4000-8000-000000000004',
    '87000000-0000-4000-8000-000000000004',
    date '2025-11-21',
    date '2025-11-21'
  );
  select result.processed_candidates, result.price_records_inserted,
         result.price_records_updated, result.price_records_unchanged
  into v_result
  from public.market_commit_sync_page_v2(
    'test:phase-3oc-validation:empty-date',
    '87000000-0000-4000-8000-000000000004',
    v_generation,
    '86000000-0000-4000-8000-000000000004',
    date '2025-11-21', 0, 0, 0, 0, 0, '[]'::jsonb, date '2025-11-22', 0
  ) as result;
  if v_result.processed_candidates <> 0
    or v_result.price_records_inserted <> 0
    or v_result.price_records_updated <> 0
    or v_result.price_records_unchanged <> 0
    or (select run.from_reporting_date from public.market_sync_runs as run
        where run.id = '86000000-0000-4000-8000-000000000004') is not null
    or (select run.through_reporting_date from public.market_sync_runs as run
        where run.id = '86000000-0000-4000-8000-000000000004') is not null
    or (select run.coverage_from_reporting_date from public.market_sync_runs as run
        where run.id = '86000000-0000-4000-8000-000000000004') is distinct from date '2025-11-21'
    or (select state.latest_reporting_date from public.market_sync_state as state
        where state.sync_key = 'test:phase-3oc-validation:empty-date') is not null
    or (select state.latest_covered_reporting_date from public.market_sync_state as state
        where state.sync_key = 'test:phase-3oc-validation:empty-date') is distinct from date '2025-11-21' then
    raise exception 'Empty checked date incorrectly became price availability or failed to advance coverage';
  end if;

  v_generation := pg_temp.start_optimization_validation_run(
    'test:phase-3oc-validation:atomic',
    '86000000-0000-4000-8000-000000000005',
    '87000000-0000-4000-8000-000000000005',
    date '2025-11-18',
    date '2025-11-18'
  );

  begin
    perform public.market_commit_sync_page_v2(
      'test:phase-3oc-validation:atomic',
      '87000000-0000-4000-8000-000000000005',
      v_generation + 1,
      '86000000-0000-4000-8000-000000000005',
      date '2025-11-18', 0, 1, 1, 0, 0,
      pg_catalog.jsonb_build_array(v_changed_payload->0),
      date '2025-11-19', 0
    );
    raise exception 'Stale lease generation unexpectedly committed';
  exception when sqlstate '55000' then
    null;
  end;

  v_invalid_payload := pg_catalog.jsonb_build_array(
    v_changed_payload->0,
    pg_catalog.jsonb_build_object(
      'commodity_id', v_source.commodity_id,
      'market_location_id', v_invalid_location,
      'variety', 'Local',
      'grade', 'FAQ',
      'reporting_date', date '2025-11-18',
      'minimum_price', 1000,
      'maximum_price', 1500,
      'modal_price', 1250,
      'original_unit', 'quintal',
      'unit_verified', true,
      'source', 'data.gov.in',
      'source_resource_id', v_config.source_resource_id,
      'source_record_id', 'atomic-invalid-record',
      'observation_key', 'atomic-invalid-observation',
      'source_record_key', 'zz-atomic-invalid-source-key'
    )
  );
  v_atomic_payload := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_set(
      v_changed_payload->0,
      '{modal_price}',
      pg_catalog.to_jsonb((v_changed_payload->0->>'modal_price')::numeric + 1)
    ),
    v_invalid_payload->1
  );

  begin
    perform public.market_commit_sync_page_v2(
      'test:phase-3oc-validation:atomic',
      '87000000-0000-4000-8000-000000000005',
      v_generation,
      '86000000-0000-4000-8000-000000000005',
      date '2025-11-18', 0, 2, 2, 0, 0,
      v_atomic_payload, date '2025-11-19', 0
    );
    raise exception 'Invalid foreign-key candidate unexpectedly committed';
  exception when foreign_key_violation then
    null;
  end;

  select * into v_price
  from public.market_price_records as price
  where price.id = v_before_id;
  if v_price.modal_price is distinct from v_before_modal + 1
    or (select run.records_upserted from public.market_sync_runs as run
        where run.id = '86000000-0000-4000-8000-000000000005') <> 0
    or (select run.price_records_updated from public.market_sync_runs as run
        where run.id = '86000000-0000-4000-8000-000000000005') <> 0
    or (select state.next_reporting_date from public.market_sync_state as state
        where state.sync_key = 'test:phase-3oc-validation:atomic') is distinct from date '2025-11-18'
    or (select state.next_offset from public.market_sync_state as state
        where state.sync_key = 'test:phase-3oc-validation:atomic') <> 0 then
    raise exception 'Failed page did not roll back its partial price update, counters, and cursor';
  end if;

  v_generation := pg_temp.start_optimization_validation_run(
    'test:phase-3oc-validation:input-validation',
    '86000000-0000-4000-8000-000000000006',
    '87000000-0000-4000-8000-000000000006',
    date '2025-11-18',
    date '2025-11-18'
  );
  begin
    perform public.market_commit_sync_page_v2(
      'test:phase-3oc-validation:input-validation',
      '87000000-0000-4000-8000-000000000006',
      v_generation,
      '86000000-0000-4000-8000-000000000006',
      date '2025-11-18', 0, 1, 1, 0, 0,
      pg_catalog.jsonb_set(v_changed_payload, '{0,reporting_date}', '"2025-11-19"'::jsonb),
      date '2025-11-19', 0
    );
    raise exception 'Unchanged identity with an out-of-page reporting date bypassed validation';
  exception when sqlstate '22023' then
    null;
  end;
  if (select run.records_upserted from public.market_sync_runs as run
      where run.id = '86000000-0000-4000-8000-000000000006') <> 0
    or (select state.next_reporting_date from public.market_sync_state as state
        where state.sync_key = 'test:phase-3oc-validation:input-validation') is distinct from date '2025-11-18' then
    raise exception 'Invalid unchanged candidate advanced counters or cursor';
  end if;

  select commodity.* into v_commodity
  from public.market_commodities as commodity
  join market_idempotency_optimized.commodities as fixture
    on fixture.normalized_name = commodity.normalized_name
  order by fixture.dimension_index
  limit 1;
  if not found then
    raise exception 'Dimension validation requires the optimized fixture commodity';
  end if;
  v_dimension_seen_at := v_commodity.last_seen_at + interval '1 minute';
  v_dimension_payload := pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
    'canonical_name', v_commodity.canonical_name || ' Phase 3O-C',
    'normalized_name', v_commodity.normalized_name,
    'last_seen_at', v_dimension_seen_at
  ));
  select count(*), (pg_catalog.array_agg(returned.id))[1]
  into v_dimension_returned_count, v_dimension_returned_id
  from public.market_upsert_commodities_v2(v_dimension_payload) as returned;
  if v_dimension_returned_count <> 1
    or v_dimension_returned_id is distinct from v_commodity.id
    or not exists (
      select 1
      from public.market_commodities as commodity
      where commodity.id = v_commodity.id
        and commodity.canonical_name = v_commodity.canonical_name || ' Phase 3O-C'
        and commodity.last_seen_at = v_dimension_seen_at
    ) then
    raise exception 'Material commodity update did not preserve its ID or refresh material metadata';
  end if;

  v_dimension_payload := pg_catalog.jsonb_set(
    v_dimension_payload,
    '{0,last_seen_at}',
    pg_catalog.to_jsonb(v_dimension_seen_at + interval '1 day')
  );
  select count(*), (pg_catalog.array_agg(returned.id))[1]
  into v_dimension_returned_count, v_dimension_returned_id
  from public.market_upsert_commodities_v2(v_dimension_payload) as returned;
  if v_dimension_returned_count <> 1
    or v_dimension_returned_id is distinct from v_commodity.id
    or not exists (
      select 1
      from public.market_commodities as commodity
      where commodity.id = v_commodity.id
        and commodity.last_seen_at = v_dimension_seen_at
    ) then
    raise exception 'Unchanged commodity upsert failed to return its ID or rewrote material metadata';
  end if;

  select location.* into v_location
  from public.market_locations as location
  join market_idempotency_optimized.locations as fixture
    on fixture.location_key = location.location_key
  order by fixture.dimension_index
  limit 1;
  if not found then
    raise exception 'Dimension validation requires the optimized fixture location';
  end if;
  v_dimension_seen_at := v_location.last_seen_at + interval '1 minute';
  v_dimension_payload := pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
    'location_key', v_location.location_key,
    'market_name', v_location.market_name || ' Phase 3O-C',
    'normalized_market_name', v_location.normalized_market_name || ' phase 3oc',
    'district', v_location.district,
    'normalized_district', v_location.normalized_district,
    'state', v_location.state,
    'normalized_state', v_location.normalized_state,
    'market_code', v_location.market_code,
    'district_code', v_location.district_code,
    'state_code', v_location.state_code,
    'latitude', v_location.latitude,
    'longitude', v_location.longitude,
    'source', v_location.source,
    'last_seen_at', v_dimension_seen_at
  ));
  select count(*), (pg_catalog.array_agg(returned.id))[1]
  into v_dimension_returned_count, v_dimension_returned_id
  from public.market_upsert_locations_v2(v_dimension_payload) as returned;
  if v_dimension_returned_count <> 1
    or v_dimension_returned_id is distinct from v_location.id
    or not exists (
      select 1
      from public.market_locations as location
      where location.id = v_location.id
        and location.market_name = v_location.market_name || ' Phase 3O-C'
        and location.normalized_market_name = v_location.normalized_market_name || ' phase 3oc'
        and location.last_seen_at = v_dimension_seen_at
    ) then
    raise exception 'Material location update did not preserve its ID or refresh material metadata';
  end if;

  v_dimension_payload := pg_catalog.jsonb_set(
    v_dimension_payload,
    '{0,last_seen_at}',
    pg_catalog.to_jsonb(v_dimension_seen_at + interval '1 day')
  );
  select count(*), (pg_catalog.array_agg(returned.id))[1]
  into v_dimension_returned_count, v_dimension_returned_id
  from public.market_upsert_locations_v2(v_dimension_payload) as returned;
  if v_dimension_returned_count <> 1
    or v_dimension_returned_id is distinct from v_location.id
    or not exists (
      select 1
      from public.market_locations as location
      where location.id = v_location.id
        and location.last_seen_at = v_dimension_seen_at
    ) then
    raise exception 'Unchanged location upsert failed to return its ID or rewrote material metadata';
  end if;
end;
$behavioral_assertions$;

rollback;
