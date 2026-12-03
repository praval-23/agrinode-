-- DRAFT ONLY: apply after review and approval to an isolated PostgreSQL 17 database.
-- Adds conditional market writes without changing migrations 002 or 003.

begin;

set local lock_timeout = '5s';

lock table
  public.market_sync_state,
  public.market_sync_runs,
  public.market_price_records,
  public.market_commodities,
  public.market_locations
in share row exclusive mode;

do $phase_3oc_preflight$
begin
  if exists (
    select 1
    from public.market_sync_runs as run
    where run.status = 'running'
  ) or exists (
    select 1
    from public.market_sync_state as state
    where state.lease_owner is not null
      or state.lease_expires_at is not null
  ) then
    raise exception 'Migration 004 requires paused workers and no running runs or retained leases';
  end if;

  if not exists (
    select 1
    from pg_catalog.pg_constraint as identity_constraint
    where identity_constraint.conrelid = 'public.market_price_records'::regclass
      and identity_constraint.conname = 'market_price_records_source_key_unique'
      and identity_constraint.contype = 'u'
      and pg_catalog.pg_get_constraintdef(identity_constraint.oid)
        = 'UNIQUE (source, source_resource_id, source_record_key)'
  ) then
    raise exception 'Expected source identity constraint was not found on market_price_records';
  end if;

  if not exists (
    select 1
    from pg_catalog.pg_constraint as commodity_constraint
    where commodity_constraint.conrelid = 'public.market_commodities'::regclass
      and commodity_constraint.conname = 'market_commodities_normalized_name_key'
      and commodity_constraint.contype = 'u'
      and pg_catalog.pg_get_constraintdef(commodity_constraint.oid)
        = 'UNIQUE (normalized_name)'
  ) or not exists (
    select 1
    from pg_catalog.pg_constraint as location_constraint
    where location_constraint.conrelid = 'public.market_locations'::regclass
      and location_constraint.conname = 'market_locations_location_key_key'
      and location_constraint.contype = 'u'
      and pg_catalog.pg_get_constraintdef(location_constraint.oid)
        = 'UNIQUE (location_key)'
  ) then
    raise exception 'Expected commodity and location natural-key constraints were not found';
  end if;

  if pg_catalog.has_table_privilege(
    'service_role', 'public.market_price_records', 'INSERT'
  ) or pg_catalog.has_table_privilege(
    'service_role', 'public.market_price_records', 'UPDATE'
  ) or pg_catalog.has_table_privilege(
    'service_role', 'public.market_price_records', 'DELETE'
  ) or pg_catalog.has_table_privilege(
    'service_role', 'public.market_price_records', 'TRUNCATE'
  ) then
    raise exception 'Direct service-role price writes invalidate serialized candidate classification';
  end if;

  if pg_catalog.to_regprocedure(
    'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
  ) is null
    or pg_catalog.to_regprocedure('public.market_prune_price_records()') is null then
    raise exception 'Expected page and prune writer functions were not found';
  end if;

  if exists (
    select 1
    from pg_catalog.pg_proc as procedure
    join pg_catalog.pg_namespace as namespace
      on namespace.oid = procedure.pronamespace
    where namespace.nspname not in ('pg_catalog', 'information_schema')
      and procedure.prokind in ('f', 'p')
      and (
        pg_catalog.strpos(
          pg_catalog.regexp_replace(
            pg_catalog.lower(procedure.prosrc), '\s+', ' ', 'g'
          ),
          'insert into public.market_price_records'
        ) > 0
        or pg_catalog.strpos(
          pg_catalog.regexp_replace(
            pg_catalog.lower(procedure.prosrc), '\s+', ' ', 'g'
          ),
          'update public.market_price_records'
        ) > 0
        or pg_catalog.strpos(
          pg_catalog.regexp_replace(
            pg_catalog.lower(procedure.prosrc), '\s+', ' ', 'g'
          ),
          'delete from public.market_price_records'
        ) > 0
        or (
          pg_catalog.strpos(
            pg_catalog.lower(procedure.prosrc), 'market_price_records'
          ) > 0
          and (
            pg_catalog.strpos(pg_catalog.lower(procedure.prosrc), 'execute') > 0
            or pg_catalog.strpos(pg_catalog.lower(procedure.prosrc), 'insert') > 0
            or pg_catalog.strpos(pg_catalog.lower(procedure.prosrc), 'update') > 0
            or pg_catalog.strpos(pg_catalog.lower(procedure.prosrc), 'delete') > 0
          )
        )
      )
      and procedure.oid not in (
        pg_catalog.to_regprocedure(
          'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
        ),
        pg_catalog.to_regprocedure('public.market_prune_price_records()')
      )
  ) then
    raise exception 'Unexpected sanctioned market_price_records writer found';
  end if;

  if pg_catalog.strpos(
    pg_catalog.pg_get_functiondef(pg_catalog.to_regprocedure(
      'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
    )::oid),
    'pg_advisory_xact_lock(1095583041, 1296849986)'
  ) = 0 or pg_catalog.strpos(
    pg_catalog.pg_get_functiondef(pg_catalog.to_regprocedure(
      'public.market_prune_price_records()'
    )::oid),
    'pg_advisory_xact_lock(1095583041, 1296849986)'
  ) = 0 then
    raise exception 'The known page writer and prune writer do not share the approved serialization lock';
  end if;

  if exists (
    select 1
    from pg_catalog.pg_trigger as trigger_row
    where trigger_row.tgrelid = 'public.market_price_records'::regclass
      and not trigger_row.tgisinternal
  ) or exists (
    select 1
    from pg_catalog.pg_rewrite as rewrite_rule
    where rewrite_rule.ev_class = 'public.market_price_records'::regclass
      and rewrite_rule.rulename <> '_RETURN'
  ) then
    raise exception 'Unexpected market price trigger or rewrite rule found';
  end if;

  if exists (
    select 1
    from pg_catalog.pg_trigger as trigger_row
    where trigger_row.tgrelid = 'public.market_sync_runs'::regclass
      and trigger_row.tgname = 'market_sync_runs_invalidate_mutation_counters_trg'
      and trigger_row.tgfoid is distinct from pg_catalog.to_regprocedure(
        'public.market_sync_runs_invalidate_mutation_counters()'
      )::oid
  ) then
    raise exception 'Unexpected trigger conflicts with the known Migration 004 rollback helper';
  end if;
end;
$phase_3oc_preflight$;

drop trigger if exists market_sync_runs_invalidate_mutation_counters_trg
  on public.market_sync_runs;
drop function if exists public.market_sync_runs_invalidate_mutation_counters();

alter table public.market_sync_runs
  add column if not exists price_records_inserted integer,
  add column if not exists price_records_updated integer,
  add column if not exists price_records_unchanged integer,
  add column if not exists coverage_from_reporting_date date,
  add column if not exists coverage_through_reporting_date date;

alter table public.market_sync_runs
  alter column price_records_inserted set default 0,
  alter column price_records_updated set default 0,
  alter column price_records_unchanged set default 0;

alter table public.market_sync_state
  add column if not exists latest_covered_reporting_date date;

do $phase_3oc_constraints$
begin
  if not exists (
    select 1 from pg_catalog.pg_constraint
    where conrelid = 'public.market_sync_runs'::regclass
      and conname = 'market_sync_runs_price_records_inserted_check'
  ) then
    alter table public.market_sync_runs
      add constraint market_sync_runs_price_records_inserted_check
      check (price_records_inserted is null or price_records_inserted >= 0);
  end if;
  if not exists (
    select 1 from pg_catalog.pg_constraint
    where conrelid = 'public.market_sync_runs'::regclass
      and conname = 'market_sync_runs_price_records_updated_check'
  ) then
    alter table public.market_sync_runs
      add constraint market_sync_runs_price_records_updated_check
      check (price_records_updated is null or price_records_updated >= 0);
  end if;
  if not exists (
    select 1 from pg_catalog.pg_constraint
    where conrelid = 'public.market_sync_runs'::regclass
      and conname = 'market_sync_runs_price_records_unchanged_check'
  ) then
    alter table public.market_sync_runs
      add constraint market_sync_runs_price_records_unchanged_check
      check (price_records_unchanged is null or price_records_unchanged >= 0);
  end if;
  if not exists (
    select 1 from pg_catalog.pg_constraint
    where conrelid = 'public.market_sync_runs'::regclass
      and conname = 'market_sync_runs_price_mutation_counters_check'
  ) then
    alter table public.market_sync_runs
      add constraint market_sync_runs_price_mutation_counters_check
      check (
        (
          price_records_inserted is null
          and price_records_updated is null
          and price_records_unchanged is null
        )
        or (
          price_records_inserted is not null
          and price_records_updated is not null
          and price_records_unchanged is not null
          and price_records_inserted + price_records_updated + price_records_unchanged
            = records_upserted
        )
      );
  end if;
  if not exists (
    select 1 from pg_catalog.pg_constraint
    where conrelid = 'public.market_sync_runs'::regclass
      and conname = 'market_sync_runs_coverage_range_check'
  ) then
    alter table public.market_sync_runs
      add constraint market_sync_runs_coverage_range_check
      check (
        (coverage_from_reporting_date is null and coverage_through_reporting_date is null)
        or (
          coverage_from_reporting_date is not null
          and coverage_through_reporting_date is not null
          and coverage_from_reporting_date <= coverage_through_reporting_date
        )
      );
  end if;
end;
$phase_3oc_constraints$;

comment on column public.market_price_records.last_retrieved_at is
  'Updated on insert or material business-value change after Migration 004; pre-migration values retain legacy meaning and this is not an exact last-observed timestamp.';
comment on column public.market_price_records.last_sync_run_id is
  'Updated to the run that inserted or materially changed this row after Migration 004; pre-migration values retain legacy meaning and this is not the last run that observed it.';
comment on column public.market_commodities.last_seen_at is
  'Updated on material dimension changes after Migration 004; existing values retain legacy meaning and run coverage is authoritative for subsequent observations.';
comment on column public.market_locations.last_seen_at is
  'Updated on material dimension changes after Migration 004; existing values retain legacy meaning and run coverage is authoritative for subsequent observations.';
comment on column public.market_sync_runs.from_reporting_date is
  'Earliest reporting date with at least one valid unique price candidate processed by the run.';
comment on column public.market_sync_runs.through_reporting_date is
  'Latest reporting date with at least one valid unique price candidate processed by the run.';
comment on column public.market_sync_runs.coverage_from_reporting_date is
  'Earliest fully checked reporting date, including dates with no price records.';
comment on column public.market_sync_runs.coverage_through_reporting_date is
  'Latest fully checked reporting date, including dates with no price records.';
comment on column public.market_sync_state.latest_reporting_date is
  'Latest reporting date with at least one valid unique price candidate processed; empty-date coverage is stored separately.';
comment on column public.market_sync_state.latest_covered_reporting_date is
  'Latest fully checked reporting date, including dates with no price records.';

alter function public.market_commit_sync_page(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) rename to market_commit_sync_page_legacy_impl_004;

revoke all on function public.market_commit_sync_page_legacy_impl_004(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) from public, anon, authenticated, service_role;

comment on function public.market_commit_sync_page_legacy_impl_004(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) is 'Migration 003 implementation retained for the Migration 004 rollback script; not executable by service_role.';

create function public.market_commit_sync_page_v2(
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
) returns table (
  processed_candidates integer,
  price_records_inserted integer,
  price_records_updated integer,
  price_records_unchanged integer
)
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_state public.market_sync_state%rowtype;
  v_run public.market_sync_runs%rowtype;
  v_window public.market_sync_replay_windows%rowtype;
  v_candidates jsonb;
  v_write_candidates jsonb;
  v_processed integer;
  v_inserted integer;
  v_updated integer;
  v_unchanged integer;
  v_applied integer;
  v_is_replay boolean := false;
  v_date_complete boolean := false;
begin
  if pg_catalog.current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'Conditional market page commits require READ COMMITTED isolation'
      using errcode = '0A000';
  end if;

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

  v_is_replay := pg_catalog.left(
    p_sync_key, pg_catalog.length('test:market-replay:')
  ) = 'test:market-replay:'
  or exists (
    select 1
    from public.market_sync_replay_windows as replay_window
    where replay_window.sync_key = p_sync_key
  );

  if v_is_replay then
    select replay_window.*
    into v_window
    from public.market_sync_replay_windows as replay_window
    where replay_window.sync_key = p_sync_key
    for share;

    if not found
      or v_window.sync_key is distinct from p_sync_key
      or p_expected_reporting_date < v_window.start_date
      or p_expected_reporting_date > v_window.through_date
      or p_expected_offset <> 0
      or p_source_total > 1000
      or p_returned_record_count <> p_source_total
      or p_rejected_record_count <> 0
      or p_next_reporting_date is distinct from p_expected_reporting_date + 1
      or p_next_offset <> 0 then
      raise exception 'replay page does not prove complete single-request coverage inside its immutable window'
        using errcode = '22023';
    end if;
  end if;

  perform pg_catalog.pg_advisory_xact_lock(1095583041, 1296849986);

  select state.*
  into v_state
  from public.market_sync_state as state
  where state.sync_key = p_sync_key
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

  select run.*
  into v_run
  from public.market_sync_runs as run
  where run.id = p_run_id
    and run.sync_key = p_sync_key
    and run.scope = v_state.scope
    and run.state_name is not distinct from v_state.state_name
    and run.status = 'running'
    and run.required_from_date is not null
    and run.required_through_date is not null
    and p_expected_reporting_date between run.required_from_date and run.required_through_date
    and v_state.last_run_id is not distinct from p_run_id
  for share;

  if not found then
    raise exception 'active synchronization run was not found' using errcode = '22023';
  end if;

  if v_is_replay and (
    v_state.scope is distinct from 'state'
    or v_state.state_name is distinct from 'Karnataka'
    or v_run.required_from_date is distinct from v_window.start_date
    or v_run.required_through_date is distinct from v_window.through_date
  ) then
    raise exception 'active replay run does not match its immutable registered range'
      using errcode = '22023';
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
    join public.market_locations as location on location.id = parsed.market_location_id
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
  select coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'commodity_id', candidate.commodity_id,
        'market_location_id', candidate.market_location_id,
        'variety', coalesce(candidate.variety, 'Unknown'),
        'grade', candidate.grade,
        'reporting_date', candidate.reporting_date,
        'minimum_price', candidate.minimum_price,
        'maximum_price', candidate.maximum_price,
        'modal_price', candidate.modal_price,
        'original_unit', candidate.original_unit,
        'unit_verified', coalesce(candidate.unit_verified, false),
        'source', candidate.source,
        'source_resource_id', candidate.source_resource_id,
        'source_record_id', candidate.source_record_id,
        'observation_key', candidate.observation_key,
        'source_record_key', candidate.source_record_key
      )
      order by candidate.source, candidate.source_resource_id, candidate.source_record_key
    ),
    '[]'::jsonb
  )
  into v_candidates
  from deduplicated_records as candidate;

  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(v_candidates) as candidate(
      commodity_id uuid,
      market_location_id uuid,
      variety text,
      reporting_date date,
      original_unit text,
      unit_verified boolean,
      source text,
      source_resource_id text,
      observation_key text,
      source_record_key text
    )
    where candidate.commodity_id is null
      or candidate.market_location_id is null
      or candidate.variety is null
      or candidate.reporting_date is null
      or candidate.unit_verified is null
      or candidate.source is null
      or candidate.source_resource_id is null
      or candidate.observation_key is null
      or candidate.source_record_key is null
  ) then
    raise exception 'Price candidate is missing a required market price field'
      using errcode = '23502';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(v_candidates) as candidate(
      unit_verified boolean,
      original_unit text,
      observation_key text,
      source_record_key text
    )
    where (candidate.unit_verified and candidate.original_unit is null)
      or pg_catalog.length(pg_catalog.btrim(candidate.observation_key)) = 0
      or pg_catalog.length(pg_catalog.btrim(candidate.source_record_key)) = 0
  ) then
    raise exception 'Price candidate violates a market price check constraint'
      using errcode = '23514';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(v_candidates) as candidate(
      commodity_id uuid,
      market_location_id uuid
    )
    left join public.market_commodities as commodity
      on commodity.id = candidate.commodity_id
    left join public.market_locations as location
      on location.id = candidate.market_location_id
    where commodity.id is null
      or location.id is null
  ) then
    raise exception 'Price candidate references a missing commodity or market location'
      using errcode = '23503';
  end if;

  v_processed := pg_catalog.jsonb_array_length(v_candidates);
  v_date_complete := p_rejected_record_count = 0
    and p_next_reporting_date = p_expected_reporting_date + 1
    and p_next_offset = 0;

  with candidates as (
    select
      candidate.variety,
      candidate.grade,
      candidate.reporting_date,
      candidate.minimum_price,
      candidate.maximum_price,
      candidate.modal_price,
      candidate.original_unit,
      candidate.unit_verified,
      candidate.commodity_id,
      candidate.market_location_id,
      candidate.source,
      candidate.source_resource_id,
      candidate.source_record_id,
      candidate.observation_key,
      candidate.source_record_key
    from pg_catalog.jsonb_to_recordset(v_candidates) as candidate(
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
  classified_candidates as (
    select candidate.*,
      stored.id is null as is_insert,
      row(
        stored.commodity_id, stored.market_location_id, stored.variety,
        stored.grade, stored.reporting_date, stored.minimum_price,
        stored.maximum_price, stored.modal_price, stored.original_unit,
        stored.unit_verified, stored.source, stored.source_resource_id,
        stored.source_record_id, stored.observation_key, stored.source_record_key
      ) is distinct from row(
        candidate.commodity_id, candidate.market_location_id, candidate.variety,
        candidate.grade, candidate.reporting_date, candidate.minimum_price,
        candidate.maximum_price, candidate.modal_price, candidate.original_unit,
        candidate.unit_verified, candidate.source, candidate.source_resource_id,
        candidate.source_record_id, candidate.observation_key, candidate.source_record_key
      ) as has_changes
    from candidates as candidate
    left join public.market_price_records as stored
      on stored.source = candidate.source
     and stored.source_resource_id = candidate.source_resource_id
     and stored.source_record_key = candidate.source_record_key
  )
  select
    count(*) filter (where candidate.is_insert)::integer,
    count(*) filter (where not candidate.is_insert and candidate.has_changes)::integer,
    count(*) filter (where not candidate.is_insert and not candidate.has_changes)::integer,
    coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'commodity_id', candidate.commodity_id,
          'market_location_id', candidate.market_location_id,
          'variety', candidate.variety,
          'grade', candidate.grade,
          'reporting_date', candidate.reporting_date,
          'minimum_price', candidate.minimum_price,
          'maximum_price', candidate.maximum_price,
          'modal_price', candidate.modal_price,
          'original_unit', candidate.original_unit,
          'unit_verified', candidate.unit_verified,
          'source', candidate.source,
          'source_resource_id', candidate.source_resource_id,
          'source_record_id', candidate.source_record_id,
          'observation_key', candidate.observation_key,
          'source_record_key', candidate.source_record_key
        )
        order by candidate.source, candidate.source_resource_id, candidate.source_record_key
      ) filter (where candidate.is_insert or candidate.has_changes),
      '[]'::jsonb
    )
  into v_inserted, v_updated, v_unchanged, v_write_candidates
  from classified_candidates as candidate;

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
    candidate.commodity_id,
    candidate.market_location_id,
    p_run_id,
    candidate.variety,
    candidate.grade,
    candidate.reporting_date,
    candidate.minimum_price,
    candidate.maximum_price,
    candidate.modal_price,
    candidate.original_unit,
    candidate.unit_verified,
    candidate.source,
    candidate.source_resource_id,
    candidate.source_record_id,
    candidate.observation_key,
    candidate.source_record_key,
    pg_catalog.clock_timestamp()
  from pg_catalog.jsonb_to_recordset(v_write_candidates) as candidate(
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
  order by candidate.source, candidate.source_resource_id, candidate.source_record_key
  on conflict on constraint market_price_records_source_key_unique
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
    last_retrieved_at = excluded.last_retrieved_at
  where row(
    stored.commodity_id, stored.market_location_id, stored.variety,
    stored.grade, stored.reporting_date, stored.minimum_price,
    stored.maximum_price, stored.modal_price, stored.original_unit,
    stored.unit_verified, stored.source, stored.source_resource_id,
    stored.source_record_id, stored.observation_key, stored.source_record_key
  ) is distinct from row(
    excluded.commodity_id, excluded.market_location_id, excluded.variety,
    excluded.grade, excluded.reporting_date, excluded.minimum_price,
    excluded.maximum_price, excluded.modal_price, excluded.original_unit,
    excluded.unit_verified, excluded.source, excluded.source_resource_id,
    excluded.source_record_id, excluded.observation_key, excluded.source_record_key
  );

  get diagnostics v_applied = row_count;
  if v_applied <> v_inserted + v_updated then
    raise exception 'Price mutation classification changed during the serialized commit'
      using errcode = '40001';
  end if;

  update public.market_sync_runs as run
  set pages_requested = run.pages_requested + 1,
      pages_succeeded = run.pages_succeeded + 1,
      records_received = run.records_received + p_returned_record_count,
      records_upserted = run.records_upserted + v_processed,
      records_deduplicated = run.records_deduplicated + p_deduplicated_record_count,
      records_rejected = run.records_rejected + p_rejected_record_count,
      price_records_inserted = run.price_records_inserted + v_inserted,
      price_records_updated = run.price_records_updated + v_updated,
      price_records_unchanged = run.price_records_unchanged + v_unchanged,
      from_reporting_date = case
        when v_processed > 0 then least(
          coalesce(run.from_reporting_date, p_expected_reporting_date),
          p_expected_reporting_date
        )
        else run.from_reporting_date
      end,
      through_reporting_date = case
        when v_processed > 0 then greatest(
          coalesce(run.through_reporting_date, p_expected_reporting_date),
          p_expected_reporting_date
        )
        else run.through_reporting_date
      end,
      coverage_from_reporting_date = case
        when v_date_complete then least(
          coalesce(run.coverage_from_reporting_date, p_expected_reporting_date),
          p_expected_reporting_date
        )
        else run.coverage_from_reporting_date
      end,
      coverage_through_reporting_date = case
        when v_date_complete then greatest(
          coalesce(run.coverage_through_reporting_date, p_expected_reporting_date),
          p_expected_reporting_date
        )
        else run.coverage_through_reporting_date
      end
  where run.id = p_run_id
    and run.status = 'running';

  update public.market_sync_state as state
  set next_reporting_date = case
        when p_rejected_record_count > 0 then p_expected_reporting_date
        else p_next_reporting_date
      end,
      next_offset = case
        when p_rejected_record_count > 0 then p_expected_offset
        else p_next_offset
      end,
      latest_reporting_date = case
        when v_processed > 0 then greatest(
          coalesce(state.latest_reporting_date, p_expected_reporting_date),
          p_expected_reporting_date
        )
        else state.latest_reporting_date
      end,
      latest_covered_reporting_date = case
        when v_date_complete then greatest(
          coalesce(state.latest_covered_reporting_date, p_expected_reporting_date),
          p_expected_reporting_date
        )
        else state.latest_covered_reporting_date
      end,
      last_run_id = p_run_id,
      updated_at = pg_catalog.clock_timestamp()
  where state.sync_key = p_sync_key;

  processed_candidates := v_processed;
  price_records_inserted := v_inserted;
  price_records_updated := v_updated;
  price_records_unchanged := v_unchanged;
  return next;
end;
$function$;

create function public.market_upsert_commodities_v2(p_rows jsonb)
returns table (normalized_name text, id uuid)
language plpgsql
security definer
set search_path = pg_catalog
as $function$
begin
  if pg_catalog.current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'Conditional commodity upserts require READ COMMITTED isolation'
      using errcode = '0A000';
  end if;

  if p_rows is null or pg_catalog.jsonb_typeof(p_rows) <> 'array' then
    raise exception 'commodity rows must be a JSON array' using errcode = '22023';
  end if;
  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(p_rows) as row_data(
      canonical_name text, normalized_name text, last_seen_at timestamptz
    )
    where row_data.canonical_name is null
      or row_data.normalized_name is null
      or pg_catalog.btrim(row_data.normalized_name) = ''
      or row_data.last_seen_at is null
  ) or exists (
    select row_data.normalized_name
    from pg_catalog.jsonb_to_recordset(p_rows) as row_data(
      canonical_name text, normalized_name text, last_seen_at timestamptz
    )
    group by row_data.normalized_name
    having count(*) > 1
  ) then
    raise exception 'commodity rows contain invalid or duplicate normalized keys'
      using errcode = '22023';
  end if;

  insert into public.market_commodities as stored (
    canonical_name, normalized_name, last_seen_at
  )
  select row_data.canonical_name, row_data.normalized_name, row_data.last_seen_at
  from pg_catalog.jsonb_to_recordset(p_rows) as row_data(
    canonical_name text, normalized_name text, last_seen_at timestamptz
  )
  on conflict on constraint market_commodities_normalized_name_key
  do update set
    canonical_name = excluded.canonical_name,
    last_seen_at = excluded.last_seen_at
  where stored.canonical_name is distinct from excluded.canonical_name;

  return query
  select commodity.normalized_name, commodity.id
  from public.market_commodities as commodity
  join pg_catalog.jsonb_to_recordset(p_rows) as requested(
    canonical_name text, normalized_name text, last_seen_at timestamptz
  ) on requested.normalized_name = commodity.normalized_name
  order by commodity.normalized_name;
end;
$function$;

create function public.market_upsert_locations_v2(p_rows jsonb)
returns table (location_key text, id uuid)
language plpgsql
security definer
set search_path = pg_catalog
as $function$
begin
  if pg_catalog.current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'Conditional location upserts require READ COMMITTED isolation'
      using errcode = '0A000';
  end if;

  if p_rows is null or pg_catalog.jsonb_typeof(p_rows) <> 'array' then
    raise exception 'location rows must be a JSON array' using errcode = '22023';
  end if;
  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(p_rows) as row_data(
      location_key text,
      market_name text,
      normalized_market_name text,
      district text,
      normalized_district text,
      state text,
      normalized_state text,
      market_code text,
      district_code text,
      state_code text,
      latitude numeric(9, 6),
      longitude numeric(9, 6),
      source text,
      last_seen_at timestamptz
    )
    where row_data.location_key is null
      or pg_catalog.btrim(row_data.location_key) = ''
      or row_data.market_name is null
      or row_data.normalized_market_name is null
      or row_data.district is null
      or row_data.normalized_district is null
      or row_data.state is null
      or row_data.normalized_state is null
      or row_data.source is null
      or row_data.last_seen_at is null
      or (row_data.latitude is not null and row_data.latitude not between -90 and 90)
      or (row_data.longitude is not null and row_data.longitude not between -180 and 180)
  ) or exists (
    select row_data.location_key
    from pg_catalog.jsonb_to_recordset(p_rows) as row_data(
      location_key text,
      market_name text,
      normalized_market_name text,
      district text,
      normalized_district text,
      state text,
      normalized_state text,
      market_code text,
      district_code text,
      state_code text,
      latitude numeric(9, 6),
      longitude numeric(9, 6),
      source text,
      last_seen_at timestamptz
    )
    group by row_data.location_key
    having count(*) > 1
  ) then
    raise exception 'location rows contain invalid or duplicate location keys'
      using errcode = '22023';
  end if;

  insert into public.market_locations as stored (
    location_key,
    market_name,
    normalized_market_name,
    district,
    normalized_district,
    state,
    normalized_state,
    market_code,
    district_code,
    state_code,
    latitude,
    longitude,
    source,
    last_seen_at
  )
  select
    row_data.location_key,
    row_data.market_name,
    row_data.normalized_market_name,
    row_data.district,
    row_data.normalized_district,
    row_data.state,
    row_data.normalized_state,
    row_data.market_code,
    row_data.district_code,
    row_data.state_code,
    row_data.latitude,
    row_data.longitude,
    row_data.source,
    row_data.last_seen_at
  from pg_catalog.jsonb_to_recordset(p_rows) as row_data(
    location_key text,
    market_name text,
    normalized_market_name text,
    district text,
    normalized_district text,
    state text,
    normalized_state text,
    market_code text,
    district_code text,
    state_code text,
    latitude numeric(9, 6),
    longitude numeric(9, 6),
    source text,
    last_seen_at timestamptz
  )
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
    last_seen_at = excluded.last_seen_at
  where row(
    stored.market_name, stored.normalized_market_name,
    stored.district, stored.normalized_district,
    stored.state, stored.normalized_state,
    stored.market_code, stored.district_code, stored.state_code,
    stored.latitude, stored.longitude, stored.source
  ) is distinct from row(
    excluded.market_name, excluded.normalized_market_name,
    excluded.district, excluded.normalized_district,
    excluded.state, excluded.normalized_state,
    excluded.market_code, excluded.district_code, excluded.state_code,
    excluded.latitude, excluded.longitude, excluded.source
  );

  return query
  select location.location_key, location.id
  from public.market_locations as location
  join pg_catalog.jsonb_to_recordset(p_rows) as requested(
    location_key text,
    market_name text,
    normalized_market_name text,
    district text,
    normalized_district text,
    state text,
    normalized_state text,
    market_code text,
    district_code text,
    state_code text,
    latitude numeric(9, 6),
    longitude numeric(9, 6),
    source text,
    last_seen_at timestamptz
  ) on requested.location_key = location.location_key
  order by location.location_key;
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
  v_processed integer;
begin
  select result.processed_candidates
  into v_processed
  from public.market_commit_sync_page_v2(
    p_sync_key,
    p_lease_owner,
    p_lease_generation,
    p_run_id,
    p_expected_reporting_date,
    p_expected_offset,
    p_source_total,
    p_returned_record_count,
    p_rejected_record_count,
    p_deduplicated_record_count,
    p_records,
    p_next_reporting_date,
    p_next_offset
  ) as result;

  if not found then
    raise exception 'V2 page commit returned no result' using errcode = 'XX000';
  end if;
  return v_processed;
end;
$function$;

revoke all on function public.market_commit_sync_page_v2(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) from public, anon, authenticated;
revoke all on function public.market_upsert_commodities_v2(jsonb)
  from public, anon, authenticated;
revoke all on function public.market_upsert_locations_v2(jsonb)
  from public, anon, authenticated;
revoke all on function public.market_commit_sync_page(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) from public, anon, authenticated;

grant execute on function public.market_commit_sync_page_v2(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) to service_role;
grant execute on function public.market_upsert_commodities_v2(jsonb) to service_role;
grant execute on function public.market_upsert_locations_v2(jsonb) to service_role;
grant execute on function public.market_commit_sync_page(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) to service_role;

comment on function public.market_commit_sync_page_v2(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) is 'Lease-fenced atomic conditional page commit. processed_candidates preserves legacy records_upserted semantics; mutation counters classify inserts, material updates, and unchanged candidates.';
comment on function public.market_commit_sync_page(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) is 'Backward-compatible integer-returning wrapper for market_commit_sync_page_v2; returns committed valid unique candidates.';
comment on function public.market_upsert_commodities_v2(jsonb)
  is 'Conditional commodity upsert that returns IDs for all requested normalized keys.';
comment on function public.market_upsert_locations_v2(jsonb)
  is 'Conditional location upsert that returns IDs for all requested location keys.';

notify pgrst, 'reload schema';

commit;
