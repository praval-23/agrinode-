-- DRAFT ONLY: run after 002_market_intelligence.sql in a temporary Supabase project.
-- Confirm the project reference in the Dashboard before running this script.
-- Fixtures are synthetic. The transaction is rolled back; the migration remains installed.

begin;

do $validation$
declare
  v_count integer;
begin
  select count(*)
  into v_count
  from pg_catalog.pg_class rel
  join pg_catalog.pg_namespace ns on ns.oid = rel.relnamespace
  where ns.nspname = 'public'
    and rel.relkind = 'r'
    and rel.relname = any (array[
      'market_commodities',
      'market_commodity_aliases',
      'market_locations',
      'market_price_records',
      'market_sync_runs',
      'market_sync_state'
    ]);
  if v_count is distinct from 6 then
    raise exception 'Expected six market tables, found %', v_count;
  end if;

  select count(distinct proc.proname)
  into v_count
  from pg_catalog.pg_proc proc
  join pg_catalog.pg_namespace ns on ns.oid = proc.pronamespace
  where ns.nspname = 'public'
    and proc.proname = any (array[
      'market_claim_sync_lease',
      'market_begin_sync_run',
      'market_renew_sync_lease',
      'market_release_sync_lease',
      'market_commit_sync_page',
      'market_record_sync_page_failure',
      'market_database_usage',
      'market_prune_price_records',
      'market_prune_sync_runs'
    ]);
  if v_count is distinct from 9 then
    raise exception 'Expected nine market RPCs, found %', v_count;
  end if;

  if exists (
    select 1
    from (values
      ('market_commodities'),
      ('market_commodity_aliases'),
      ('market_locations'),
      ('market_price_records'),
      ('market_sync_runs'),
      ('market_sync_state')
    ) as required(table_name)
    where pg_catalog.has_table_privilege('anon', 'public.' || required.table_name, 'SELECT')
       or pg_catalog.has_table_privilege('authenticated', 'public.' || required.table_name, 'SELECT')
  ) then
    raise exception 'anon or authenticated has direct SELECT on a market table';
  end if;

  if pg_catalog.has_function_privilege(
       'anon',
       'public.market_claim_sync_lease(text,text,text,uuid,integer)'::regprocedure,
       'EXECUTE'
     )
     or pg_catalog.has_function_privilege(
       'authenticated',
       'public.market_claim_sync_lease(text,text,text,uuid,integer)'::regprocedure,
       'EXECUTE'
     ) then
    raise exception 'anon or authenticated can execute a market RPC';
  end if;

  if not pg_catalog.has_table_privilege('service_role', 'public.market_price_records', 'SELECT')
     or pg_catalog.has_table_privilege('service_role', 'public.market_price_records', 'INSERT')
     or not pg_catalog.has_table_privilege('service_role', 'public.market_sync_runs', 'INSERT')
     or pg_catalog.has_table_privilege('service_role', 'public.market_sync_runs', 'UPDATE')
     or exists (
       select 1
       from pg_catalog.pg_proc proc
       join pg_catalog.pg_namespace ns on ns.oid = proc.pronamespace
       where ns.nspname = 'public'
         and proc.proname = any (array[
           'market_claim_sync_lease',
           'market_begin_sync_run',
           'market_renew_sync_lease',
           'market_release_sync_lease',
           'market_commit_sync_page',
           'market_record_sync_page_failure',
           'market_database_usage',
           'market_prune_price_records',
           'market_prune_sync_runs'
         ])
         and not pg_catalog.has_function_privilege('service_role', proc.oid, 'EXECUTE')
     ) then
    raise exception 'service_role grants do not match the backend-only contract';
  end if;

  raise notice 'PASS: six tables, nine RPCs, and service-role grants';
end;
$validation$;

set local role anon;
do $validation$
begin
  begin
    perform count(*) from public.market_price_records;
    raise exception 'anon unexpectedly read market_price_records';
  exception when insufficient_privilege then
    null;
  end;
  begin
    perform public.market_claim_sync_lease(
      '__market_validation_denied__', 'state', 'Validation State A', gen_random_uuid(), 30
    );
    raise exception 'anon unexpectedly executed a market RPC';
  exception when insufficient_privilege then
    null;
  end;
  raise notice 'PASS: anonymous access rejected';
end;
$validation$;
reset role;

set local role authenticated;
do $validation$
begin
  begin
    perform count(*) from public.market_price_records;
    raise exception 'authenticated unexpectedly read market_price_records';
  exception when insufficient_privilege then
    null;
  end;
  begin
    perform public.market_claim_sync_lease(
      '__market_validation_denied__', 'state', 'Validation State A', gen_random_uuid(), 30
    );
    raise exception 'authenticated unexpectedly executed a market RPC';
  exception when insufficient_privilege then
    null;
  end;
  raise notice 'PASS: authenticated access rejected';
end;
$validation$;
reset role;

create temp table market_validation_unrelated_sentinel (keep_row boolean not null);
insert into market_validation_unrelated_sentinel values (true);

insert into public.market_commodities (id, canonical_name, normalized_name)
values
  ('10000000-0000-4000-8000-000000000001', 'Synthetic Validation Commodity A', 'synthetic-validation-a'),
  ('10000000-0000-4000-8000-000000000002', 'Synthetic Validation Commodity B', 'synthetic-validation-b');

insert into public.market_commodity_aliases (
  commodity_id, alias, normalized_alias, is_verified, source
)
values (
  '10000000-0000-4000-8000-000000000001',
  'Synthetic Validation Alias',
  'synthetic-validation-alias',
  false,
  'validation-only'
);

insert into public.market_locations (
  id, location_key, market_name, normalized_market_name,
  district, normalized_district, state, normalized_state, source
)
values
  (
    '20000000-0000-4000-8000-000000000001',
    'validation-location-a', 'Synthetic Market A', 'synthetic market a',
    'Validation District A', 'validation district a',
    'Validation State A', 'validation state a', 'validation-only'
  ),
  (
    '20000000-0000-4000-8000-000000000002',
    'validation-location-b', 'Synthetic Market B', 'synthetic market b',
    'Validation District B', 'validation district b',
    'Validation State B', 'validation state b', 'validation-only'
  );

insert into public.market_sync_state (
  sync_key, scope, state_name, status, next_reporting_date
)
values (
  '__market_validation_catchup__',
  'state',
  'Validation State A',
  'succeeded',
  current_date - 10
);

set local role service_role;
do $validation$
declare
  v_generation bigint;
  v_competing_generation bigint;
  v_expected date := current_date - 7;
  v_cursor date;
  v_upserted integer;
  v_records jsonb;
  v_count integer;
begin
  v_generation := public.market_claim_sync_lease(
    '__market_validation_main__',
    'state',
    'Validation State A',
    '40000000-0000-4000-8000-000000000001',
    60
  );
  if v_generation is distinct from 1 then
    raise exception 'Initial lease was not acquired';
  end if;

  insert into public.market_sync_runs (id, sync_key, scope, state_name, status)
  values (
    '30000000-0000-4000-8000-000000000001',
    '__market_validation_main__',
    'state',
    'Validation State A',
    'running'
  );

  if public.market_begin_sync_run(
    '__market_validation_main__',
    '40000000-0000-4000-8000-000000000001',
    v_generation,
    '30000000-0000-4000-8000-000000000001',
    current_date - 1
  ) is distinct from true then
    raise exception 'Initial run registration failed';
  end if;

  v_competing_generation := public.market_claim_sync_lease(
    '__market_validation_main__',
    'state',
    'Validation State A',
    '40000000-0000-4000-8000-000000000009',
    60
  );
  if v_competing_generation is not null then
    raise exception 'A second active lease was acquired for the same scope';
  end if;

  if not exists (
    select 1
    from public.market_sync_runs
    where id = '30000000-0000-4000-8000-000000000001'
      and required_from_date = current_date - 7
      and required_through_date = current_date - 1
  ) then
    raise exception 'Initial seven-day required range was not registered';
  end if;

  begin
    perform public.market_release_sync_lease(
      '__market_validation_main__',
      '40000000-0000-4000-8000-000000000001',
      v_generation,
      '30000000-0000-4000-8000-000000000001',
      'succeeded',
      null,
      null,
      null
    );
    raise exception 'Incomplete range unexpectedly succeeded';
  exception when sqlstate '55000' then
    null;
  end;

  begin
    perform public.market_commit_sync_page(
      '__market_validation_main__',
      '40000000-0000-4000-8000-000000000001',
      v_generation,
      '30000000-0000-4000-8000-000000000009',
      v_expected,
      0,
      0,
      0,
      0,
      0,
      '[]'::jsonb,
      v_expected + 1,
      0
    );
    raise exception 'Unregistered run unexpectedly committed a page';
  exception when sqlstate '22023' then
    null;
  end;

  if public.market_record_sync_page_failure(
    '__market_validation_main__',
    '40000000-0000-4000-8000-000000000001',
    v_generation,
    '30000000-0000-4000-8000-000000000009',
    'stale_run',
    'Must not be recorded'
  ) is distinct from false then
    raise exception 'Unregistered run unexpectedly logged a failure';
  end if;

  v_records := jsonb_build_array(
    jsonb_build_object(
      'commodity_id', '10000000-0000-4000-8000-000000000001',
      'market_location_id', '20000000-0000-4000-8000-000000000001',
      'variety', 'Synthetic Variety',
      'grade', null,
      'reporting_date', to_char(v_expected, 'YYYY-MM-DD'),
      'minimum_price', 90,
      'maximum_price', 110,
      'modal_price', 100,
      'original_unit', null,
      'unit_verified', false,
      'source', 'validation-only',
      'source_resource_id', 'synthetic-resource',
      'source_record_id', null,
      'observation_key', 'synthetic-same-dimensions',
      'source_record_key', 'synthetic-price-variant-a'
    ),
    jsonb_build_object(
      'commodity_id', '10000000-0000-4000-8000-000000000001',
      'market_location_id', '20000000-0000-4000-8000-000000000001',
      'variety', 'Synthetic Variety',
      'grade', null,
      'reporting_date', to_char(v_expected, 'YYYY-MM-DD'),
      'minimum_price', 91,
      'maximum_price', 111,
      'modal_price', 101,
      'original_unit', null,
      'unit_verified', false,
      'source', 'validation-only',
      'source_resource_id', 'synthetic-resource',
      'source_record_id', null,
      'observation_key', 'synthetic-same-dimensions',
      'source_record_key', 'synthetic-price-variant-b'
    )
  );

  v_upserted := public.market_commit_sync_page(
    '__market_validation_main__',
    '40000000-0000-4000-8000-000000000001',
    v_generation,
    '30000000-0000-4000-8000-000000000001',
    v_expected,
    0,
    3,
    3,
    0,
    1,
    v_records,
    v_expected + 1,
    0
  );
  if v_upserted is distinct from 2 then
    raise exception 'Expected two distinct price variants, got %', v_upserted;
  end if;

  select count(*)
  into v_count
  from public.market_price_records
  where source_resource_id = 'synthetic-resource'
    and observation_key = 'synthetic-same-dimensions';
  if v_count is distinct from 2 then
    raise exception 'Different price variants were not both preserved';
  end if;

  if not exists (
    select 1
    from public.market_sync_runs
    where id = '30000000-0000-4000-8000-000000000001'
      and records_received = 3
      and records_upserted = 2
      and records_deduplicated = 1
      and records_rejected = 0
      and from_reporting_date = v_expected
      and through_reporting_date = v_expected
  ) then
    raise exception 'Page counters or stored-observation dates are inaccurate';
  end if;

  begin
    perform public.market_commit_sync_page(
      '__market_validation_main__',
      '40000000-0000-4000-8000-000000000001',
      v_generation,
      '30000000-0000-4000-8000-000000000001',
      v_expected,
      0,
      3,
      3,
      0,
      1,
      v_records,
      v_expected + 1,
      0
    );
    raise exception 'Repeated page unexpectedly committed';
  exception when sqlstate '55000' then
    null;
  end;

  select next_reporting_date
  into v_cursor
  from public.market_sync_state
  where sync_key = '__market_validation_main__';
  if v_cursor is distinct from v_expected + 1 then
    raise exception 'Repeated page changed the cursor';
  end if;

  begin
    perform public.market_commit_sync_page(
      '__market_validation_main__',
      '40000000-0000-4000-8000-000000000001',
      v_generation,
      '30000000-0000-4000-8000-000000000001',
      v_cursor,
      0,
      1,
      1,
      0,
      0,
      jsonb_build_array(jsonb_build_object(
        'commodity_id', '10000000-0000-4000-8000-000000000001',
        'market_location_id', '20000000-0000-4000-8000-000000000002',
        'variety', 'Synthetic Variety',
        'reporting_date', to_char(v_cursor, 'YYYY-MM-DD'),
        'minimum_price', 1,
        'maximum_price', 2,
        'modal_price', 1,
        'unit_verified', false,
        'source', 'validation-only',
        'source_resource_id', 'synthetic-resource',
        'observation_key', 'wrong-state',
        'source_record_key', 'synthetic-wrong-state'
      )),
      v_cursor + 1,
      0
    );
    raise exception 'Wrong-state page unexpectedly committed';
  exception when sqlstate '22023' then
    null;
  end;

  begin
    perform public.market_commit_sync_page(
      '__market_validation_main__',
      '40000000-0000-4000-8000-000000000001',
      v_generation,
      '30000000-0000-4000-8000-000000000001',
      v_cursor,
      0,
      1,
      1,
      0,
      0,
      jsonb_build_array(jsonb_build_object(
        'commodity_id', '10000000-0000-4000-8000-000000000001',
        'market_location_id', '20000000-0000-4000-8000-000000000001',
        'variety', 'Synthetic Variety',
        'reporting_date', to_char(v_cursor + 1, 'YYYY-MM-DD'),
        'minimum_price', 1,
        'maximum_price', 2,
        'modal_price', 1,
        'unit_verified', false,
        'source', 'validation-only',
        'source_resource_id', 'synthetic-resource',
        'observation_key', 'wrong-date',
        'source_record_key', 'synthetic-wrong-date'
      )),
      v_cursor + 1,
      0
    );
    raise exception 'Wrong-date page unexpectedly committed';
  exception when sqlstate '22023' then
    null;
  end;

  begin
    perform public.market_commit_sync_page(
      '__market_validation_main__',
      '40000000-0000-4000-8000-000000000001',
      v_generation,
      '30000000-0000-4000-8000-000000000001',
      v_cursor,
      0,
      2,
      2,
      0,
      0,
      jsonb_build_array(
        jsonb_build_object(
          'commodity_id', '10000000-0000-4000-8000-000000000001',
          'market_location_id', '20000000-0000-4000-8000-000000000001',
          'variety', 'Synthetic Variety',
          'reporting_date', to_char(v_cursor, 'YYYY-MM-DD'),
          'minimum_price', 1,
          'maximum_price', 2,
          'modal_price', 1,
          'unit_verified', false,
          'source', 'validation-only',
          'source_resource_id', 'synthetic-atomic-resource',
          'observation_key', 'synthetic-atomic',
          'source_record_key', 'synthetic-atomic-valid'
        ),
        jsonb_build_object(
          'commodity_id', '99999999-0000-4000-8000-000000000099',
          'market_location_id', '20000000-0000-4000-8000-000000000001',
          'variety', 'Synthetic Variety',
          'reporting_date', to_char(v_cursor, 'YYYY-MM-DD'),
          'minimum_price', 1,
          'maximum_price', 2,
          'modal_price', 1,
          'unit_verified', false,
          'source', 'validation-only',
          'source_resource_id', 'synthetic-atomic-resource',
          'observation_key', 'synthetic-atomic',
          'source_record_key', 'synthetic-atomic-invalid-fk'
        )
      ),
      v_cursor + 1,
      0
    );
    raise exception 'Invalid-FK page unexpectedly committed';
  exception when foreign_key_violation then
    null;
  end;

  if exists (
    select 1
    from public.market_price_records
    where source_record_key = 'synthetic-atomic-valid'
  ) or not exists (
    select 1
    from public.market_sync_state
    where sync_key = '__market_validation_main__'
      and next_reporting_date = v_cursor
      and next_offset = 0
  ) then
    raise exception 'Page write was not atomic';
  end if;

  perform public.market_commit_sync_page(
    '__market_validation_main__',
    '40000000-0000-4000-8000-000000000001',
    v_generation,
    '30000000-0000-4000-8000-000000000001',
    v_cursor,
    0,
    0,
    0,
    0,
    0,
    '[]'::jsonb,
    v_cursor + 1,
    0
  );

  if not exists (
    select 1
    from public.market_sync_state
    where sync_key = '__market_validation_main__'
      and latest_reporting_date = v_expected
      and next_reporting_date = v_cursor + 1
  ) then
    raise exception 'Empty page incorrectly changed freshness or failed to advance its cursor';
  end if;

  v_cursor := v_cursor + 1;
  while v_cursor <= current_date - 1 loop
    perform public.market_commit_sync_page(
      '__market_validation_main__',
      '40000000-0000-4000-8000-000000000001',
      v_generation,
      '30000000-0000-4000-8000-000000000001',
      v_cursor,
      0,
      0,
      0,
      0,
      0,
      '[]'::jsonb,
      v_cursor + 1,
      0
    );
    v_cursor := v_cursor + 1;
  end loop;

  if public.market_release_sync_lease(
    '__market_validation_main__',
    '40000000-0000-4000-8000-000000000001',
    v_generation,
    '30000000-0000-4000-8000-000000000001',
    'succeeded',
    null,
    null,
    null
  ) is distinct from true then
    raise exception 'Completed run did not release successfully';
  end if;

  if not exists (
    select 1
    from public.market_sync_runs
    where id = '30000000-0000-4000-8000-000000000001'
      and status = 'succeeded'
      and required_through_date = current_date - 1
  ) then
    raise exception 'Completed range was not recorded as succeeded';
  end if;

  raise notice 'PASS: run fencing, distinct price variants, cursor rejection, scope/date validation, atomic writes, empty pages, and complete-range success';
end;
$validation$;
reset role;

do $validation$
declare
  v_generation bigint;
  v_cursor date;
  v_size bigint;
  v_warning bigint;
  v_pause bigint;
begin
  begin
    insert into public.market_price_records (
      commodity_id, market_location_id, variety, reporting_date,
      minimum_price, maximum_price, modal_price, original_unit,
      unit_verified, source, source_resource_id, observation_key, source_record_key
    )
    values (
      '10000000-0000-4000-8000-000000000001',
      '20000000-0000-4000-8000-000000000001',
      'Synthetic Variety',
      current_date - 7,
      90, 110, 100, null, false,
      'validation-only', 'synthetic-resource',
      'synthetic-same-dimensions', 'synthetic-price-variant-a'
    );
    raise exception 'Exact duplicate source key unexpectedly inserted';
  exception when unique_violation then
    null;
  end;

  v_generation := public.market_claim_sync_lease(
    '__market_validation_main__',
    'state',
    'Validation State A',
    '40000000-0000-4000-8000-000000000002',
    60
  );
  if v_generation is distinct from 2 then
    raise exception 'Successful state did not permit a new lease';
  end if;

  select next_reporting_date
  into v_cursor
  from public.market_sync_state
  where sync_key = '__market_validation_main__';
  if v_cursor is distinct from current_date - 3 then
    raise exception 'Successful incremental sync did not replay the three-day late-reporting lookback';
  end if;

  select size_bytes, warning_threshold_bytes, ingestion_pause_threshold_bytes
  into v_size, v_warning, v_pause
  from public.market_database_usage();
  if v_size is null or v_size < 0
     or v_warning is distinct from 350000000
     or v_pause is distinct from 400000000 then
    raise exception 'Database-size monitoring returned invalid values';
  end if;

  v_generation := public.market_claim_sync_lease(
    '__market_validation_catchup__',
    'state',
    'Validation State A',
    '40000000-0000-4000-8000-000000000003',
    60
  );
  if v_generation is distinct from 1 then
    raise exception 'Missed-day catch-up lease was not acquired';
  end if;

  select next_reporting_date
  into v_cursor
  from public.market_sync_state
  where sync_key = '__market_validation_catchup__';
  if v_cursor is distinct from current_date - 10 then
    raise exception 'Incremental sync skipped an older unprocessed date';
  end if;

  raise notice 'PASS: idempotency, late-reporting lookback, missed-day catch-up, and database-size thresholds';
end;
$validation$;

set local role service_role;
do $validation$
declare
  v_generation bigint;
  v_run_id constant uuid := '30000000-0000-4000-8000-000000000004';
  v_expected date := current_date - 7;
  v_latest date;
  v_from date;
  v_through date;
  v_ok boolean;
begin
  v_generation := public.market_claim_sync_lease(
    '__market_validation_empty__',
    'state',
    'Validation State A',
    '40000000-0000-4000-8000-000000000004',
    60
  );
  if v_generation is null then
    raise exception 'Empty-page lease was not acquired';
  end if;

  insert into public.market_sync_runs (id, sync_key, scope, state_name, status)
  values (v_run_id, '__market_validation_empty__', 'state', 'Validation State A', 'running');

  if public.market_begin_sync_run(
    '__market_validation_empty__',
    '40000000-0000-4000-8000-000000000004',
    v_generation,
    v_run_id,
    current_date - 1
  ) is distinct from true then
    raise exception 'Empty-page run registration failed';
  end if;

  perform public.market_commit_sync_page(
    '__market_validation_empty__',
    '40000000-0000-4000-8000-000000000004',
    v_generation,
    v_run_id,
    v_expected,
    0,
    0,
    0,
    0,
    0,
    '[]'::jsonb,
    v_expected + 1,
    0
  );

  select latest_reporting_date
  into v_latest
  from public.market_sync_state
  where sync_key = '__market_validation_empty__';

  select from_reporting_date, through_reporting_date
  into v_from, v_through
  from public.market_sync_runs
  where id = v_run_id;

  if v_latest is not null or v_from is not null or v_through is not null then
    raise exception 'Empty page incorrectly advanced stored-observation freshness';
  end if;

  begin
    v_ok := public.market_release_sync_lease(
      '__market_validation_empty__',
      '40000000-0000-4000-8000-000000000004',
      v_generation,
      v_run_id,
      'succeeded',
      null,
      null,
      null
    );
    if coalesce(v_ok, false) then
      raise exception 'Incomplete empty run unexpectedly succeeded';
    end if;
    raise exception 'Incomplete empty run was not rejected';
  exception when sqlstate '55000' then
    null;
  end;

  if public.market_release_sync_lease(
    '__market_validation_empty__',
    '40000000-0000-4000-8000-000000000004',
    v_generation,
    v_run_id,
    'partial',
    'validation_partial',
    'Synthetic validation stopped before the required date range',
    clock_timestamp() + interval '1 hour'
  ) is distinct from true then
    raise exception 'Partial run did not release its lease';
  end if;

  raise notice 'PASS: empty-page freshness is unchanged; partial coverage cannot succeed';
end;
$validation$;
reset role;

set local role service_role;
do $validation$
declare
  v_generation bigint;
  v_run_id constant uuid := '30000000-0000-4000-8000-000000000005';
  v_expected date := current_date - 7;
  v_cursor date;
  v_latest date;
  v_rejected integer;
  v_ok boolean;
begin
  v_generation := public.market_claim_sync_lease(
    '__market_validation_rejected__',
    'state',
    'Validation State A',
    '40000000-0000-4000-8000-000000000005',
    60
  );
  if v_generation is null then
    raise exception 'Rejected-page lease was not acquired';
  end if;

  insert into public.market_sync_runs (id, sync_key, scope, state_name, status)
  values (v_run_id, '__market_validation_rejected__', 'state', 'Validation State A', 'running');

  if public.market_begin_sync_run(
    '__market_validation_rejected__',
    '40000000-0000-4000-8000-000000000005',
    v_generation,
    v_run_id,
    current_date - 1
  ) is distinct from true then
    raise exception 'Rejected-page run registration failed';
  end if;

  perform public.market_commit_sync_page(
    '__market_validation_rejected__',
    '40000000-0000-4000-8000-000000000005',
    v_generation,
    v_run_id,
    v_expected,
    0,
    1,
    1,
    1,
    0,
    '[]'::jsonb,
    v_expected + 1,
    0
  );

  select next_reporting_date, latest_reporting_date
  into v_cursor, v_latest
  from public.market_sync_state
  where sync_key = '__market_validation_rejected__';

  select records_rejected
  into v_rejected
  from public.market_sync_runs
  where id = v_run_id;

  if v_cursor is distinct from v_expected
     or v_latest is not null
     or v_rejected is distinct from 1 then
    raise exception 'Rejected page advanced coverage or freshness incorrectly';
  end if;

  begin
    v_ok := public.market_release_sync_lease(
      '__market_validation_rejected__',
      '40000000-0000-4000-8000-000000000005',
      v_generation,
      v_run_id,
      'succeeded',
      null,
      null,
      null
    );
    if coalesce(v_ok, false) then
      raise exception 'Entirely rejected run unexpectedly succeeded';
    end if;
    raise exception 'Entirely rejected run was not rejected';
  exception when sqlstate '55000' then
    null;
  end;

  if public.market_release_sync_lease(
    '__market_validation_rejected__',
    '40000000-0000-4000-8000-000000000005',
    v_generation,
    v_run_id,
    'partial',
    'validation_rejected',
    'Synthetic row rejected during validation',
    clock_timestamp() + interval '1 hour'
  ) is distinct from true then
    raise exception 'Rejected run did not release as partial';
  end if;

  raise notice 'PASS: rejected pages retain the cursor and cannot claim successful coverage';
end;
$validation$;
reset role;

set local role service_role;
do $validation$
declare
  v_generation bigint;
  v_run_id constant uuid := '30000000-0000-4000-8000-000000000006';
  v_ok boolean;
begin
  v_generation := public.market_claim_sync_lease(
    '__market_validation_lease__',
    'state',
    'Validation State A',
    '40000000-0000-4000-8000-000000000006',
    60
  );
  if v_generation is distinct from 1 then
    raise exception 'Lease recovery fixture did not acquire its first lease';
  end if;

  insert into public.market_sync_runs (id, sync_key, scope, state_name, status)
  values (v_run_id, '__market_validation_lease__', 'state', 'Validation State A', 'running');

  if public.market_begin_sync_run(
    '__market_validation_lease__',
    '40000000-0000-4000-8000-000000000006',
    v_generation,
    v_run_id,
    current_date - 1
  ) is distinct from true then
    raise exception 'Lease recovery run registration failed';
  end if;

  v_ok := public.market_record_sync_page_failure(
    '__market_validation_lease__',
    '40000000-0000-4000-8000-000000000006',
    v_generation,
    v_run_id,
    'synthetic_upstream_error',
    'Synthetic validation failure'
  );
  if v_ok is distinct from true then
    raise exception 'Current registered run failure was not recorded';
  end if;

  raise notice 'PASS: failure logging is fenced to the registered run';
end;
$validation$;
reset role;

update public.market_sync_state
set lease_expires_at = clock_timestamp() - interval '1 second'
where sync_key = '__market_validation_lease__';

set local role service_role;
do $validation$
declare
  v_generation bigint;
  v_retry_generation bigint;
  v_run_id constant uuid := '30000000-0000-4000-8000-000000000007';
  v_run_status text;
begin
  v_generation := public.market_claim_sync_lease(
    '__market_validation_lease__',
    'state',
    'Validation State A',
    '40000000-0000-4000-8000-000000000007',
    60
  );
  if v_generation is distinct from 2 then
    raise exception 'Expired lease was not reclaimed with a new generation';
  end if;

  select status
  into v_run_status
  from public.market_sync_runs
  where id = '30000000-0000-4000-8000-000000000006';
  if v_run_status is distinct from 'partial' then
    raise exception 'Expired run was not closed as partial during recovery';
  end if;

  if public.market_renew_sync_lease(
    '__market_validation_lease__',
    '40000000-0000-4000-8000-000000000006',
    1,
    60
  ) is distinct from false then
    raise exception 'Stale lease generation unexpectedly renewed';
  end if;

  if public.market_record_sync_page_failure(
    '__market_validation_lease__',
    '40000000-0000-4000-8000-000000000006',
    1,
    '30000000-0000-4000-8000-000000000006',
    'stale_error',
    'Must not be recorded'
  ) is distinct from false then
    raise exception 'Stale run unexpectedly recorded a failure';
  end if;

  insert into public.market_sync_runs (id, sync_key, scope, state_name, status)
  values (v_run_id, '__market_validation_lease__', 'state', 'Validation State A', 'running');

  if public.market_begin_sync_run(
    '__market_validation_lease__',
    '40000000-0000-4000-8000-000000000007',
    v_generation,
    v_run_id,
    current_date - 1
  ) is distinct from true then
    raise exception 'Recovered run did not become the registered run';
  end if;

  if public.market_release_sync_lease(
    '__market_validation_lease__',
    '40000000-0000-4000-8000-000000000006',
    1,
    '30000000-0000-4000-8000-000000000006',
    'succeeded',
    null,
    null,
    null
  ) is distinct from false then
    raise exception 'Expired worker unexpectedly completed its stale run';
  end if;

  if public.market_release_sync_lease(
    '__market_validation_lease__',
    '40000000-0000-4000-8000-000000000007',
    v_generation,
    v_run_id,
    'backoff',
    'synthetic_backoff',
    'Synthetic backoff test',
    clock_timestamp() + interval '1 day'
  ) is distinct from true then
    raise exception 'Backoff run did not release';
  end if;

  v_retry_generation := public.market_claim_sync_lease(
    '__market_validation_lease__',
    'state',
    'Validation State A',
    '40000000-0000-4000-8000-000000000008',
    60
  );
  if v_retry_generation is not null then
    raise exception 'Lease was acquired before next_attempt_at';
  end if;

  select lease_generation
  into v_retry_generation
  from public.market_sync_state
  where sync_key = '__market_validation_lease__';
  if v_retry_generation is distinct from 2 then
    raise exception 'Early retry changed the lease generation';
  end if;

  raise notice 'PASS: lease expiry recovery, fencing, and retry backoff';
end;
$validation$;
reset role;

update public.market_sync_state
set next_attempt_at = clock_timestamp() - interval '1 second'
where sync_key = '__market_validation_lease__';

set local role service_role;
do $validation$
declare
  v_generation bigint;
  v_cursor date;
begin
  v_generation := public.market_claim_sync_lease(
    '__market_validation_lease__',
    'state',
    'Validation State A',
    '40000000-0000-4000-8000-000000000008',
    60
  );
  if v_generation is distinct from 3 then
    raise exception 'Due backoff did not permit a new lease';
  end if;

  select next_reporting_date
  into v_cursor
  from public.market_sync_state
  where sync_key = '__market_validation_lease__';
  if v_cursor is distinct from current_date - 7 then
    raise exception 'Backoff retry skipped its unprocessed cursor';
  end if;

  raise notice 'PASS: due backoff resumes the saved cursor';
end;
$validation$;
reset role;

insert into public.market_price_records (
  commodity_id, market_location_id, variety, reporting_date,
  minimum_price, maximum_price, modal_price, original_unit,
  unit_verified, source, source_resource_id, source_record_id,
  observation_key, source_record_key
)
values
  (
    '10000000-0000-4000-8000-000000000001',
    '20000000-0000-4000-8000-000000000001',
    'Retention Series',
    current_date - 31,
    1, 2, 1, null, false,
    'validation-only', 'synthetic-retention-resource', null,
    'synthetic-retention-series', 'synthetic-retention-old'
  ),
  (
    '10000000-0000-4000-8000-000000000001',
    '20000000-0000-4000-8000-000000000001',
    'Retention Series',
    current_date - 1,
    2, 3, 2, null, false,
    'validation-only', 'synthetic-retention-resource', null,
    'synthetic-retention-series', 'synthetic-retention-new'
  ),
  (
    '10000000-0000-4000-8000-000000000001',
    '20000000-0000-4000-8000-000000000001',
    'Only Old Observation',
    current_date - 35,
    3, 4, 3, null, false,
    'validation-only', 'synthetic-retention-resource', null,
    'synthetic-only-old-series', 'synthetic-only-old'
  );

insert into public.market_sync_runs (
  id, sync_key, scope, status, started_at, completed_at
)
values (
  '30000000-0000-4000-8000-000000000008',
  '__market_validation_log_retention__',
  'india',
  'failed',
  clock_timestamp() - interval '100 days',
  clock_timestamp() - interval '100 days'
);

insert into public.market_sync_runs (
  id, parent_run_id, sync_key, scope, status
)
values (
  '30000000-0000-4000-8000-000000000009',
  '30000000-0000-4000-8000-000000000008',
  '__market_validation_log_retention__',
  'india',
  'running'
);

insert into public.market_price_records (
  commodity_id, market_location_id, last_sync_run_id, variety, reporting_date,
  minimum_price, maximum_price, modal_price, original_unit, unit_verified,
  source, source_resource_id, source_record_id, observation_key, source_record_key
)
values (
  '10000000-0000-4000-8000-000000000001',
  '20000000-0000-4000-8000-000000000001',
  '30000000-0000-4000-8000-000000000008',
  'Log Reference Series',
  current_date - 1,
  4, 5, 4, null, false,
  'validation-only',
  'synthetic-log-reference-resource',
  null,
  'synthetic-log-reference',
  'synthetic-log-reference-row'
);

set local role service_role;
do $validation$
declare
  v_deleted bigint;
  v_deleted_runs integer;
begin
  v_deleted := public.market_prune_price_records();
  if v_deleted is null or v_deleted < 1 then
    raise exception 'Price retention did not remove the eligible old observation';
  end if;

  v_deleted_runs := public.market_prune_sync_runs();
  if v_deleted_runs is null or v_deleted_runs < 1 then
    raise exception 'Sync-run retention did not remove the eligible old log';
  end if;

  raise notice 'PASS: bounded manual market-only retention executed';
end;
$validation$;
reset role;

do $validation$
declare
  v_bad_order integer;
begin
  if exists (
    select 1 from public.market_price_records
    where source_record_key = 'synthetic-retention-old'
  ) or not exists (
    select 1 from public.market_price_records
    where source_record_key = 'synthetic-retention-new'
  ) or not exists (
    select 1 from public.market_price_records
    where source_record_key = 'synthetic-only-old'
  ) then
    raise exception 'Price retention failed to preserve the newest or sole observation';
  end if;

  if not exists (select 1 from market_validation_unrelated_sentinel where keep_row)
     or not exists (
       select 1 from public.market_sync_runs
       where id = '30000000-0000-4000-8000-000000000001'
     )
     or exists (
       select 1 from public.market_price_records
       where source_record_key = 'synthetic-log-reference-row'
         and last_sync_run_id is not null
     )
     or not exists (
       select 1 from public.market_sync_runs
       where id = '30000000-0000-4000-8000-000000000009'
         and parent_run_id is null
     ) then
    raise exception 'Retention affected unrelated data or broke run foreign-key references';
  end if;

  with drop_order(table_name, drop_rank) as (
    values
      ('market_sync_state', 1),
      ('market_price_records', 2),
      ('market_sync_runs', 3),
      ('market_locations', 4),
      ('market_commodity_aliases', 5),
      ('market_commodities', 6)
  )
  select count(*)
  into v_bad_order
  from pg_catalog.pg_constraint constraint_row
  join pg_catalog.pg_class child on child.oid = constraint_row.conrelid
  join pg_catalog.pg_namespace child_ns on child_ns.oid = child.relnamespace
  join pg_catalog.pg_class parent on parent.oid = constraint_row.confrelid
  join pg_catalog.pg_namespace parent_ns on parent_ns.oid = parent.relnamespace
  join drop_order child_order on child_order.table_name = child.relname
  join drop_order parent_order on parent_order.table_name = parent.relname
  where constraint_row.contype = 'f'
    and child_ns.nspname = 'public'
    and parent_ns.nspname = 'public'
    and child.oid <> parent.oid
    and child_order.drop_rank >= parent_order.drop_rank;

  if v_bad_order <> 0 then
    raise exception 'Rollback table order violates a foreign-key dependency';
  end if;

  raise notice 'PASS: retention preserves latest/sole observations, unrelated data, run references, and rollback dependency order';
end;
$validation$;

select
  'PASS'::text as validation_status,
  12 as assertion_groups,
  'All assertion blocks completed; any failed assertion aborts before this result.'::text as detail;

rollback;
