\set ON_ERROR_STOP on

-- Separate, draft-only fixture for Migration 004. Never reuse the completed
-- Phase 3O-B fixture database or its replay identifiers.
select pg_catalog.set_config('agri.expected_database', :'expected_database', false);
select pg_catalog.set_config('agri.expected_data_dir', :'expected_data_dir', false);
select pg_catalog.set_config('agri.expected_port', :'expected_port', false);
select pg_catalog.set_config('agri.fixture_scale', :'fixture_scale', false);
select pg_catalog.set_config('agri.fixture_replication', :'fixture_replication', false);

begin;

set local lock_timeout = '5s';

do $target_guard$
declare
  v_scale integer := pg_catalog.current_setting('agri.fixture_scale')::integer;
  v_replication integer := pg_catalog.current_setting('agri.fixture_replication')::integer;
  v_expected_database text := pg_catalog.current_setting('agri.expected_database');
  v_expected_port integer := pg_catalog.current_setting('agri.expected_port')::integer;
  v_expected_data_dir text := replace(
    pg_catalog.current_setting('agri.expected_data_dir'), chr(92), '/'
  );
  v_actual_data_dir text := replace(
    pg_catalog.current_setting('data_directory'), chr(92), '/'
  );
begin
  if v_scale not in (5, 10000, 50000)
    or v_replication not between 1 and 3
    or v_expected_database <> format(
      'agrinode_market_write_treatment_%s_r%s',
      v_scale,
      v_replication
    )
    or pg_catalog.current_database() <> v_expected_database
    or pg_catalog.current_setting('port')::integer <> v_expected_port
    or v_expected_port <> 55443
    or pg_catalog.current_setting('server_version_num') <> '170012'
    or pg_catalog.inet_server_addr() <> '127.0.0.1'::inet
    or v_actual_data_dir <> v_expected_data_dir then
    raise exception 'Fixture requires its exact approved localhost PostgreSQL 17.12 target identity';
  end if;
end;
$target_guard$;

do $setup_preflight$
begin
  if pg_catalog.to_regclass('public.market_price_records') is null
    or pg_catalog.to_regprocedure(
      'public.market_commit_sync_page_v2(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
    ) is null
    or pg_catalog.to_regprocedure('public.market_upsert_commodities_v2(jsonb)') is null
    or pg_catalog.to_regprocedure('public.market_upsert_locations_v2(jsonb)') is null then
    raise exception 'Approved migrations 002, 003 and 004 must already be installed';
  end if;

  if pg_catalog.to_regnamespace('market_idempotency_optimized') is not null then
    raise exception 'Optimized fixture schema already exists; refusing reuse';
  end if;

  if exists (select 1 from public.market_price_records)
    or exists (select 1 from public.market_commodities)
    or exists (select 1 from public.market_locations)
    or exists (select 1 from public.market_sync_runs)
    or exists (select 1 from public.market_sync_state)
    or exists (select 1 from public.market_sync_replay_windows) then
    raise exception 'Optimized fixture requires empty market tables in its isolated database';
  end if;
end;
$setup_preflight$;

create schema market_idempotency_optimized;

create table market_idempotency_optimized.config (
  singleton boolean primary key default true check (singleton),
  fixture_scale integer not null check (fixture_scale in (5, 10000, 50000)),
  replication integer not null check (replication between 1 and 3),
  expected_database text not null,
  expected_data_dir text not null,
  expected_port integer not null,
  source_resource_id text not null unique,
  start_date date not null,
  through_date date not null,
  dimension_seen_at timestamptz not null
);

create table market_idempotency_optimized.commodities (
  dimension_index integer primary key,
  canonical_name text not null,
  normalized_name text not null unique,
  commodity_id uuid not null unique
);

create table market_idempotency_optimized.locations (
  dimension_index integer primary key,
  location_key text not null unique,
  location_id uuid not null unique
);

create table market_idempotency_optimized.records (
  identity_number integer primary key,
  source text not null,
  source_resource_id text not null,
  source_record_id text not null,
  source_record_key text not null unique,
  observation_key text not null,
  reporting_date date not null,
  commodity_id uuid not null,
  market_location_id uuid not null,
  variety text not null,
  grade text,
  minimum_price numeric,
  maximum_price numeric,
  modal_price numeric,
  original_unit text,
  unit_verified boolean not null
);

create table market_idempotency_optimized.pass_inputs (
  pass_number integer not null check (pass_number between 1 and 4),
  ordinal integer not null check (ordinal > 0),
  source_record_key text not null,
  primary key (pass_number, ordinal)
);

create table market_idempotency_optimized.pass_results (
  pass_number integer primary key check (pass_number between 1 and 4),
  run_id uuid not null unique,
  sync_key text not null unique,
  raw_inputs integer not null,
  processed_candidates integer not null,
  inserted integer not null,
  updated integer not null,
  unchanged integer not null,
  within_pass_duplicates integer not null,
  stored_unique_identities integer not null
);

create table market_idempotency_optimized.pass_sessions (
  pass_number integer primary key check (pass_number between 1 and 4),
  run_id uuid not null unique,
  sync_key text not null unique,
  lease_owner uuid not null,
  lease_generation bigint not null
);

create table market_idempotency_optimized.pass_pages (
  pass_number integer not null references market_idempotency_optimized.pass_sessions(pass_number),
  reporting_date date not null,
  raw_inputs integer not null,
  processed_candidates integer not null,
  inserted integer not null,
  updated integer not null,
  unchanged integer not null,
  within_pass_duplicates integer not null,
  primary key (pass_number, reporting_date)
);

create table market_idempotency_optimized.price_snapshots (
  pass_number integer not null references market_idempotency_optimized.pass_results(pass_number),
  source_record_key text not null,
  row_id uuid not null,
  first_retrieved_at timestamptz not null,
  last_retrieved_at timestamptz not null,
  last_sync_run_id uuid,
  business_values jsonb not null,
  primary key (pass_number, source_record_key)
);

insert into market_idempotency_optimized.config (
  fixture_scale, replication, expected_database, expected_data_dir, expected_port,
  source_resource_id, start_date, through_date, dimension_seen_at
)
select
  pg_catalog.current_setting('agri.fixture_scale')::integer,
  pg_catalog.current_setting('agri.fixture_replication')::integer,
  pg_catalog.current_setting('agri.expected_database'),
  pg_catalog.current_setting('agri.expected_data_dir'),
  pg_catalog.current_setting('agri.expected_port')::integer,
  'phase-3o-c-optimized-' || pg_catalog.current_setting('agri.fixture_scale'),
  case when pg_catalog.current_setting('agri.fixture_scale')::integer = 5
    then date '2025-11-18' else date '2025-11-01' end,
  case when pg_catalog.current_setting('agri.fixture_scale')::integer = 5
    then date '2025-11-20'
    else date '2025-11-01'
      + (pg_catalog.current_setting('agri.fixture_scale')::integer / 1000 - 1) end,
  timestamptz '2026-01-01 00:00:00+00';

do $dimension_setup$
declare
  v_scale integer;
  v_commodity_count integer;
  v_location_count integer;
  v_seen_at timestamptz;
  v_rows jsonb;
  v_returned integer;
begin
  select fixture_scale, dimension_seen_at
  into v_scale, v_seen_at
  from market_idempotency_optimized.config;

  v_commodity_count := case when v_scale = 5 then 2 else 119 end;
  v_location_count := case when v_scale = 5 then 2 else 154 end;

  select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'canonical_name', 'Optimized Commodity ' || index_value,
    'normalized_name', 'optimized commodity ' || index_value,
    'last_seen_at', v_seen_at
  ) order by index_value)
  into v_rows
  from pg_catalog.generate_series(1, v_commodity_count) as generated(index_value);

  insert into market_idempotency_optimized.commodities (
    dimension_index, canonical_name, normalized_name, commodity_id
  )
  select requested.dimension_index, requested.canonical_name,
         requested.normalized_name, returned.id
  from (
    select generated.index_value as dimension_index,
      'Optimized Commodity ' || generated.index_value as canonical_name,
      'optimized commodity ' || generated.index_value as normalized_name
    from pg_catalog.generate_series(1, v_commodity_count) as generated(index_value)
  ) as requested
  join public.market_upsert_commodities_v2(v_rows) as returned
    on returned.normalized_name = requested.normalized_name;

  get diagnostics v_returned = row_count;
  if v_returned <> v_commodity_count then
    raise exception 'Commodity dimension RPC failed to resolve every requested ID';
  end if;

  select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'location_key', 'optimized-location-' || index_value,
    'market_name', 'Optimized Market ' || index_value,
    'normalized_market_name', 'optimized market ' || index_value,
    'district', 'Optimized District ' || index_value,
    'normalized_district', 'optimized district ' || index_value,
    'state', 'Karnataka',
    'normalized_state', 'Karnataka',
    'market_code', 'OM' || index_value,
    'district_code', 'OD' || index_value,
    'state_code', 'KA',
    'latitude', 12.0 + index_value::numeric / 1000,
    'longitude', 76.0 + index_value::numeric / 1000,
    'source', 'data.gov.in',
    'last_seen_at', v_seen_at
  ) order by index_value)
  into v_rows
  from pg_catalog.generate_series(1, v_location_count) as generated(index_value);

  insert into market_idempotency_optimized.locations (
    dimension_index, location_key, location_id
  )
  select requested.dimension_index, requested.location_key, returned.id
  from (
    select generated.index_value as dimension_index,
      'optimized-location-' || generated.index_value as location_key
    from pg_catalog.generate_series(1, v_location_count) as generated(index_value)
  ) as requested
  join public.market_upsert_locations_v2(v_rows) as returned
    on returned.location_key = requested.location_key;

  get diagnostics v_returned = row_count;
  if v_returned <> v_location_count then
    raise exception 'Location dimension RPC failed to resolve every requested ID';
  end if;
end;
$dimension_setup$;

do $record_setup$
declare
  v_scale integer;
  v_resource_id text;
  v_start_date date;
begin
  select fixture_scale, source_resource_id, start_date
  into v_scale, v_resource_id, v_start_date
  from market_idempotency_optimized.config;

  if v_scale = 5 then
    insert into market_idempotency_optimized.records (
      identity_number, source, source_resource_id, source_record_id,
      source_record_key, observation_key, reporting_date,
      commodity_id, market_location_id, variety, grade,
      minimum_price, maximum_price, modal_price, original_unit, unit_verified
    )
    select seed.identity_number,
      'data.gov.in', v_resource_id, 'optimized-record-' || seed.identity_number,
      seed.record_key, seed.observation_key, seed.reporting_date,
      commodity.commodity_id, location.location_id, seed.variety, seed.grade,
      seed.minimum_price, seed.maximum_price, seed.modal_price, 'quintal', true
    from (values
      (1, 'fixture-source-a', 'observation-variant-a', date '2025-11-18', 1, 1, 'Local', 'FAQ', 1000::numeric, 1500::numeric, 1250::numeric),
      (2, 'fixture-source-b', 'observation-variant-a', date '2025-11-18', 1, 1, 'Local', 'FAQ', 1100::numeric, 1600::numeric, 1350::numeric),
      (3, 'fixture-source-c', 'observation-c', date '2025-11-19', 1, 2, 'Hybrid', 'FAQ', 900::numeric, 1400::numeric, 1150::numeric),
      (4, 'fixture-source-d', 'observation-d', date '2025-11-19', 2, 1, 'Local', 'Grade A', 1200::numeric, 1800::numeric, 1500::numeric),
      (5, 'fixture-source-e', 'observation-e', date '2025-11-20', 2, 2, 'Hybrid', null::text, 1300::numeric, 1900::numeric, 1600::numeric)
    ) as seed(identity_number, record_key, observation_key, reporting_date,
      commodity_index, location_index, variety, grade, minimum_price, maximum_price, modal_price)
    join market_idempotency_optimized.commodities as commodity
      on commodity.dimension_index = seed.commodity_index
    join market_idempotency_optimized.locations as location
      on location.dimension_index = seed.location_index;

    insert into market_idempotency_optimized.pass_inputs(pass_number, ordinal, source_record_key)
    values
      (1, 1, 'fixture-source-a'),
      (1, 2, 'fixture-source-b'),
      (1, 3, 'fixture-source-c'),
      (1, 4, 'fixture-source-d'),
      (2, 1, 'fixture-source-d'),
      (2, 2, 'fixture-source-b'),
      (2, 3, 'fixture-source-a'),
      (2, 4, 'fixture-source-c'),
      (2, 5, 'fixture-source-a'),
      (2, 6, 'fixture-source-b'),
      (2, 7, 'fixture-source-d'),
      (3, 1, 'fixture-source-a'),
      (3, 2, 'fixture-source-b'),
      (3, 3, 'fixture-source-c'),
      (3, 4, 'fixture-source-d'),
      (3, 5, 'fixture-source-e'),
      (4, 1, 'fixture-source-e'),
      (4, 2, 'fixture-source-c'),
      (4, 3, 'fixture-source-a'),
      (4, 4, 'fixture-source-d'),
      (4, 5, 'fixture-source-b'),
      (4, 6, 'fixture-source-b'),
      (4, 7, 'fixture-source-a'),
      (4, 8, 'fixture-source-e'),
      (4, 9, 'fixture-source-c');
  else
    insert into market_idempotency_optimized.records (
      identity_number, source, source_resource_id, source_record_id,
      source_record_key, observation_key, reporting_date,
      commodity_id, market_location_id, variety, grade,
      minimum_price, maximum_price, modal_price, original_unit, unit_verified
    )
    select generated.identity_number,
      'data.gov.in',
      v_resource_id,
      'optimized-record-' || generated.identity_number,
      'optimized-source-' || generated.identity_number,
      'optimized-observation-' || generated.group_number,
      v_start_date + (generated.group_number / 500),
      commodity.commodity_id,
      location.location_id,
      'Local',
      case when generated.identity_number % 3 = 0 then null else 'FAQ' end,
      1000 + generated.identity_number % 101,
      1500 + generated.identity_number % 101,
      1250 + generated.identity_number % 101,
      'quintal',
      true
    from (
      select identity_number,
        ((identity_number - 1) / 2)::integer as group_number,
        ((identity_number - 1) / 2) % 119 + 1 as commodity_index,
        ((identity_number - 1) / 2) % 154 + 1 as location_index
      from pg_catalog.generate_series(1, v_scale) as generated(identity_number)
    ) as generated
    join market_idempotency_optimized.commodities as commodity
      on commodity.dimension_index = generated.commodity_index
    join market_idempotency_optimized.locations as location
      on location.dimension_index = generated.location_index;
  end if;
end;
$record_setup$;

do $fixture_shape_assertions$
declare
  v_scale integer;
  v_records integer;
  v_inputs integer;
  v_duplicate_observations integer;
begin
  select fixture_scale into v_scale from market_idempotency_optimized.config;
  select count(*) into v_records from market_idempotency_optimized.records;
  select count(*) into v_inputs from market_idempotency_optimized.pass_inputs;

  if v_records <> v_scale
    or (v_scale = 5 and v_inputs <> 25)
    or (v_scale <> 5 and v_inputs <> 0) then
    raise exception 'Synthetic record or pass-input fixture shape is incorrect';
  end if;

  if v_scale = 5 then
    select count(*) - count(distinct observation_key)
    into v_duplicate_observations
    from market_idempotency_optimized.records;
    if v_duplicate_observations <> 1 then
      raise exception 'The small fixture must preserve one legitimate two-price observation variant';
    end if;
  end if;
end;
$fixture_shape_assertions$;

create function market_idempotency_optimized.start_pass(p_pass_number integer)
returns table (pass_number integer, run_id uuid, sync_key text, lease_generation bigint)
language plpgsql
set search_path = pg_catalog
as $function$
declare
  v_config market_idempotency_optimized.config%rowtype;
  v_sync_key text;
  v_owner uuid;
  v_run_id uuid;
  v_replay_id uuid;
  v_generation bigint;
  v_commodity_payload jsonb;
  v_location_payload jsonb;
  v_returned integer;
begin
  select * into v_config from market_idempotency_optimized.config;
  if not found then
    raise exception 'Optimized fixture configuration is missing';
  end if;
  if p_pass_number is null
    or p_pass_number not between 1 and 4
    or pg_catalog.current_database() <> v_config.expected_database
    or pg_catalog.current_database() <> format(
      'agrinode_market_write_treatment_%s_r%s',
      v_config.fixture_scale,
      v_config.replication
    )
    or pg_catalog.current_setting('port')::integer <> v_config.expected_port
    or v_config.expected_port <> 55443
    or pg_catalog.current_setting('server_version_num') <> '170012'
    or pg_catalog.inet_server_addr() <> '127.0.0.1'::inet
    or replace(pg_catalog.current_setting('data_directory'), chr(92), '/')
      <> replace(v_config.expected_data_dir, chr(92), '/') then
    raise exception 'Pass start requires a valid pass number and exact isolated target identity';
  end if;
  if exists (
    select 1 from market_idempotency_optimized.pass_results
    where pass_results.pass_number = p_pass_number
  ) or exists (
    select 1 from market_idempotency_optimized.pass_sessions
    where pass_sessions.pass_number = p_pass_number
  ) then
    raise exception 'Pass setup cannot be repeated or resumed; use a fresh isolated fixture';
  end if;
  if p_pass_number > 1 and not exists (
    select 1 from market_idempotency_optimized.pass_results
    where pass_results.pass_number = p_pass_number - 1
  ) then
    raise exception 'Passes must start in order with distinct run and replay identities';
  end if;

  v_owner := ('85000000-0000-4000-8000-' || pg_catalog.lpad(p_pass_number::text, 12, '0'))::uuid;
  v_run_id := ('84000000-0000-4000-8000-' || pg_catalog.lpad(p_pass_number::text, 12, '0'))::uuid;
  if v_config.fixture_scale = 5 then
    v_replay_id := ('83000000-0000-4000-8000-' || pg_catalog.lpad(p_pass_number::text, 12, '0'))::uuid;
    select initialized.sync_key into v_sync_key
    from public.market_initialize_historical_replay(
      v_replay_id, v_config.start_date, v_config.through_date
    ) as initialized;
    v_generation := public.market_claim_historical_replay_lease(v_sync_key, v_owner, 600);
  else
    v_sync_key := format(
      'test:phase-3oc-optimized:%s:%s:%s',
      v_config.fixture_scale,
      v_config.replication,
      p_pass_number
    );
    insert into public.market_sync_state(
      sync_key, scope, state_name, status, next_reporting_date, next_offset
    ) values (
      v_sync_key, 'state', 'Karnataka', 'idle', v_config.start_date, 0
    );
    v_generation := public.market_claim_sync_lease(
      v_sync_key, 'state', 'Karnataka', v_owner, 600
    );
  end if;
  if v_generation is null then
    raise exception 'Fixture could not acquire its new isolated synchronization lease';
  end if;

  insert into public.market_sync_runs(
    id, sync_key, scope, state_name, status,
    price_records_inserted, price_records_updated, price_records_unchanged
  ) values (v_run_id, v_sync_key, 'state', 'Karnataka', 'running', 0, 0, 0);

  if v_config.fixture_scale = 5 then
    if not public.market_begin_historical_replay_run(
      v_sync_key, v_owner, v_generation, v_run_id,
      v_config.start_date, v_config.through_date
    ) then
      raise exception 'Fixture replay run registration failed';
    end if;
  elsif not public.market_begin_sync_run(
    v_sync_key, v_owner, v_generation, v_run_id, v_config.through_date
  ) then
    raise exception 'Fixture synchronization run registration failed';
  end if;

  select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'canonical_name', commodity.canonical_name,
    'normalized_name', commodity.normalized_name,
    'last_seen_at', v_config.dimension_seen_at
  ) order by commodity.normalized_name)
  into v_commodity_payload
  from market_idempotency_optimized.commodities as commodity;
  select pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'location_key', location.location_key,
    'market_name', 'Optimized Market ' || location.dimension_index,
    'normalized_market_name', 'optimized market ' || location.dimension_index,
    'district', 'Optimized District ' || location.dimension_index,
    'normalized_district', 'optimized district ' || location.dimension_index,
    'state', 'Karnataka',
    'normalized_state', 'Karnataka',
    'market_code', 'OM' || location.dimension_index,
    'district_code', 'OD' || location.dimension_index,
    'state_code', 'KA',
    'latitude', 12.0 + location.dimension_index::numeric / 1000,
    'longitude', 76.0 + location.dimension_index::numeric / 1000,
    'source', 'data.gov.in',
    'last_seen_at', v_config.dimension_seen_at
  ) order by location.location_key)
  into v_location_payload
  from market_idempotency_optimized.locations as location;
  select count(*) into v_returned
  from public.market_upsert_commodities_v2(v_commodity_payload);
  if v_returned <> pg_catalog.jsonb_array_length(v_commodity_payload) then
    raise exception 'Unchanged commodity upsert did not resolve every ID';
  end if;
  select count(*) into v_returned
  from public.market_upsert_locations_v2(v_location_payload);
  if v_returned <> pg_catalog.jsonb_array_length(v_location_payload) then
    raise exception 'Unchanged location upsert did not resolve every ID';
  end if;
  if exists (
    select 1
    from market_idempotency_optimized.commodities as expected
    left join public.market_commodities as stored
      on stored.normalized_name = expected.normalized_name
    where stored.id is distinct from expected.commodity_id
      or stored.last_seen_at is distinct from v_config.dimension_seen_at
  ) or exists (
    select 1
    from market_idempotency_optimized.locations as expected
    left join public.market_locations as stored
      on stored.location_key = expected.location_key
    where stored.id is distinct from expected.location_id
      or stored.last_seen_at is distinct from v_config.dimension_seen_at
  ) then
    raise exception 'Unchanged dimension upsert changed identity or material-seen metadata';
  end if;

  insert into market_idempotency_optimized.pass_sessions(
    pass_number, run_id, sync_key, lease_owner, lease_generation
  ) values (p_pass_number, v_run_id, v_sync_key, v_owner, v_generation);
  return query select p_pass_number, v_run_id, v_sync_key, v_generation;
end;
$function$;

create function market_idempotency_optimized.run_pass_date(
  p_pass_number integer,
  p_reporting_date date
)
returns table (
  pass_number integer,
  reporting_date date,
  raw_inputs integer,
  processed_candidates integer,
  inserted integer,
  updated integer,
  unchanged integer,
  within_pass_duplicates integer
)
language plpgsql
set search_path = pg_catalog
as $function$
declare
  v_config market_idempotency_optimized.config%rowtype;
  v_session market_idempotency_optimized.pass_sessions%rowtype;
  v_raw_count integer;
  v_candidate_count integer;
  v_records jsonb;
  v_result record;
  v_state public.market_sync_state%rowtype;
begin
  select * into v_config from market_idempotency_optimized.config;
  if not found then
    raise exception 'Optimized fixture configuration is missing';
  end if;
  select * into v_session
  from market_idempotency_optimized.pass_sessions as session
  where session.pass_number = p_pass_number;
  if not found
    or p_pass_number is null
    or p_reporting_date is null
    or pg_catalog.current_database() <> v_config.expected_database
    or pg_catalog.current_database() <> format(
      'agrinode_market_write_treatment_%s_r%s',
      v_config.fixture_scale,
      v_config.replication
    )
    or pg_catalog.current_setting('port')::integer <> v_config.expected_port
    or v_config.expected_port <> 55443
    or pg_catalog.current_setting('server_version_num') <> '170012'
    or pg_catalog.inet_server_addr() <> '127.0.0.1'::inet
    or replace(pg_catalog.current_setting('data_directory'), chr(92), '/')
      <> replace(v_config.expected_data_dir, chr(92), '/')
    or p_reporting_date not between v_config.start_date and v_config.through_date
    or exists (
      select 1
      from market_idempotency_optimized.pass_pages as page
      where page.pass_number = p_pass_number
        and page.reporting_date = p_reporting_date
    ) then
    raise exception 'Page execution has an invalid target, pass, date, or reused page identity';
  end if;

  select * into v_state
  from public.market_sync_state as state
  where state.sync_key = v_session.sync_key;
  if not found
    or v_state.next_reporting_date is distinct from p_reporting_date
    or v_state.next_offset <> 0
    or not public.market_renew_sync_lease(
      v_session.sync_key, v_session.lease_owner, v_session.lease_generation, 600
    ) then
    raise exception 'Page cursor or lease changed; refusing to resume or skip fixture input';
  end if;

  if v_config.fixture_scale = 5 then
    select count(*), count(distinct record.source_record_key)
    into v_raw_count, v_candidate_count
    from market_idempotency_optimized.pass_inputs as input
    join market_idempotency_optimized.records as record
      on record.source_record_key = input.source_record_key
    where input.pass_number = p_pass_number
      and record.reporting_date = p_reporting_date;

    select coalesce(pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'commodity_id', record.commodity_id,
        'market_location_id', record.market_location_id,
        'variety', record.variety,
        'grade', record.grade,
        'reporting_date', record.reporting_date,
        'minimum_price', record.minimum_price,
        'maximum_price', record.maximum_price,
        'modal_price', record.modal_price,
        'original_unit', record.original_unit,
        'unit_verified', record.unit_verified,
        'source', record.source,
        'source_resource_id', record.source_resource_id,
        'source_record_id', record.source_record_id,
        'observation_key', record.observation_key,
        'source_record_key', record.source_record_key
      ) order by record.source_record_key
    ), '[]'::jsonb)
    into v_records
    from (
      select distinct on (record.source_record_key) record.*
      from market_idempotency_optimized.pass_inputs as input
      join market_idempotency_optimized.records as record
        on record.source_record_key = input.source_record_key
      where input.pass_number = p_pass_number
        and record.reporting_date = p_reporting_date
      order by record.source_record_key, input.ordinal desc
    ) as record;
  else
    select count(*), count(*)
    into v_raw_count, v_candidate_count
    from market_idempotency_optimized.records as record
    where record.reporting_date = p_reporting_date;
    select coalesce(pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'commodity_id', record.commodity_id,
        'market_location_id', record.market_location_id,
        'variety', record.variety,
        'grade', record.grade,
        'reporting_date', record.reporting_date,
        'minimum_price', record.minimum_price,
        'maximum_price', record.maximum_price,
        'modal_price', record.modal_price,
        'original_unit', record.original_unit,
        'unit_verified', record.unit_verified,
        'source', record.source,
        'source_resource_id', record.source_resource_id,
        'source_record_id', record.source_record_id,
        'observation_key', record.observation_key,
        'source_record_key', record.source_record_key
      ) order by record.source_record_key
    ), '[]'::jsonb)
    into v_records
    from market_idempotency_optimized.records as record
    where record.reporting_date = p_reporting_date;
  end if;

  select result.processed_candidates,
         result.price_records_inserted,
         result.price_records_updated,
         result.price_records_unchanged
  into v_result
  from public.market_commit_sync_page_v2(
    v_session.sync_key,
    v_session.lease_owner,
    v_session.lease_generation,
    v_session.run_id,
    p_reporting_date,
    0,
    v_raw_count,
    v_raw_count,
    0,
    v_raw_count - v_candidate_count,
    v_records,
    p_reporting_date + 1,
    0
  ) as result;

  if v_result.processed_candidates <> v_candidate_count then
    raise exception 'Page candidate count differs from unique fixture source identities';
  end if;

  insert into market_idempotency_optimized.pass_pages(
    pass_number, reporting_date, raw_inputs, processed_candidates,
    inserted, updated, unchanged, within_pass_duplicates
  ) values (
    p_pass_number, p_reporting_date, v_raw_count,
    v_result.processed_candidates, v_result.price_records_inserted,
    v_result.price_records_updated, v_result.price_records_unchanged,
    v_raw_count - v_candidate_count
  );
  return query select p_pass_number, p_reporting_date, v_raw_count,
    v_result.processed_candidates, v_result.price_records_inserted,
    v_result.price_records_updated, v_result.price_records_unchanged,
    v_raw_count - v_candidate_count;
end;
$function$;

create function market_idempotency_optimized.finish_pass(p_pass_number integer)
returns table (
  pass_number integer,
  raw_inputs integer,
  processed_candidates integer,
  inserted integer,
  updated integer,
  unchanged integer,
  within_pass_duplicates integer,
  stored_unique_identities integer
)
language plpgsql
set search_path = pg_catalog
as $function$
declare
  v_config market_idempotency_optimized.config%rowtype;
  v_session market_idempotency_optimized.pass_sessions%rowtype;
  v_run public.market_sync_runs%rowtype;
  v_expected_raw integer;
  v_expected_candidates integer;
  v_expected_inserts integer;
  v_expected_updated integer := 0;
  v_expected_unchanged integer;
  v_expected_duplicates integer;
  v_stored_count integer;
  v_page_count integer;
begin
  select * into v_config from market_idempotency_optimized.config;
  if not found then
    raise exception 'Optimized fixture configuration is missing';
  end if;
  select * into v_session
  from market_idempotency_optimized.pass_sessions as session
  where session.pass_number = p_pass_number;
  if not found
    or p_pass_number is null
    or pg_catalog.current_database() <> v_config.expected_database
    or pg_catalog.current_database() <> format(
      'agrinode_market_write_treatment_%s_r%s',
      v_config.fixture_scale,
      v_config.replication
    )
    or pg_catalog.current_setting('port')::integer <> v_config.expected_port
    or v_config.expected_port <> 55443
    or pg_catalog.current_setting('server_version_num') <> '170012'
    or pg_catalog.inet_server_addr() <> '127.0.0.1'::inet
    or replace(pg_catalog.current_setting('data_directory'), chr(92), '/')
      <> replace(v_config.expected_data_dir, chr(92), '/')
    or exists (
      select 1 from market_idempotency_optimized.pass_results as result
      where result.pass_number = p_pass_number
    ) then
    raise exception 'Pass finalization has an invalid target, missing pass, or reused result identity';
  end if;

  select count(*) into v_page_count
  from market_idempotency_optimized.pass_pages as page
  where page.pass_number = p_pass_number;
  if v_page_count <> v_config.through_date - v_config.start_date + 1
    or exists (
      select 1
      from pg_catalog.generate_series(
        v_config.start_date,
        v_config.through_date,
        interval '1 day'
      ) as expected(reporting_date)
      where not exists (
        select 1
        from market_idempotency_optimized.pass_pages as page
        where page.pass_number = p_pass_number
          and page.reporting_date = expected.reporting_date::date
      )
    ) then
    raise exception 'Pass cannot finish until every reporting-date page commits exactly once';
  end if;

  if not public.market_release_sync_lease(
    v_session.sync_key, v_session.lease_owner, v_session.lease_generation,
    v_session.run_id, 'succeeded', null, null, null
  ) then
    raise exception 'Fixture could not release its successful fenced run';
  end if;
  select * into v_run
  from public.market_sync_runs as run
  where run.id = v_session.run_id and run.status = 'succeeded';
  if not found then
    raise exception 'Fixture run was not committed as succeeded';
  end if;

  if v_config.fixture_scale = 5 then
    if p_pass_number = 1 then
      v_expected_raw := 4; v_expected_candidates := 4; v_expected_inserts := 4;
      v_expected_unchanged := 0; v_expected_duplicates := 0;
    elsif p_pass_number = 2 then
      v_expected_raw := 7; v_expected_candidates := 4; v_expected_inserts := 0;
      v_expected_unchanged := 4; v_expected_duplicates := 3;
    elsif p_pass_number = 3 then
      v_expected_raw := 5; v_expected_candidates := 5; v_expected_inserts := 1;
      v_expected_unchanged := 4; v_expected_duplicates := 0;
    else
      v_expected_raw := 9; v_expected_candidates := 5; v_expected_inserts := 0;
      v_expected_unchanged := 5; v_expected_duplicates := 4;
    end if;
  else
    v_expected_raw := v_config.fixture_scale;
    v_expected_candidates := v_config.fixture_scale;
    v_expected_inserts := case when p_pass_number = 1 then v_config.fixture_scale else 0 end;
    v_expected_unchanged := case when p_pass_number = 1 then 0 else v_config.fixture_scale end;
    v_expected_duplicates := 0;
  end if;

  if v_run.records_received <> v_expected_raw
    or v_run.records_upserted <> v_expected_candidates
    or v_run.price_records_inserted <> v_expected_inserts
    or v_run.price_records_updated <> v_expected_updated
    or v_run.price_records_unchanged <> v_expected_unchanged
    or v_run.records_deduplicated <> v_expected_duplicates then
    raise exception 'Pass counters differ from the fixed optimized fixture expectations';
  end if;

  select count(*) into v_stored_count
  from public.market_price_records as price
  where price.source = 'data.gov.in'
    and price.source_resource_id = v_config.source_resource_id;
  if v_stored_count <> case
    when v_config.fixture_scale <> 5 then v_config.fixture_scale
    when p_pass_number = 1 then 4
    else 5
  end then
    raise exception 'Stored unique price identity count differs from the fixture expectations';
  end if;
  if exists (
    select 1
    from public.market_price_records as price
    where price.source = 'data.gov.in'
      and price.source_resource_id = v_config.source_resource_id
    group by price.source, price.source_resource_id, price.source_record_key
    having count(*) <> 1
  ) then
    raise exception 'Duplicate stored source identities were found';
  end if;
  if v_config.fixture_scale = 5 and (
    v_stored_count <> 5
    or (select count(distinct price.observation_key)
        from public.market_price_records as price
        where price.source = 'data.gov.in'
          and price.source_resource_id = v_config.source_resource_id) <> 4
  ) then
    raise exception 'The two legitimate source identities sharing one observation key were not both preserved';
  end if;

  if not exists (
    select 1
    from public.market_sync_state as state
    where state.sync_key = v_session.sync_key
      and state.latest_covered_reporting_date = v_config.through_date
      and state.latest_reporting_date = case
        when v_config.fixture_scale = 5 and p_pass_number < 3 then date '2025-11-19'
        else v_config.through_date
      end
  ) or v_run.coverage_from_reporting_date is distinct from v_config.start_date
    or v_run.coverage_through_reporting_date is distinct from v_config.through_date then
    raise exception 'Price availability and checked-date coverage were not tracked separately';
  end if;

  insert into market_idempotency_optimized.pass_results(
    pass_number, run_id, sync_key, raw_inputs, processed_candidates,
    inserted, updated, unchanged, within_pass_duplicates, stored_unique_identities
  ) values (
    p_pass_number, v_session.run_id, v_session.sync_key, v_expected_raw,
    v_expected_candidates, v_expected_inserts, v_expected_updated,
    v_expected_unchanged, v_expected_duplicates, v_stored_count
  );

  insert into market_idempotency_optimized.price_snapshots(
    pass_number, source_record_key, row_id, first_retrieved_at,
    last_retrieved_at, last_sync_run_id, business_values
  )
  select p_pass_number, price.source_record_key, price.id,
    price.first_retrieved_at, price.last_retrieved_at, price.last_sync_run_id,
    pg_catalog.jsonb_build_object(
      'commodity_id', price.commodity_id,
      'market_location_id', price.market_location_id,
      'variety', price.variety,
      'grade', price.grade,
      'reporting_date', price.reporting_date,
      'minimum_price', price.minimum_price,
      'maximum_price', price.maximum_price,
      'modal_price', price.modal_price,
      'original_unit', price.original_unit,
      'unit_verified', price.unit_verified,
      'source', price.source,
      'source_resource_id', price.source_resource_id,
      'source_record_id', price.source_record_id,
      'observation_key', price.observation_key,
      'source_record_key', price.source_record_key
    )
  from public.market_price_records as price
  where price.source = 'data.gov.in'
    and price.source_resource_id = v_config.source_resource_id;

  if p_pass_number > 1 and exists (
    select 1
    from market_idempotency_optimized.price_snapshots as earlier
    join market_idempotency_optimized.price_snapshots as later
      on later.pass_number = p_pass_number
     and later.source_record_key = earlier.source_record_key
    where earlier.pass_number = p_pass_number - 1
      and (
        earlier.row_id is distinct from later.row_id
        or earlier.first_retrieved_at is distinct from later.first_retrieved_at
        or earlier.last_retrieved_at is distinct from later.last_retrieved_at
        or earlier.last_sync_run_id is distinct from later.last_sync_run_id
        or earlier.business_values is distinct from later.business_values
      )
  ) then
    raise exception 'An unchanged existing identity changed its ID, timestamps, run metadata, or business values';
  end if;

  pass_number := p_pass_number;
  raw_inputs := v_expected_raw;
  processed_candidates := v_expected_candidates;
  inserted := v_expected_inserts;
  updated := v_expected_updated;
  unchanged := v_expected_unchanged;
  within_pass_duplicates := v_expected_duplicates;
  stored_unique_identities := v_stored_count;
  return next;
end;
$function$;

revoke all on function market_idempotency_optimized.start_pass(integer) from public;
revoke all on function market_idempotency_optimized.run_pass_date(integer, date) from public;
revoke all on function market_idempotency_optimized.finish_pass(integer) from public;

commit;
