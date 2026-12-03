\set ON_ERROR_STOP on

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
      'agrinode_market_write_reference_%s_r%s',
      v_scale,
      v_replication
    )
    or pg_catalog.current_database() <> v_expected_database
    or pg_catalog.current_setting('port')::integer <> v_expected_port
    or v_expected_port <> 55442
    or pg_catalog.current_setting('server_version_num') <> '170012'
    or pg_catalog.inet_server_addr() <> '127.0.0.1'::inet
    or v_actual_data_dir <> v_expected_data_dir then
    raise exception 'Reference fixture requires its exact approved database, port, PostgreSQL build, and data directory';
  end if;
end;
$target_guard$;

do $schema_preflight$
begin
  if pg_catalog.to_regprocedure(
    'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
  ) is null
    or pg_catalog.pg_get_function_result(pg_catalog.to_regprocedure(
      'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
    )::oid) <> 'integer'
    or pg_catalog.to_regprocedure(
      'public.market_commit_sync_page_v2(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
    ) is not null then
    raise exception 'Reference target must have migrations 002 and 003 only, with the legacy integer page RPC';
  end if;

  if pg_catalog.to_regnamespace('market_idempotency_reference') is not null
    or exists (select 1 from public.market_commodities)
    or exists (select 1 from public.market_locations)
    or exists (select 1 from public.market_price_records)
    or exists (select 1 from public.market_sync_runs)
    or exists (select 1 from public.market_sync_state)
    or exists (select 1 from public.market_sync_replay_windows) then
    raise exception 'Reference fixture requires a fresh migration-only database with empty market tables';
  end if;
end;
$schema_preflight$;

create schema market_idempotency_reference;

create table market_idempotency_reference.config (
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

create table market_idempotency_reference.commodities (
  dimension_index integer primary key,
  canonical_name text not null,
  normalized_name text not null unique,
  commodity_id uuid not null unique
);

create table market_idempotency_reference.locations (
  dimension_index integer primary key,
  location_key text not null unique,
  location_id uuid not null unique
);

create table market_idempotency_reference.records (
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

create table market_idempotency_reference.pass_inputs (
  pass_number integer not null check (pass_number between 1 and 4),
  ordinal integer not null check (ordinal > 0),
  source_record_key text not null,
  primary key (pass_number, ordinal)
);

create table market_idempotency_reference.pass_sessions (
  pass_number integer primary key check (pass_number between 1 and 4),
  run_id uuid not null unique,
  sync_key text not null unique,
  lease_owner uuid not null,
  lease_generation bigint not null
);

create table market_idempotency_reference.pass_pages (
  pass_number integer not null references market_idempotency_reference.pass_sessions(pass_number),
  reporting_date date not null,
  raw_inputs integer not null,
  processed_candidates integer not null,
  within_pass_duplicates integer not null,
  primary key (pass_number, reporting_date)
);

create table market_idempotency_reference.pass_results (
  pass_number integer primary key check (pass_number between 1 and 4),
  run_id uuid not null unique,
  sync_key text not null unique,
  raw_inputs integer not null,
  processed_candidates integer not null,
  within_pass_duplicates integer not null,
  stored_unique_identities integer not null
);

create table market_idempotency_reference.price_snapshots (
  pass_number integer not null references market_idempotency_reference.pass_results(pass_number),
  source_record_key text not null,
  row_id uuid not null,
  first_retrieved_at timestamptz not null,
  business_values jsonb not null,
  primary key (pass_number, source_record_key)
);

insert into market_idempotency_reference.config (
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

do $dimension_seed$
declare
  v_scale integer;
  v_commodity_count integer;
  v_location_count integer;
  v_seen_at timestamptz;
begin
  select fixture_scale, dimension_seen_at
  into v_scale, v_seen_at
  from market_idempotency_reference.config;

  v_commodity_count := case when v_scale = 5 then 2 else 119 end;
  v_location_count := case when v_scale = 5 then 2 else 154 end;

  insert into public.market_commodities (
    canonical_name, normalized_name, last_seen_at
  )
  select
    'Optimized Commodity ' || generated.index_value,
    'optimized commodity ' || generated.index_value,
    v_seen_at
  from pg_catalog.generate_series(1, v_commodity_count) as generated(index_value);

  insert into market_idempotency_reference.commodities (
    dimension_index, canonical_name, normalized_name, commodity_id
  )
  select
    generated.index_value,
    commodity.canonical_name,
    commodity.normalized_name,
    commodity.id
  from pg_catalog.generate_series(1, v_commodity_count) as generated(index_value)
  join public.market_commodities as commodity
    on commodity.normalized_name = 'optimized commodity ' || generated.index_value;

  insert into public.market_locations (
    location_key, market_name, normalized_market_name, district,
    normalized_district, state, normalized_state, market_code,
    district_code, state_code, latitude, longitude, source, last_seen_at
  )
  select
    'optimized-location-' || generated.index_value,
    'Optimized Market ' || generated.index_value,
    'optimized market ' || generated.index_value,
    'Optimized District ' || generated.index_value,
    'optimized district ' || generated.index_value,
    'Karnataka',
    'Karnataka',
    'OM' || generated.index_value,
    'OD' || generated.index_value,
    'KA',
    12.0 + generated.index_value::numeric / 1000,
    76.0 + generated.index_value::numeric / 1000,
    'data.gov.in',
    v_seen_at
  from pg_catalog.generate_series(1, v_location_count) as generated(index_value);

  insert into market_idempotency_reference.locations (
    dimension_index, location_key, location_id
  )
  select
    generated.index_value,
    location.location_key,
    location.id
  from pg_catalog.generate_series(1, v_location_count) as generated(index_value)
  join public.market_locations as location
    on location.location_key = 'optimized-location-' || generated.index_value;
end;
$dimension_seed$;

do $record_seed$
declare
  v_scale integer;
  v_resource_id text;
  v_start_date date;
begin
  select fixture_scale, source_resource_id, start_date
  into v_scale, v_resource_id, v_start_date
  from market_idempotency_reference.config;

  if v_scale = 5 then
    insert into market_idempotency_reference.records (
      identity_number, source, source_resource_id, source_record_id,
      source_record_key, observation_key, reporting_date,
      commodity_id, market_location_id, variety, grade,
      minimum_price, maximum_price, modal_price, original_unit, unit_verified
    )
    select seed.identity_number,
      'data.gov.in',
      v_resource_id,
      'optimized-record-' || seed.identity_number,
      seed.record_key,
      seed.observation_key,
      seed.reporting_date,
      commodity.commodity_id,
      location.location_id,
      seed.variety,
      seed.grade,
      seed.minimum_price,
      seed.maximum_price,
      seed.modal_price,
      'quintal',
      true
    from (values
      (1, 'fixture-source-a', 'observation-variant-a', date '2025-11-18', 1, 1, 'Local', 'FAQ', 1000::numeric, 1500::numeric, 1250::numeric),
      (2, 'fixture-source-b', 'observation-variant-a', date '2025-11-18', 1, 1, 'Local', 'FAQ', 1100::numeric, 1600::numeric, 1350::numeric),
      (3, 'fixture-source-c', 'observation-c', date '2025-11-19', 1, 2, 'Hybrid', 'FAQ', 900::numeric, 1400::numeric, 1150::numeric),
      (4, 'fixture-source-d', 'observation-d', date '2025-11-19', 2, 1, 'Local', 'Grade A', 1200::numeric, 1800::numeric, 1500::numeric),
      (5, 'fixture-source-e', 'observation-e', date '2025-11-20', 2, 2, 'Hybrid', null::text, 1300::numeric, 1900::numeric, 1600::numeric)
    ) as seed(identity_number, record_key, observation_key, reporting_date,
      commodity_index, location_index, variety, grade,
      minimum_price, maximum_price, modal_price)
    join market_idempotency_reference.commodities as commodity
      on commodity.dimension_index = seed.commodity_index
    join market_idempotency_reference.locations as location
      on location.dimension_index = seed.location_index;

    insert into market_idempotency_reference.pass_inputs(pass_number, ordinal, source_record_key)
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
    insert into market_idempotency_reference.records (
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
    join market_idempotency_reference.commodities as commodity
      on commodity.dimension_index = generated.commodity_index
    join market_idempotency_reference.locations as location
      on location.dimension_index = generated.location_index;
  end if;
end;
$record_seed$;

create function market_idempotency_reference.start_pass(p_pass_number integer)
returns table (pass_number integer, run_id uuid, sync_key text, lease_generation bigint)
language plpgsql
set search_path = pg_catalog
as $function$
declare
  v_config market_idempotency_reference.config%rowtype;
  v_sync_key text;
  v_owner uuid;
  v_run_id uuid;
  v_generation bigint;
begin
  select config_row.* into v_config
  from market_idempotency_reference.config as config_row;

  if not found
    or p_pass_number is null
    or p_pass_number not between 1 and 4
    or pg_catalog.current_database() <> v_config.expected_database
    or pg_catalog.current_setting('port')::integer <> v_config.expected_port
    or replace(pg_catalog.current_setting('data_directory'), chr(92), '/')
      <> replace(v_config.expected_data_dir, chr(92), '/') then
    raise exception 'Reference pass start requires the exact configured target and valid pass number';
  end if;
  if exists (
    select 1
    from market_idempotency_reference.pass_sessions as session_row
    where session_row.pass_number = p_pass_number
  ) or (p_pass_number > 1 and not exists (
    select 1
    from market_idempotency_reference.pass_results as prior_result
    where prior_result.pass_number = p_pass_number - 1
  )) then
    raise exception 'Reference pass cannot be repeated or started out of order';
  end if;

  v_owner := ('85000000-0000-4000-8000-' || pg_catalog.lpad(p_pass_number::text, 12, '0'))::uuid;
  v_run_id := ('84000000-0000-4000-8000-' || pg_catalog.lpad(p_pass_number::text, 12, '0'))::uuid;
  v_sync_key := format(
    'test:phase-3oc-reference:%s:%s:%s',
    v_config.fixture_scale,
    v_config.replication,
    p_pass_number
  );

  insert into public.market_commodities as stored (
    canonical_name, normalized_name, last_seen_at
  )
  select commodity.canonical_name, commodity.normalized_name, v_config.dimension_seen_at
  from market_idempotency_reference.commodities as commodity
  order by commodity.normalized_name
  on conflict on constraint market_commodities_normalized_name_key
  do update set
    canonical_name = excluded.canonical_name,
    last_seen_at = excluded.last_seen_at;

  insert into public.market_locations as stored (
    location_key, market_name, normalized_market_name, district,
    normalized_district, state, normalized_state, market_code,
    district_code, state_code, latitude, longitude, source, last_seen_at
  )
  select
    expected.location_key,
    'Optimized Market ' || expected.dimension_index,
    'optimized market ' || expected.dimension_index,
    'Optimized District ' || expected.dimension_index,
    'optimized district ' || expected.dimension_index,
    'Karnataka',
    'Karnataka',
    'OM' || expected.dimension_index,
    'OD' || expected.dimension_index,
    'KA',
    12.0 + expected.dimension_index::numeric / 1000,
    76.0 + expected.dimension_index::numeric / 1000,
    'data.gov.in',
    v_config.dimension_seen_at
  from market_idempotency_reference.locations as expected
  order by expected.location_key
  on conflict on constraint market_locations_location_key_key
  do update set
    market_name = excluded.market_name,
    normalized_market_name = excluded.normalized_market_name,
    district = excluded.district,
    normalized_district = excluded.normalized_district,
    state = excluded.state,
    normalized_state = excluded.normalized_state,
    market_code = excluded.market_code,
    district_code = excluded.district_code,
    state_code = excluded.state_code,
    latitude = excluded.latitude,
    longitude = excluded.longitude,
    source = excluded.source,
    last_seen_at = excluded.last_seen_at;

  insert into public.market_sync_state(
    sync_key, scope, state_name, status, next_reporting_date, next_offset
  ) values (v_sync_key, 'state', 'Karnataka', 'idle', v_config.start_date, 0);

  v_generation := public.market_claim_sync_lease(
    v_sync_key, 'state', 'Karnataka', v_owner, 600
  );
  if v_generation is null then
    raise exception 'Reference fixture could not claim its new synchronization lease';
  end if;

  insert into public.market_sync_runs(
    id, sync_key, scope, state_name, status
  ) values (v_run_id, v_sync_key, 'state', 'Karnataka', 'running');

  if not public.market_begin_sync_run(
    v_sync_key, v_owner, v_generation, v_run_id, v_config.through_date
  ) then
    raise exception 'Reference fixture run registration failed';
  end if;

  insert into market_idempotency_reference.pass_sessions(
    pass_number, run_id, sync_key, lease_owner, lease_generation
  ) values (p_pass_number, v_run_id, v_sync_key, v_owner, v_generation);

  return query
  select p_pass_number, v_run_id, v_sync_key, v_generation;
end;
$function$;

create function market_idempotency_reference.run_pass_date(
  p_pass_number integer,
  p_reporting_date date
)
returns table (
  pass_number integer,
  reporting_date date,
  raw_inputs integer,
  processed_candidates integer,
  within_pass_duplicates integer
)
language plpgsql
set search_path = pg_catalog
as $function$
declare
  v_config market_idempotency_reference.config%rowtype;
  v_session market_idempotency_reference.pass_sessions%rowtype;
  v_state public.market_sync_state%rowtype;
  v_raw integer;
  v_candidates integer;
  v_records jsonb;
  v_processed integer;
begin
  select config_row.* into v_config
  from market_idempotency_reference.config as config_row;
  select session_row.* into v_session
  from market_idempotency_reference.pass_sessions as session_row
  where session_row.pass_number = p_pass_number;
  if not found
    or p_reporting_date is null
    or p_reporting_date < v_config.start_date
    or p_reporting_date > v_config.through_date
    or pg_catalog.current_database() <> v_config.expected_database
    or pg_catalog.current_setting('port')::integer <> v_config.expected_port
    or replace(pg_catalog.current_setting('data_directory'), chr(92), '/')
      <> replace(v_config.expected_data_dir, chr(92), '/')
    or exists (
      select 1
      from market_idempotency_reference.pass_pages as existing_page
      where existing_page.pass_number = p_pass_number
        and existing_page.reporting_date = p_reporting_date
    ) then
    raise exception 'Reference page has an invalid target, pass, date, or reused identity';
  end if;

  select state_row.* into v_state
  from public.market_sync_state as state_row
  where state_row.sync_key = v_session.sync_key;
  if not found
    or v_state.next_reporting_date is distinct from p_reporting_date
    or v_state.next_offset <> 0
    or not public.market_renew_sync_lease(
      v_session.sync_key, v_session.lease_owner, v_session.lease_generation, 600
    ) then
    raise exception 'Reference cursor or lease changed; refusing to skip or replay fixture input';
  end if;

  if v_config.fixture_scale = 5 then
    select count(*)::integer, count(distinct record_row.source_record_key)::integer
    into v_raw, v_candidates
    from market_idempotency_reference.pass_inputs as input_row
    join market_idempotency_reference.records as record_row
      on record_row.source_record_key = input_row.source_record_key
    where input_row.pass_number = p_pass_number
      and record_row.reporting_date = p_reporting_date;

    select coalesce(pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'commodity_id', selected.commodity_id,
        'market_location_id', selected.market_location_id,
        'variety', selected.variety,
        'grade', selected.grade,
        'reporting_date', selected.reporting_date,
        'minimum_price', selected.minimum_price,
        'maximum_price', selected.maximum_price,
        'modal_price', selected.modal_price,
        'original_unit', selected.original_unit,
        'unit_verified', selected.unit_verified,
        'source', selected.source,
        'source_resource_id', selected.source_resource_id,
        'source_record_id', selected.source_record_id,
        'observation_key', selected.observation_key,
        'source_record_key', selected.source_record_key
      ) order by selected.source_record_key
    ), '[]'::jsonb)
    into v_records
    from (
      select distinct on (record_row.source_record_key) record_row.*
      from market_idempotency_reference.pass_inputs as input_row
      join market_idempotency_reference.records as record_row
        on record_row.source_record_key = input_row.source_record_key
      where input_row.pass_number = p_pass_number
        and record_row.reporting_date = p_reporting_date
      order by record_row.source_record_key, input_row.ordinal desc
    ) as selected;
  else
    select count(*)::integer, count(*)::integer
    into v_raw, v_candidates
    from market_idempotency_reference.records as record_row
    where record_row.reporting_date = p_reporting_date;

    select coalesce(pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'commodity_id', record_row.commodity_id,
        'market_location_id', record_row.market_location_id,
        'variety', record_row.variety,
        'grade', record_row.grade,
        'reporting_date', record_row.reporting_date,
        'minimum_price', record_row.minimum_price,
        'maximum_price', record_row.maximum_price,
        'modal_price', record_row.modal_price,
        'original_unit', record_row.original_unit,
        'unit_verified', record_row.unit_verified,
        'source', record_row.source,
        'source_resource_id', record_row.source_resource_id,
        'source_record_id', record_row.source_record_id,
        'observation_key', record_row.observation_key,
        'source_record_key', record_row.source_record_key
      ) order by record_row.source_record_key
    ), '[]'::jsonb)
    into v_records
    from market_idempotency_reference.records as record_row
    where record_row.reporting_date = p_reporting_date;
  end if;

  v_processed := public.market_commit_sync_page(
    v_session.sync_key,
    v_session.lease_owner,
    v_session.lease_generation,
    v_session.run_id,
    p_reporting_date,
    0,
    v_raw,
    v_raw,
    0,
    v_raw - v_candidates,
    v_records,
    p_reporting_date + 1,
    0
  );
  if v_processed <> v_candidates then
    raise exception 'Legacy page RPC count differs from unique fixture candidates';
  end if;

  insert into market_idempotency_reference.pass_pages(
    pass_number, reporting_date, raw_inputs, processed_candidates, within_pass_duplicates
  ) values (
    p_pass_number, p_reporting_date, v_raw, v_processed, v_raw - v_candidates
  );

  return query
  select p_pass_number, p_reporting_date, v_raw, v_processed, v_raw - v_candidates;
end;
$function$;

create function market_idempotency_reference.finish_pass(p_pass_number integer)
returns table (
  pass_number integer,
  raw_inputs integer,
  processed_candidates integer,
  within_pass_duplicates integer,
  stored_unique_identities integer
)
language plpgsql
set search_path = pg_catalog
as $function$
declare
  v_config market_idempotency_reference.config%rowtype;
  v_session market_idempotency_reference.pass_sessions%rowtype;
  v_run public.market_sync_runs%rowtype;
  v_expected_raw integer;
  v_expected_candidates integer;
  v_expected_duplicates integer;
  v_stored integer;
begin
  select config_row.* into v_config
  from market_idempotency_reference.config as config_row;
  select session_row.* into v_session
  from market_idempotency_reference.pass_sessions as session_row
  where session_row.pass_number = p_pass_number;
  if not found
    or pg_catalog.current_database() <> v_config.expected_database
    or pg_catalog.current_setting('port')::integer <> v_config.expected_port
    or replace(pg_catalog.current_setting('data_directory'), chr(92), '/')
      <> replace(v_config.expected_data_dir, chr(92), '/')
    or exists (
      select 1
      from market_idempotency_reference.pass_results as prior_result
      where prior_result.pass_number = p_pass_number
    )
    or (select count(*) from market_idempotency_reference.pass_pages as page_row
        where page_row.pass_number = p_pass_number)
      <> v_config.through_date - v_config.start_date + 1 then
    raise exception 'Reference pass cannot finish with an invalid target or incomplete dates';
  end if;

  if not public.market_release_sync_lease(
    v_session.sync_key, v_session.lease_owner, v_session.lease_generation,
    v_session.run_id, 'succeeded', null, null, null
  ) then
    raise exception 'Reference fixture could not release its successful fenced run';
  end if;

  select run_row.* into v_run
  from public.market_sync_runs as run_row
  where run_row.id = v_session.run_id
    and run_row.status = 'succeeded';
  if not found then
    raise exception 'Reference run did not complete successfully';
  end if;

  if v_config.fixture_scale = 5 then
    if p_pass_number = 1 then
      v_expected_raw := 4; v_expected_candidates := 4; v_expected_duplicates := 0;
    elsif p_pass_number = 2 then
      v_expected_raw := 7; v_expected_candidates := 4; v_expected_duplicates := 3;
    elsif p_pass_number = 3 then
      v_expected_raw := 5; v_expected_candidates := 5; v_expected_duplicates := 0;
    else
      v_expected_raw := 9; v_expected_candidates := 5; v_expected_duplicates := 4;
    end if;
  else
    v_expected_raw := v_config.fixture_scale;
    v_expected_candidates := v_config.fixture_scale;
    v_expected_duplicates := 0;
  end if;

  if v_run.records_received <> v_expected_raw
    or v_run.records_upserted <> v_expected_candidates
    or v_run.records_deduplicated <> v_expected_duplicates then
    raise exception 'Legacy run counters differ from the deterministic reference workload';
  end if;

  select count(*)::integer into v_stored
  from public.market_price_records as price
  where price.source = 'data.gov.in'
    and price.source_resource_id = v_config.source_resource_id;
  if v_stored <> case
    when v_config.fixture_scale <> 5 then v_config.fixture_scale
    when p_pass_number = 1 then 4
    else 5
  end or exists (
    select 1
    from public.market_price_records as price
    where price.source = 'data.gov.in'
      and price.source_resource_id = v_config.source_resource_id
    group by price.source, price.source_resource_id, price.source_record_key
    having count(*) <> 1
  ) then
    raise exception 'Reference stored identities differ from the deterministic workload';
  end if;

  if v_config.fixture_scale = 5
    and (select count(distinct price.observation_key)
         from public.market_price_records as price
         where price.source_resource_id = v_config.source_resource_id) <> 4 then
    raise exception 'Reference fixture did not preserve the distinct price variants';
  end if;

  insert into market_idempotency_reference.pass_results(
    pass_number, run_id, sync_key, raw_inputs, processed_candidates,
    within_pass_duplicates, stored_unique_identities
  ) values (
    p_pass_number, v_session.run_id, v_session.sync_key,
    v_expected_raw, v_expected_candidates, v_expected_duplicates, v_stored
  );

  insert into market_idempotency_reference.price_snapshots(
    pass_number, source_record_key, row_id, first_retrieved_at, business_values
  )
  select
    p_pass_number,
    price.source_record_key,
    price.id,
    price.first_retrieved_at,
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
    from market_idempotency_reference.price_snapshots as earlier
    join market_idempotency_reference.price_snapshots as later
      on later.pass_number = p_pass_number
     and later.source_record_key = earlier.source_record_key
    where earlier.pass_number = p_pass_number - 1
      and (
        later.row_id is distinct from earlier.row_id
        or later.first_retrieved_at is distinct from earlier.first_retrieved_at
        or later.business_values is distinct from earlier.business_values
      )
  ) then
    raise exception 'Reference source identity, business values, ID, or first retrieval changed across passes';
  end if;

  return query
  select p_pass_number, v_expected_raw, v_expected_candidates,
    v_expected_duplicates, v_stored;
end;
$function$;

commit;
