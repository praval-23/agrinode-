-- DRAFT ONLY: review and approve before running against Supabase.
-- Adds market intelligence tables without altering commerce tables or records.
-- Market tables are accessible only to the backend service role.
-- Retention is manual-only; this migration does not schedule or run cleanup.

begin;

create table public.market_commodities (
  id uuid primary key default gen_random_uuid(),
  canonical_name text not null,
  normalized_name text not null unique,
  first_seen_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now()
);

create table public.market_commodity_aliases (
  id uuid primary key default gen_random_uuid(),
  commodity_id uuid not null references public.market_commodities(id) on delete restrict,
  alias text not null,
  normalized_alias text not null,
  is_verified boolean not null default false,
  source text not null default 'curated',
  created_at timestamptz not null default now(),
  unique (commodity_id, normalized_alias)
);

create table public.market_locations (
  id uuid primary key default gen_random_uuid(),
  location_key text not null unique,
  market_name text not null,
  normalized_market_name text not null,
  district text not null,
  normalized_district text not null,
  state text not null,
  normalized_state text not null,
  market_code text,
  district_code text,
  state_code text,
  latitude numeric(9, 6),
  longitude numeric(9, 6),
  source text not null default 'data.gov.in',
  first_seen_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  check (latitude is null or latitude between -90 and 90),
  check (longitude is null or longitude between -180 and 180)
);

create table public.market_sync_runs (
  id uuid primary key default gen_random_uuid(),
  parent_run_id uuid references public.market_sync_runs(id) on delete set null,
  sync_key text not null,
  scope text not null check (scope in ('state', 'india')),
  state_name text,
  status text not null check (status in ('running', 'succeeded', 'partial', 'failed', 'backoff')),
  started_at timestamptz not null default now(),
  completed_at timestamptz,
  required_from_date date,
  required_through_date date,
  from_reporting_date date,
  through_reporting_date date,
  pages_requested integer not null default 0 check (pages_requested >= 0),
  pages_succeeded integer not null default 0 check (pages_succeeded >= 0),
  pages_failed integer not null default 0 check (pages_failed >= 0),
  records_received integer not null default 0 check (records_received >= 0),
  records_upserted integer not null default 0 check (records_upserted >= 0),
  records_deduplicated integer not null default 0 check (records_deduplicated >= 0),
  records_rejected integer not null default 0 check (records_rejected >= 0),
  error_code text,
  error_message text,
  check (
    (required_from_date is null and required_through_date is null)
    or (
      required_from_date is not null
      and required_through_date is not null
      and required_from_date <= required_through_date
    )
  ),
  check (
    (scope = 'india' and state_name is null)
    or (scope = 'state' and state_name is not null)
  )
);

create table public.market_price_records (
  id uuid primary key default gen_random_uuid(),
  commodity_id uuid not null references public.market_commodities(id) on delete restrict,
  market_location_id uuid not null references public.market_locations(id) on delete restrict,
  last_sync_run_id uuid references public.market_sync_runs(id) on delete set null,
  variety text not null default 'Unknown',
  grade text,
  reporting_date date not null,
  minimum_price numeric,
  maximum_price numeric,
  modal_price numeric,
  original_unit text,
  unit_verified boolean not null default false,
  source text not null,
  source_resource_id text not null,
  source_record_id text,
  observation_key text not null check (length(btrim(observation_key)) > 0),
  source_record_key text not null check (length(btrim(source_record_key)) > 0),
  first_retrieved_at timestamptz not null default now(),
  last_retrieved_at timestamptz not null default now(),
  check (not unit_verified or original_unit is not null),
  constraint market_price_records_source_key_unique
    unique (source, source_resource_id, source_record_key)
);

create table public.market_sync_state (
  sync_key text primary key,
  scope text not null check (scope in ('state', 'india')),
  state_name text,
  status text not null default 'idle'
    check (status in ('idle', 'running', 'succeeded', 'partial', 'failed', 'backoff')),
  next_reporting_date date not null default (current_date - 7),
  next_offset integer not null default 0
    check (next_offset between 0 and 9999000),
  latest_reporting_date date,
  last_attempt_at timestamptz,
  last_success_at timestamptz,
  next_attempt_at timestamptz,
  failure_count integer not null default 0 check (failure_count >= 0),
  last_error_code text,
  last_error_message text,
  last_run_id uuid references public.market_sync_runs(id) on delete set null,
  lease_owner uuid,
  lease_expires_at timestamptz,
  lease_generation bigint not null default 0 check (lease_generation >= 0),
  updated_at timestamptz not null default now(),
  check (
    (scope = 'india' and state_name is null)
    or (scope = 'state' and state_name is not null)
  )
);

create index market_commodity_aliases_commodity_idx
  on public.market_commodity_aliases (commodity_id);

create index market_commodity_aliases_normalized_idx
  on public.market_commodity_aliases (normalized_alias);

create index market_locations_scope_idx
  on public.market_locations (normalized_state, normalized_district, normalized_market_name);

create index market_price_records_commodity_date_idx
  on public.market_price_records (commodity_id, reporting_date desc, market_location_id);

create index market_price_records_location_date_idx
  on public.market_price_records (market_location_id, commodity_id, reporting_date desc);

create index market_price_records_retrieved_idx
  on public.market_price_records (last_retrieved_at desc);

create index market_price_records_last_sync_run_idx
  on public.market_price_records (last_sync_run_id)
  where last_sync_run_id is not null;

create index market_price_records_observation_idx
  on public.market_price_records (observation_key, reporting_date desc, last_retrieved_at desc);

create index market_price_records_verified_price_idx
  on public.market_price_records (commodity_id, original_unit, modal_price)
  where unit_verified and modal_price is not null;

create index market_price_records_retention_idx
  on public.market_price_records (
    commodity_id,
    market_location_id,
    source,
    source_resource_id,
    variety,
    grade,
    unit_verified,
    original_unit,
    reporting_date desc
  );

create index market_sync_runs_key_started_idx
  on public.market_sync_runs (sync_key, started_at desc);

create index market_sync_runs_parent_idx
  on public.market_sync_runs (parent_run_id, started_at)
  where parent_run_id is not null;

create index market_sync_state_last_run_idx
  on public.market_sync_state (last_run_id)
  where last_run_id is not null;

create index market_sync_state_due_idx
  on public.market_sync_state (next_attempt_at)
  where status in ('idle', 'partial', 'failed', 'backoff');

create index market_sync_state_lease_idx
  on public.market_sync_state (lease_expires_at)
  where lease_expires_at is not null;

alter table public.market_commodities enable row level security;
alter table public.market_commodity_aliases enable row level security;
alter table public.market_locations enable row level security;
alter table public.market_price_records enable row level security;
alter table public.market_sync_runs enable row level security;
alter table public.market_sync_state enable row level security;

revoke all on table
  public.market_commodities,
  public.market_commodity_aliases,
  public.market_locations,
  public.market_price_records,
  public.market_sync_runs,
  public.market_sync_state
from public, anon, authenticated, service_role;

grant select, insert, update on table
  public.market_commodities,
  public.market_commodity_aliases,
  public.market_locations
to service_role;

grant select on table
  public.market_price_records,
  public.market_sync_state
to service_role;

grant select, insert on table
  public.market_sync_runs
to service_role;

create policy market_commodities_backend_only
  on public.market_commodities for all to service_role
  using (true) with check (true);

create policy market_commodity_aliases_backend_only
  on public.market_commodity_aliases for all to service_role
  using (true) with check (true);

create policy market_locations_backend_only
  on public.market_locations for all to service_role
  using (true) with check (true);

create policy market_price_records_backend_only
  on public.market_price_records for all to service_role
  using (true) with check (true);

create policy market_sync_runs_backend_only
  on public.market_sync_runs for all to service_role
  using (true) with check (true);

create policy market_sync_state_backend_only
  on public.market_sync_state for all to service_role
  using (true) with check (true);

create function public.market_claim_sync_lease(
  p_sync_key text,
  p_scope text,
  p_state_name text,
  p_lease_owner uuid,
  p_lease_seconds integer
) returns bigint
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_generation bigint;
  v_state public.market_sync_state%rowtype;
begin
  if p_sync_key is null or pg_catalog.btrim(p_sync_key) = '' then
    raise exception 'sync_key is required' using errcode = '22023';
  end if;
  if p_scope is null
    or p_scope not in ('state', 'india')
    or (p_scope = 'india' and p_state_name is not null)
    or (p_scope = 'state' and (
      p_state_name is null or pg_catalog.btrim(p_state_name) = ''
    )) then
    raise exception 'invalid synchronization scope' using errcode = '22023';
  end if;
  if p_lease_owner is null then
    raise exception 'lease owner is required' using errcode = '22023';
  end if;
  if p_lease_seconds is null or p_lease_seconds < 30 or p_lease_seconds > 3600 then
    raise exception 'lease duration must be between 30 and 3600 seconds' using errcode = '22023';
  end if;

  insert into public.market_sync_state (sync_key, scope, state_name)
  values (p_sync_key, p_scope, p_state_name)
  on conflict (sync_key) do nothing;

  select *
  into v_state
  from public.market_sync_state
  where sync_key = p_sync_key
  for update;

  if not found
    or v_state.scope is distinct from p_scope
    or v_state.state_name is distinct from p_state_name
    or (v_state.next_attempt_at is not null
      and v_state.next_attempt_at > pg_catalog.clock_timestamp())
    or (v_state.lease_expires_at is not null
      and v_state.lease_expires_at > pg_catalog.clock_timestamp()) then
    return null;
  end if;

  if v_state.status = 'running'
    and v_state.last_run_id is not null
    and (v_state.lease_expires_at is null
      or v_state.lease_expires_at <= pg_catalog.clock_timestamp()) then
    update public.market_sync_runs
    set status = 'partial',
        completed_at = pg_catalog.clock_timestamp(),
        error_code = 'worker_lease_recovered',
        error_message = 'Previous synchronization run was abandoned after its lease expired'
    where id = v_state.last_run_id
      and sync_key = p_sync_key
      and status = 'running';
  end if;

  update public.market_sync_state
  set status = 'running',
      lease_owner = p_lease_owner,
      lease_generation = lease_generation + 1,
      last_run_id = case
        when v_state.status = 'running'
          and (v_state.lease_expires_at is null
            or v_state.lease_expires_at <= pg_catalog.clock_timestamp()) then null
        else last_run_id
      end,
      next_reporting_date = case
        when status = 'succeeded'
          then least(next_reporting_date, current_date - 3)
        else next_reporting_date
      end,
      next_offset = case
        when status = 'succeeded' and next_reporting_date > current_date - 3 then 0
        else next_offset
      end,
      lease_expires_at = pg_catalog.clock_timestamp()
        + pg_catalog.make_interval(secs => p_lease_seconds::double precision),
      last_attempt_at = pg_catalog.clock_timestamp(),
      updated_at = pg_catalog.clock_timestamp()
  where sync_key = p_sync_key
    and scope = p_scope
    and state_name is not distinct from p_state_name
    and (next_attempt_at is null or next_attempt_at <= pg_catalog.clock_timestamp())
    and (lease_expires_at is null or lease_expires_at <= pg_catalog.clock_timestamp())
  returning lease_generation into v_generation;

  return v_generation;
end;
$function$;

create function public.market_begin_sync_run(
  p_sync_key text,
  p_lease_owner uuid,
  p_lease_generation bigint,
  p_run_id uuid,
  p_required_through_date date
) returns boolean
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_state public.market_sync_state%rowtype;
  v_run public.market_sync_runs%rowtype;
begin
  select *
  into v_state
  from public.market_sync_state
  where sync_key = p_sync_key
  for update;

  if not found
    or v_state.lease_owner is distinct from p_lease_owner
    or v_state.lease_generation is distinct from p_lease_generation
    or v_state.lease_expires_at is null
    or v_state.lease_expires_at <= pg_catalog.clock_timestamp() then
    return false;
  end if;

  if p_required_through_date is null or p_required_through_date > current_date then
    raise exception 'required reporting range is invalid' using errcode = '22023';
  end if;

  select *
  into v_run
  from public.market_sync_runs
  where id = p_run_id
    and sync_key = p_sync_key
    and scope = v_state.scope
    and state_name is not distinct from v_state.state_name
    and status = 'running'
  for update;

  if not found then
    return false;
  end if;

  if v_state.last_run_id = p_run_id then
    return coalesce(
      v_run.required_from_date is not null
      and v_run.required_through_date = p_required_through_date,
      false
    );
  end if;

  if p_required_through_date < v_state.next_reporting_date then
    raise exception 'required reporting range ends before the pending cursor' using errcode = '22023';
  end if;

  if v_run.required_from_date is not null or v_run.required_through_date is not null then
    return false;
  end if;

  update public.market_sync_runs
  set status = 'partial',
      completed_at = pg_catalog.clock_timestamp(),
      error_code = 'worker_lease_recovered',
      error_message = 'Previous synchronization run was abandoned after its lease expired'
  where sync_key = p_sync_key
    and id <> p_run_id
    and scope = v_state.scope
    and state_name is not distinct from v_state.state_name
    and status = 'running';

  update public.market_sync_runs
  set required_from_date = v_state.next_reporting_date,
      required_through_date = p_required_through_date
  where id = p_run_id
    and status = 'running'
    and required_from_date is null
    and required_through_date is null;

  if not found then
    return false;
  end if;

  update public.market_sync_state
  set last_run_id = p_run_id,
      updated_at = pg_catalog.clock_timestamp()
  where sync_key = p_sync_key;

  return found;
end;
$function$;

create function public.market_renew_sync_lease(
  p_sync_key text,
  p_lease_owner uuid,
  p_lease_generation bigint,
  p_lease_seconds integer
) returns boolean
language plpgsql
security definer
set search_path = pg_catalog
as $function$
begin
  if p_lease_owner is null then
    raise exception 'lease owner is required' using errcode = '22023';
  end if;
  if p_lease_seconds is null or p_lease_seconds < 30 or p_lease_seconds > 3600 then
    raise exception 'lease duration must be between 30 and 3600 seconds' using errcode = '22023';
  end if;

  update public.market_sync_state
  set lease_expires_at = pg_catalog.clock_timestamp()
        + pg_catalog.make_interval(secs => p_lease_seconds::double precision),
      updated_at = pg_catalog.clock_timestamp()
  where sync_key = p_sync_key
    and lease_owner = p_lease_owner
    and lease_generation = p_lease_generation
    and lease_expires_at > pg_catalog.clock_timestamp();

  return found;
end;
$function$;

create function public.market_release_sync_lease(
  p_sync_key text,
  p_lease_owner uuid,
  p_lease_generation bigint,
  p_run_id uuid,
  p_final_status text,
  p_error_code text,
  p_error_message text,
  p_next_attempt_at timestamptz
) returns boolean
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_state public.market_sync_state%rowtype;
  v_run public.market_sync_runs%rowtype;
begin
  if p_lease_owner is null then
    raise exception 'lease owner is required' using errcode = '22023';
  end if;
  if p_final_status is null
    or p_final_status not in ('succeeded', 'partial', 'failed', 'backoff') then
    raise exception 'invalid final synchronization status' using errcode = '22023';
  end if;

  select *
  into v_state
  from public.market_sync_state
  where sync_key = p_sync_key
    and lease_owner = p_lease_owner
    and lease_generation = p_lease_generation
    and last_run_id = p_run_id
    and lease_expires_at > pg_catalog.clock_timestamp()
  for update;

  if not found then
    return false;
  end if;

  select *
  into v_run
  from public.market_sync_runs
  where id = p_run_id
    and sync_key = p_sync_key
    and scope = v_state.scope
    and state_name is not distinct from v_state.state_name
    and status = 'running'
  for update;

  if not found then
    return false;
  end if;

  if p_final_status = 'succeeded' and (
    v_run.required_from_date is null
    or v_run.required_through_date is null
    or v_state.next_reporting_date <> v_run.required_through_date + 1
    or v_state.next_offset <> 0
    or v_run.pages_failed > 0
    or v_run.records_rejected > 0
  ) then
    raise exception 'synchronization run has not completed its required range cleanly'
      using errcode = '55000';
  end if;

  update public.market_sync_runs
  set status = p_final_status,
      completed_at = pg_catalog.clock_timestamp(),
      error_code = case
        when p_final_status in ('partial', 'failed', 'backoff') then p_error_code
        else null
      end,
      error_message = case
        when p_final_status in ('partial', 'failed', 'backoff') then pg_catalog.left(p_error_message, 1000)
        else null
      end
  where id = p_run_id
    and status = 'running';

  update public.market_sync_state
  set status = p_final_status,
      lease_owner = null,
      lease_expires_at = null,
      failure_count = case
        when p_final_status in ('failed', 'backoff', 'partial') then failure_count + 1
        when p_final_status = 'succeeded' then 0
        else failure_count
      end,
      last_error_code = case
        when p_final_status in ('partial', 'failed', 'backoff') then p_error_code
        else null
      end,
      last_error_message = case
        when p_final_status in ('partial', 'failed', 'backoff') then pg_catalog.left(p_error_message, 1000)
        else null
      end,
      next_attempt_at = p_next_attempt_at,
      last_success_at = case
        when p_final_status = 'succeeded' then pg_catalog.clock_timestamp()
        else last_success_at
      end,
      updated_at = pg_catalog.clock_timestamp()
  where sync_key = p_sync_key
    and lease_owner = p_lease_owner
    and lease_generation = p_lease_generation
    and last_run_id = p_run_id
    and lease_expires_at > pg_catalog.clock_timestamp();

  return found;
end;
$function$;

create function public.market_commit_sync_page(
  p_sync_key text,
  p_lease_owner uuid,
  p_lease_generation bigint,
  p_run_id uuid,
  p_expected_reporting_date date,
  p_expected_offset integer,
  p_source_total bigint,
  p_returned_record_count integer,
  p_rejected_record_count integer,
  p_deduplicated_record_count integer,
  p_records jsonb,
  p_next_reporting_date date,
  p_next_offset integer
) returns integer
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_state public.market_sync_state%rowtype;
  v_upserted integer;
begin
  if p_records is null or pg_catalog.jsonb_typeof(p_records) <> 'array' then
    raise exception 'records must be a JSON array' using errcode = '22023';
  end if;
  if p_returned_record_count is null or p_returned_record_count < 0 or p_returned_record_count > 1000 then
    raise exception 'returned record count must be between 0 and 1000' using errcode = '22023';
  end if;
  if p_rejected_record_count is null or p_rejected_record_count < 0
    or p_deduplicated_record_count is null or p_deduplicated_record_count < 0
    or pg_catalog.jsonb_array_length(p_records)
      + p_rejected_record_count + p_deduplicated_record_count <> p_returned_record_count then
    raise exception 'normalized, rejected, and deduplicated counts must equal the upstream page count' using errcode = '22023';
  end if;
  if p_expected_reporting_date is null
    or p_expected_offset is null
    or p_expected_offset < 0
    or p_expected_offset > 9999000
    or p_source_total is null
    or p_source_total < 0
    or p_expected_offset + p_returned_record_count > p_source_total then
    raise exception 'invalid upstream page cursor or total' using errcode = '22023';
  end if;
  if p_next_offset is null or p_next_offset < 0 or p_next_offset > 9999000 then
    raise exception 'next offset is outside the permitted result window' using errcode = '22023';
  end if;
  if p_expected_offset + p_returned_record_count < p_source_total then
    if p_returned_record_count = 0
      or p_next_reporting_date is distinct from p_expected_reporting_date
      or p_next_offset <> p_expected_offset + p_returned_record_count then
      raise exception 'page cursor must advance within the current date' using errcode = '22023';
    end if;
  elsif p_next_reporting_date is distinct from p_expected_reporting_date + 1
    or p_next_offset <> 0 then
    raise exception 'completed date cursor must advance exactly one day' using errcode = '22023';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(1095583041, 1296849986);

  select *
  into v_state
  from public.market_sync_state
  where sync_key = p_sync_key
  for update;

  if not found
    or v_state.lease_owner is distinct from p_lease_owner
    or v_state.lease_generation is distinct from p_lease_generation
    or v_state.lease_expires_at is null
    or v_state.lease_expires_at <= pg_catalog.clock_timestamp()
    or v_state.next_reporting_date is distinct from p_expected_reporting_date
    or v_state.next_offset is distinct from p_expected_offset then
    raise exception 'synchronization lease is no longer held' using errcode = '55000';
  end if;

  if not exists (
    select 1
    from public.market_sync_runs
    where id = p_run_id
      and sync_key = p_sync_key
      and scope = v_state.scope
      and state_name is not distinct from v_state.state_name
      and status = 'running'
      and required_from_date is not null
      and required_through_date is not null
      and p_expected_reporting_date between required_from_date and required_through_date
      and v_state.last_run_id is not distinct from p_run_id
  ) then
    raise exception 'active synchronization run was not found' using errcode = '22023';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_array_elements(p_records) as item(record)
    cross join lateral pg_catalog.jsonb_to_record(item.record) as parsed(reporting_date date)
    where parsed.reporting_date is distinct from p_expected_reporting_date
  ) then
    raise exception 'page contains a record outside the expected reporting date' using errcode = '22023';
  end if;

  if v_state.scope = 'state' and exists (
    select 1
    from pg_catalog.jsonb_array_elements(p_records) as item(record)
    cross join lateral pg_catalog.jsonb_to_record(item.record) as parsed(market_location_id uuid)
    join public.market_locations location on location.id = parsed.market_location_id
    where pg_catalog.lower(pg_catalog.regexp_replace(pg_catalog.btrim(location.normalized_state), '\s+', ' ', 'g'))
      <> pg_catalog.lower(pg_catalog.regexp_replace(pg_catalog.btrim(v_state.state_name), '\s+', ' ', 'g'))
  ) then
    raise exception 'page contains a market outside the synchronization state' using errcode = '22023';
  end if;

  if pg_catalog.pg_database_size(pg_catalog.current_database()) >= 400000000 then
    raise exception 'MARKET_INGESTION_PAUSED_STORAGE_LIMIT' using errcode = '54000';
  end if;

  with parsed_records as (
    select e.ordinality, x.*
    from pg_catalog.jsonb_array_elements(p_records) with ordinality as e(record, ordinality)
    cross join lateral pg_catalog.jsonb_to_record(e.record) as x(
      commodity_id uuid,
      market_location_id uuid,
      variety text,
      grade text,
      reporting_date date,
      minimum_price numeric,
      maximum_price numeric,
      modal_price numeric,
      original_unit text,
      unit_verified boolean,
      source text,
      source_resource_id text,
      source_record_id text,
      observation_key text,
      source_record_key text
    )
  ),
  deduplicated_records as (
    select distinct on (source, source_resource_id, source_record_key) *
    from parsed_records
    order by source, source_resource_id, source_record_key, ordinality desc
  )
  insert into public.market_price_records as stored (
    commodity_id,
    market_location_id,
    last_sync_run_id,
    variety,
    grade,
    reporting_date,
    minimum_price,
    maximum_price,
    modal_price,
    original_unit,
    unit_verified,
    source,
    source_resource_id,
    source_record_id,
    observation_key,
    source_record_key,
    last_retrieved_at
  )
  select
    commodity_id,
    market_location_id,
    p_run_id,
    coalesce(variety, 'Unknown'),
    grade,
    reporting_date,
    minimum_price,
    maximum_price,
    modal_price,
    original_unit,
    coalesce(unit_verified, false),
    source,
    source_resource_id,
    source_record_id,
    observation_key,
    source_record_key,
    pg_catalog.clock_timestamp()
  from deduplicated_records
  on conflict (source, source_resource_id, source_record_key)
  do update set
    commodity_id = excluded.commodity_id,
    market_location_id = excluded.market_location_id,
    last_sync_run_id = excluded.last_sync_run_id,
    variety = excluded.variety,
    grade = excluded.grade,
    reporting_date = excluded.reporting_date,
    minimum_price = excluded.minimum_price,
    maximum_price = excluded.maximum_price,
    modal_price = excluded.modal_price,
    original_unit = excluded.original_unit,
    unit_verified = excluded.unit_verified,
    source_record_id = excluded.source_record_id,
    observation_key = excluded.observation_key,
    last_retrieved_at = excluded.last_retrieved_at;

  get diagnostics v_upserted = row_count;

  update public.market_sync_runs
  set pages_requested = pages_requested + 1,
      pages_succeeded = pages_succeeded + 1,
      records_received = records_received + p_returned_record_count,
      records_upserted = records_upserted + v_upserted,
      records_deduplicated = records_deduplicated + p_deduplicated_record_count,
      records_rejected = records_rejected + p_rejected_record_count,
      from_reporting_date = case
        when v_upserted > 0 then least(
          coalesce(from_reporting_date, p_expected_reporting_date),
          p_expected_reporting_date
        )
        else from_reporting_date
      end,
      through_reporting_date = case
        when v_upserted > 0 then greatest(
          coalesce(through_reporting_date, p_expected_reporting_date),
          p_expected_reporting_date
        )
        else through_reporting_date
      end
  where id = p_run_id
    and status = 'running';

  update public.market_sync_state
  set next_reporting_date = case
        when p_rejected_record_count > 0 then p_expected_reporting_date
        else p_next_reporting_date
      end,
      next_offset = case
        when p_rejected_record_count > 0 then p_expected_offset
        else p_next_offset
      end,
      latest_reporting_date = case
        when v_upserted > 0 then greatest(
          coalesce(latest_reporting_date, p_expected_reporting_date),
          p_expected_reporting_date
        )
        else latest_reporting_date
      end,
      last_run_id = p_run_id,
      updated_at = pg_catalog.clock_timestamp()
  where sync_key = p_sync_key;

  return v_upserted;
end;
$function$;

create function public.market_record_sync_page_failure(
  p_sync_key text,
  p_lease_owner uuid,
  p_lease_generation bigint,
  p_run_id uuid,
  p_error_code text,
  p_error_message text
) returns boolean
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_state public.market_sync_state%rowtype;
begin
  select *
  into v_state
  from public.market_sync_state
  where sync_key = p_sync_key
  for update;

  if not found
    or v_state.lease_owner is distinct from p_lease_owner
    or v_state.lease_generation is distinct from p_lease_generation
    or v_state.last_run_id is distinct from p_run_id
    or v_state.lease_expires_at is null
    or v_state.lease_expires_at <= pg_catalog.clock_timestamp() then
    return false;
  end if;

  update public.market_sync_runs
  set pages_requested = pages_requested + 1,
      pages_failed = pages_failed + 1,
      error_code = pg_catalog.left(p_error_code, 100),
      error_message = pg_catalog.left(p_error_message, 1000)
  where id = p_run_id
    and sync_key = p_sync_key
    and scope = v_state.scope
    and state_name is not distinct from v_state.state_name
    and status = 'running';

  return found;
end;
$function$;

create function public.market_database_usage()
returns table (
  database_name text,
  size_bytes bigint,
  warning_threshold_bytes bigint,
  ingestion_pause_threshold_bytes bigint,
  measured_at timestamptz
)
language sql
security definer
set search_path = pg_catalog
as $function$
  select
    pg_catalog.current_database()::text,
    pg_catalog.pg_database_size(pg_catalog.current_database()),
    350000000::bigint,
    400000000::bigint,
    pg_catalog.clock_timestamp()
$function$;

comment on function public.market_database_usage() is
  'Backend-only live database size and decimal-byte thresholds; 350 MB warning, 400 MB ingestion safeguard.';

comment on function public.market_claim_sync_lease(text, text, text, uuid, integer) is
  'Atomic lease claim that respects retry backoff, reclaims expired leases, and rechecks the previous three reporting days after success.';

comment on function public.market_begin_sync_run(text, uuid, bigint, uuid, date) is
  'Registers the required inclusive reporting-date range under the current lease and fences expired runs.';

comment on function public.market_release_sync_lease(text, uuid, bigint, uuid, text, text, text, timestamptz) is
  'Fenced run completion; success requires the registered date range to be fully processed with no failed pages or rejected records.';

comment on function public.market_commit_sync_page(text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer) is
  'Lease-fenced, cursor-checked atomic page upsert; advisory-lock serializes ingestion and stops at 400,000,000 bytes. Safeguard, not a physical cap: unrelated writes and an in-flight transaction can exceed it.';

comment on function public.market_record_sync_page_failure(text, uuid, bigint, uuid, text, text) is
  'Lease-fenced failure logging; the backend must sanitize error text and never store credential-bearing URLs or secrets.';

create function public.market_prune_price_records()
returns bigint
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_deleted bigint;
begin
  perform pg_catalog.pg_advisory_xact_lock(1095583041, 1296849986);

  with candidates as (
    select older.id
    from public.market_price_records older
    where older.reporting_date < current_date - 30
      and exists (
        select 1
        from public.market_price_records newer
        where newer.commodity_id = older.commodity_id
          and newer.market_location_id = older.market_location_id
          and newer.source = older.source
          and newer.source_resource_id = older.source_resource_id
          and newer.variety = older.variety
          and newer.grade is not distinct from older.grade
          and newer.unit_verified = older.unit_verified
          and newer.original_unit is not distinct from older.original_unit
          and newer.reporting_date > older.reporting_date
      )
    order by older.reporting_date, older.id
    limit 5000
  )
  delete from public.market_price_records older
  using candidates
  where older.id = candidates.id;

  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$function$;

create function public.market_prune_sync_runs()
returns integer
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_deleted integer;
begin
  perform pg_catalog.pg_advisory_xact_lock(1095583041, 1296849986);

  with candidates as (
    select run.id
    from public.market_sync_runs run
    where run.status <> 'running'
      and run.completed_at is not null
      and run.completed_at < pg_catalog.clock_timestamp() - interval '90 days'
      and not exists (
        select 1
        from public.market_sync_state state
        where state.last_run_id = run.id
      )
    order by run.completed_at, run.id
    limit 500
  )
  delete from public.market_sync_runs run
  using candidates
  where run.id = candidates.id;

  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$function$;

comment on function public.market_prune_price_records() is
  'Manual-only bounded 30-day market-price retention (at most 5,000 deletes per call); preserves latest series rows and never touches other tables.';

comment on function public.market_prune_sync_runs() is
  'Manual-only deletion of at most 500 completed market sync logs older than 90 days; state keeps its latest run and market foreign keys are set null.';

revoke all on function public.market_claim_sync_lease(text, text, text, uuid, integer)
  from public, anon, authenticated;
revoke all on function public.market_begin_sync_run(text, uuid, bigint, uuid, date)
  from public, anon, authenticated;
revoke all on function public.market_renew_sync_lease(text, uuid, bigint, integer)
  from public, anon, authenticated;
revoke all on function public.market_release_sync_lease(text, uuid, bigint, uuid, text, text, text, timestamptz)
  from public, anon, authenticated;
revoke all on function public.market_commit_sync_page(text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer)
  from public, anon, authenticated;
revoke all on function public.market_record_sync_page_failure(text, uuid, bigint, uuid, text, text)
  from public, anon, authenticated;
revoke all on function public.market_database_usage()
  from public, anon, authenticated;
revoke all on function public.market_prune_price_records()
  from public, anon, authenticated;
revoke all on function public.market_prune_sync_runs()
  from public, anon, authenticated;

grant execute on function public.market_claim_sync_lease(text, text, text, uuid, integer)
  to service_role;
grant execute on function public.market_begin_sync_run(text, uuid, bigint, uuid, date)
  to service_role;
grant execute on function public.market_renew_sync_lease(text, uuid, bigint, integer)
  to service_role;
grant execute on function public.market_release_sync_lease(text, uuid, bigint, uuid, text, text, text, timestamptz)
  to service_role;
grant execute on function public.market_commit_sync_page(text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer)
  to service_role;
grant execute on function public.market_record_sync_page_failure(text, uuid, bigint, uuid, text, text)
  to service_role;
grant execute on function public.market_database_usage()
  to service_role;
grant execute on function public.market_prune_price_records()
  to service_role;
grant execute on function public.market_prune_sync_runs()
  to service_role;

comment on column public.market_price_records.original_unit is
  'Raw source unit; null when the government resource does not report a unit.';

comment on table public.market_price_records is
  'Raw government-reported values; normalized prices must not be inferred from unverified units.';

comment on column public.market_price_records.unit_verified is
  'Only true after authoritative confirmation of the source unit.';

comment on column public.market_price_records.source_record_key is
  'Use a provider-issued record ID only when present; otherwise hash all normalized source fields, including prices, for idempotent collision-safe ingestion.';

comment on column public.market_price_records.observation_key is
  'Hash of observation dimensions excluding prices; groups distinct price variants without collapsing them.';

comment on column public.market_sync_state.next_offset is
  'Resume offset for a bounded exact-date page; never advance beyond the upstream result window.';

comment on column public.market_sync_state.next_reporting_date is
  'Exact-date cursor; new state starts seven days before today, successful runs retain it for missed-day recovery, and a later successful claim replays the prior three days for late reporting.';

comment on column public.market_sync_state.lease_generation is
  'Monotonic fencing token incremented atomically each time an expired or unheld lease is claimed.';

comment on column public.market_sync_runs.required_through_date is
  'Inclusive completion boundary registered at run start; a run cannot succeed until its cursor advances beyond this date.';

commit;
