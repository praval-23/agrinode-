-- Transaction-wrapped behavioral validation for migration 003.
-- Run only against the approved temporary project after applying migration 003.
-- All synthetic rows and state changes are rolled back.

begin;
set local statement_timeout = '30s';
set local lock_timeout = '5s';

do $preflight$
begin
  if not pg_catalog.has_table_privilege(
    current_user, 'public.market_sync_replay_windows', 'SELECT'
  ) then
    raise exception 'Run behavioral validation as a database role that can inspect replay metadata';
  end if;

  if exists (select 1 from public.market_sync_replay_windows)
    or exists (
      select 1 from public.market_sync_state as state
      where state.sync_key like 'test:market-replay:%'
    )
    or exists (
      select 1 from public.market_sync_runs as run
      where run.sync_key like 'test:market-replay:%'
    ) then
    raise exception 'Behavioral validation requires an unused replay namespace';
  end if;

  if exists (
    select 1 from public.market_commodities as commodity
    where commodity.id = '7e100000-0000-4000-8000-000000000001'
      or commodity.normalized_name = 'replay-validation-commodity'
  ) or exists (
    select 1 from public.market_locations as location
    where location.id = '7e200000-0000-4000-8000-000000000001'
      or location.location_key = 'replay-validation-location'
  ) or exists (
    select 1 from public.market_price_records as price
    where price.source_resource_id = 'replay-validation-resource'
  ) then
    raise exception 'Behavioral validation synthetic markers already exist';
  end if;
end;
$preflight$;

set local role service_role;

do $behavior$
declare
  v_today date;
  v_start date;
  v_through date;
  v_replay_id uuid := gen_random_uuid();
  v_sync_key text;
  v_owner uuid := gen_random_uuid();
  v_other_owner uuid := gen_random_uuid();
  v_generation bigint;
  v_other_generation bigint;
  v_replay_run uuid := gen_random_uuid();
  v_generic_run uuid := gen_random_uuid();
  v_normal_run uuid := gen_random_uuid();
  v_normal_owner uuid := gen_random_uuid();
  v_initialized boolean;
  v_rejected boolean;
  v_ok boolean;
  v_upserted integer;
  v_price_records jsonb;
  v_normal_date date;
  v_state_hash_before text;
  v_state_hash_after text;
  v_runs_hash_before text;
  v_runs_hash_after text;
  v_prices_hash_before text;
  v_prices_hash_after text;
  v_commodities_hash_before text;
  v_commodities_hash_after text;
  v_aliases_hash_before text;
  v_aliases_hash_after text;
  v_locations_hash_before text;
  v_locations_hash_after text;
  v_count integer;
begin
  v_today := (pg_catalog.clock_timestamp() at time zone 'Asia/Kolkata')::date;
  v_start := v_today - 1;
  v_through := v_start;
  v_sync_key := 'test:market-replay:' || v_replay_id::text;

  select pg_catalog.md5(pg_catalog.to_jsonb(state)::text)
  into v_state_hash_before
  from public.market_sync_state as state
  where state.sync_key = 'state:karnataka';
  if not found then
    raise exception 'Original state:karnataka cursor is missing';
  end if;

  select pg_catalog.md5(coalesce(pg_catalog.string_agg(
    pg_catalog.md5(pg_catalog.to_jsonb(run)::text), '' order by run.id::text
  ), ''))
  into v_runs_hash_before
  from public.market_sync_runs as run
  where run.sync_key = 'state:karnataka';

  select pg_catalog.md5(coalesce(pg_catalog.string_agg(
    pg_catalog.md5(pg_catalog.to_jsonb(item)::text), '' order by item.id::text
  ), ''))
  into v_prices_hash_before
  from public.market_price_records as item
  where item.source_resource_id <> 'replay-validation-resource';

  select pg_catalog.md5(coalesce(pg_catalog.string_agg(
    pg_catalog.md5(pg_catalog.to_jsonb(item)::text), '' order by item.id::text
  ), ''))
  into v_commodities_hash_before
  from public.market_commodities as item
  where item.normalized_name <> 'replay-validation-commodity';

  select pg_catalog.md5(coalesce(pg_catalog.string_agg(
    pg_catalog.md5(pg_catalog.to_jsonb(item)::text), '' order by item.id::text
  ), ''))
  into v_aliases_hash_before
  from public.market_commodity_aliases as item;

  select pg_catalog.md5(coalesce(pg_catalog.string_agg(
    pg_catalog.md5(pg_catalog.to_jsonb(item)::text), '' order by item.id::text
  ), ''))
  into v_locations_hash_before
  from public.market_locations as item
  where item.location_key <> 'replay-validation-location';

  insert into public.market_commodities (id, canonical_name, normalized_name)
  values (
    '7e100000-0000-4000-8000-000000000001',
    'Replay Validation Commodity',
    'replay-validation-commodity'
  );
  insert into public.market_locations (
    id, location_key, market_name, normalized_market_name,
    district, normalized_district, state, normalized_state, source
  )
  values (
    '7e200000-0000-4000-8000-000000000001',
    'replay-validation-location',
    'Replay Validation Market',
    'replay validation market',
    'Replay Validation District',
    'replay validation district',
    'Karnataka',
    'karnataka',
    'validation-only'
  );

  select result.initialized
  into v_initialized
  from public.market_initialize_historical_replay(v_replay_id, v_start, v_through) as result;
  if v_initialized is distinct from true then
    raise exception 'New replay identifier did not initialize';
  end if;

  select result.initialized
  into v_initialized
  from public.market_initialize_historical_replay(v_replay_id, v_start, v_through) as result;
  if v_initialized is distinct from false then
    raise exception 'Same replay identifier and range did not resume';
  end if;

  v_rejected := false;
  begin
    perform result.initialized
    from public.market_initialize_historical_replay(
      v_replay_id, v_today - 2, v_today - 2
    ) as result;
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Existing replay identifier accepted a different date range';
  end if;

  v_rejected := false;
  begin
    perform result.initialized
    from public.market_initialize_historical_replay(gen_random_uuid(), v_start + 1, v_start) as result;
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Reversed replay range was accepted';
  end if;

  v_rejected := false;
  begin
    perform result.initialized
    from public.market_initialize_historical_replay(gen_random_uuid(), v_today, v_today) as result;
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Current or future reporting date was accepted';
  end if;

  v_rejected := false;
  begin
    perform result.initialized
    from public.market_initialize_historical_replay(
      gen_random_uuid(), v_today - 10, v_today - 3
    ) as result;
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Eight-day replay range was accepted';
  end if;

  v_rejected := false;
  begin
    perform public.market_claim_sync_lease(
      'test:market-replay:' || gen_random_uuid()::text,
      'state',
      'Karnataka',
      gen_random_uuid(),
      60
    );
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Generic lease claim accepted an unregistered replay key';
  end if;
  select count(*) into v_count
  from public.market_sync_state as state
  where state.sync_key like 'test:market-replay:%'
    and state.sync_key <> v_sync_key;
  if v_count <> 0 then
    raise exception 'Generic lease claim created unauthorized replay state';
  end if;

  v_generation := public.market_claim_historical_replay_lease(v_sync_key, v_owner, 120);
  if v_generation is null then
    raise exception 'Valid replay lease claim failed';
  end if;
  v_other_generation := public.market_claim_historical_replay_lease(
    v_sync_key, v_other_owner, 120
  );
  if v_other_generation is not null then
    raise exception 'Competing replay lease was acquired while the first lease was live';
  end if;

  select state.next_reporting_date
  into v_normal_date
  from public.market_sync_state as state
  where state.sync_key = v_sync_key;
  if v_normal_date is distinct from v_start then
    raise exception 'Replay lease claim changed the initial cursor';
  end if;

  insert into public.market_sync_runs (id, sync_key, scope, state_name, status)
  values (v_generic_run, v_sync_key, 'state', 'Karnataka', 'running');

  v_rejected := false;
  begin
    perform public.market_begin_sync_run(
      v_sync_key, v_owner, v_generation, v_generic_run, v_through
    );
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Generic run registration accepted a replay key';
  end if;

  insert into public.market_sync_runs (id, sync_key, scope, state_name, status)
  values (v_replay_run, v_sync_key, 'state', 'Karnataka', 'running');

  v_rejected := false;
  begin
    perform public.market_begin_historical_replay_run(
      v_sync_key, v_owner, v_generation, v_replay_run, v_start, v_through + 1
    );
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Dedicated replay run registration accepted a widened date range';
  end if;

  select public.market_begin_historical_replay_run(
    v_sync_key, v_owner, v_generation, v_replay_run, v_start, v_through
  ) into v_ok;
  if v_ok is distinct from true then
    raise exception 'Valid fenced replay run registration failed';
  end if;

  v_rejected := false;
  begin
    perform public.market_commit_sync_page(
      v_sync_key, v_owner, v_generation, v_replay_run,
      v_through + 1, 0, 0, 0, 0, 0, '[]'::jsonb, v_through + 2, 0
    );
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Commit outside the immutable replay window was accepted';
  end if;

  v_rejected := false;
  begin
    perform public.market_commit_sync_page(
      v_sync_key, v_owner, v_generation, v_replay_run,
      v_start, 0, 0, 0, 0, 0, '[]'::jsonb, v_start, 0
    );
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Replay cursor rewind was accepted';
  end if;

  v_rejected := false;
  begin
    perform public.market_commit_sync_page(
      v_sync_key, v_owner, v_generation, v_replay_run,
      v_start, 0, 0, 0, 0, 0, '[]'::jsonb, v_start + 2, 0
    );
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Replay cursor skipped a reporting date';
  end if;

  v_rejected := false;
  begin
    perform public.market_commit_sync_page(
      v_sync_key, v_owner, v_generation, v_replay_run,
      v_start, 1, 1, 0, 0, 0, '[]'::jsonb, v_start + 1, 0
    );
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Replay commit accepted a nonzero offset';
  end if;

  v_rejected := false;
  begin
    perform public.market_commit_sync_page(
      v_sync_key, v_owner, v_generation, v_replay_run,
      v_start, 0, 1001, 1000, 0, 1000, '[]'::jsonb, v_start, 1000
    );
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Replay commit accepted coverage exceeding the single-request limit';
  end if;

  v_rejected := false;
  begin
    perform public.market_commit_sync_page(
      v_sync_key, v_other_owner, v_generation, v_replay_run,
      v_start, 0, 0, 0, 0, 0, '[]'::jsonb, v_start + 1, 0
    );
  exception when sqlstate '55000' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Commit accepted a stale lease owner';
  end if;

  v_rejected := false;
  begin
    perform public.market_commit_sync_page(
      v_sync_key, v_owner, v_generation + 1, v_replay_run,
      v_start, 0, 0, 0, 0, 0, '[]'::jsonb, v_start + 1, 0
    );
  exception when sqlstate '55000' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Commit accepted a stale lease generation';
  end if;

  v_rejected := false;
  begin
    perform public.market_commit_sync_page(
      v_sync_key, v_owner, v_generation, gen_random_uuid(),
      v_start, 0, 0, 0, 0, 0, '[]'::jsonb, v_start + 1, 0
    );
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Commit accepted a stale or unregistered run identifier';
  end if;

  if public.market_renew_sync_lease(
    v_sync_key, v_other_owner, v_generation, 120
  ) is distinct from false then
    raise exception 'Lease renewal accepted a stale owner';
  end if;

  if public.market_record_sync_page_failure(
    v_sync_key, v_other_owner, v_generation, v_replay_run,
    'stale_owner', 'Synthetic stale-owner validation'
  ) is distinct from false then
    raise exception 'Failure recording accepted a stale owner';
  end if;

  v_rejected := false;
  begin
    perform public.market_release_sync_lease(
      v_sync_key, v_owner, v_generation, v_replay_run,
      'succeeded', null, null, null
    );
  exception when sqlstate '55000' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Replay was marked successful before its window was committed';
  end if;

  if public.market_release_sync_lease(
    v_sync_key, v_other_owner, v_generation, v_replay_run,
    'partial', 'stale_owner', 'Synthetic validation', null
  ) is distinct from false then
    raise exception 'Lease release accepted a stale owner';
  end if;
  if public.market_release_sync_lease(
    v_sync_key, v_owner, v_generation + 1, v_replay_run,
    'partial', 'stale_generation', 'Synthetic validation', null
  ) is distinct from false then
    raise exception 'Lease release accepted a stale generation';
  end if;
  if public.market_release_sync_lease(
    v_sync_key, v_owner, v_generation, gen_random_uuid(),
    'partial', 'stale_run', 'Synthetic validation', null
  ) is distinct from false then
    raise exception 'Lease release accepted a stale run identifier';
  end if;

  v_price_records := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object(
      'commodity_id', '7e100000-0000-4000-8000-000000000001',
      'market_location_id', '7e200000-0000-4000-8000-000000000001',
      'variety', 'Synthetic Replay Variety',
      'grade', null,
      'reporting_date', pg_catalog.to_char(v_start, 'YYYY-MM-DD'),
      'minimum_price', 90,
      'maximum_price', 110,
      'modal_price', 100,
      'original_unit', null,
      'unit_verified', false,
      'source', 'validation-only',
      'source_resource_id', 'replay-validation-resource',
      'source_record_id', 'replay-validation-source-row',
      'observation_key', 'replay-validation-observation',
      'source_record_key', 'replay-validation-source-key'
    )
  );

  v_upserted := public.market_commit_sync_page(
    v_sync_key, v_owner, v_generation, v_replay_run,
    v_start, 0, 1, 1, 0, 0, v_price_records, v_through + 1, 0
  );
  if v_upserted is distinct from 1 then
    raise exception 'Valid fenced replay commit did not upsert one synthetic observation';
  end if;

  select count(*) into v_count
  from public.market_price_records as price
  where price.source_resource_id = 'replay-validation-resource'
    and price.source_record_key = 'replay-validation-source-key';
  if v_count is distinct from 1 then
    raise exception 'Valid replay commit did not persist its synthetic observation';
  end if;

  select public.market_release_sync_lease(
    v_sync_key, v_owner, v_generation, v_replay_run,
    'succeeded', null, null, null
  ) into v_ok;
  if v_ok is distinct from true then
    raise exception 'Valid fenced replay completion failed';
  end if;

  select state.next_reporting_date, state.next_offset
  into v_normal_date, v_count
  from public.market_sync_state as state
  where state.sync_key = v_sync_key;
  if v_normal_date is distinct from v_through + 1 or v_count is distinct from 0 then
    raise exception 'Replay completion did not stop exactly at the immutable window boundary';
  end if;

  v_rejected := false;
  begin
    perform result.initialized
    from public.market_initialize_historical_replay(v_replay_id, v_start, v_through) as result;
  exception when sqlstate '55000' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Completed replay identifier was reinitialized';
  end if;

  v_rejected := false;
  begin
    perform public.market_claim_sync_lease(
      v_sync_key, 'state', 'Karnataka', gen_random_uuid(), 60
    );
  exception when sqlstate '22023' then
    v_rejected := true;
  end;
  if not v_rejected then
    raise exception 'Generic lease claim accepted a completed replay key';
  end if;

  insert into public.market_sync_runs (id, sync_key, scope, state_name, status)
  values (
    v_normal_run, '__market_replay_normal_validation__', 'state', 'Validation State', 'running'
  );
  v_other_generation := public.market_claim_sync_lease(
    '__market_replay_normal_validation__',
    'state',
    'Validation State',
    v_normal_owner,
    60
  );
  if v_other_generation is distinct from 1 then
    raise exception 'Normal synchronization lease behavior changed';
  end if;
  if public.market_begin_sync_run(
    '__market_replay_normal_validation__',
    v_normal_owner,
    v_other_generation,
    v_normal_run,
    current_date - 1
  ) is distinct from true then
    raise exception 'Normal synchronization run registration changed';
  end if;
  select state.next_reporting_date
  into v_normal_date
  from public.market_sync_state as state
  where state.sync_key = '__market_replay_normal_validation__';
  v_upserted := public.market_commit_sync_page(
    '__market_replay_normal_validation__',
    v_normal_owner,
    v_other_generation,
    v_normal_run,
    v_normal_date,
    0,
    0,
    0,
    0,
    0,
    '[]'::jsonb,
    v_normal_date + 1,
    0
  );
  if v_upserted is distinct from 0 then
    raise exception 'Normal empty-date commit behavior changed';
  end if;
  if public.market_release_sync_lease(
    '__market_replay_normal_validation__',
    v_normal_owner,
    v_other_generation,
    v_normal_run,
    'partial',
    'validation_complete',
    'Synthetic normal-sync validation',
    null
  ) is distinct from true then
    raise exception 'Normal partial release behavior changed';
  end if;

  select pg_catalog.md5(pg_catalog.to_jsonb(state)::text)
  into v_state_hash_after
  from public.market_sync_state as state
  where state.sync_key = 'state:karnataka';
  select pg_catalog.md5(coalesce(pg_catalog.string_agg(
    pg_catalog.md5(pg_catalog.to_jsonb(run)::text), '' order by run.id::text
  ), ''))
  into v_runs_hash_after
  from public.market_sync_runs as run
  where run.sync_key = 'state:karnataka';
  select pg_catalog.md5(coalesce(pg_catalog.string_agg(
    pg_catalog.md5(pg_catalog.to_jsonb(item)::text), '' order by item.id::text
  ), ''))
  into v_prices_hash_after
  from public.market_price_records as item
  where item.source_resource_id <> 'replay-validation-resource';
  select pg_catalog.md5(coalesce(pg_catalog.string_agg(
    pg_catalog.md5(pg_catalog.to_jsonb(item)::text), '' order by item.id::text
  ), ''))
  into v_commodities_hash_after
  from public.market_commodities as item
  where item.normalized_name <> 'replay-validation-commodity';
  select pg_catalog.md5(coalesce(pg_catalog.string_agg(
    pg_catalog.md5(pg_catalog.to_jsonb(item)::text), '' order by item.id::text
  ), ''))
  into v_aliases_hash_after
  from public.market_commodity_aliases as item;
  select pg_catalog.md5(coalesce(pg_catalog.string_agg(
    pg_catalog.md5(pg_catalog.to_jsonb(item)::text), '' order by item.id::text
  ), ''))
  into v_locations_hash_after
  from public.market_locations as item
  where item.location_key <> 'replay-validation-location';

  if v_state_hash_after is distinct from v_state_hash_before
    or v_runs_hash_after is distinct from v_runs_hash_before
    or v_prices_hash_after is distinct from v_prices_hash_before
    or v_commodities_hash_after is distinct from v_commodities_hash_before
    or v_aliases_hash_after is distinct from v_aliases_hash_before
    or v_locations_hash_after is distinct from v_locations_hash_before then
    raise exception 'Synthetic validation changed pre-existing cursor, run history, or market data';
  end if;

  raise notice 'PASS: historical replay behavioral checks';
end;
$behavior$;

reset role;

do $expired_lease_recovery$
declare
  v_today date;
  v_replay_id uuid := gen_random_uuid();
  v_sync_key text;
  v_start date;
  v_owner uuid := gen_random_uuid();
  v_recovery_owner uuid := gen_random_uuid();
  v_run_id uuid := gen_random_uuid();
  v_first_generation bigint;
  v_recovered_generation bigint;
  v_initialized boolean;
  v_state public.market_sync_state%rowtype;
  v_run public.market_sync_runs%rowtype;
begin
  v_today := (pg_catalog.clock_timestamp() at time zone 'Asia/Kolkata')::date;
  v_start := v_today - 1;
  v_sync_key := 'test:market-replay:' || v_replay_id::text;

  select result.initialized
  into v_initialized
  from public.market_initialize_historical_replay(v_replay_id, v_start, v_start) as result;
  if v_initialized is distinct from true then
    raise exception 'Expired-lease fixture did not initialize';
  end if;

  v_first_generation := public.market_claim_historical_replay_lease(
    v_sync_key, v_owner, 120
  );
  insert into public.market_sync_runs (id, sync_key, scope, state_name, status)
  values (v_run_id, v_sync_key, 'state', 'Karnataka', 'running');
  if public.market_begin_historical_replay_run(
    v_sync_key, v_owner, v_first_generation, v_run_id, v_start, v_start
  ) is distinct from true then
    raise exception 'Expired-lease fixture run did not register';
  end if;

  update public.market_sync_state as state
  set lease_expires_at = pg_catalog.clock_timestamp() - interval '1 second'
  where state.sync_key = v_sync_key;

  v_recovered_generation := public.market_claim_historical_replay_lease(
    v_sync_key, v_recovery_owner, 120
  );
  if v_recovered_generation is distinct from v_first_generation + 1 then
    raise exception 'Expired replay lease was not recovered with a new generation';
  end if;

  select state.*
  into v_state
  from public.market_sync_state as state
  where state.sync_key = v_sync_key;
  if v_state.lease_owner is distinct from v_recovery_owner
    or v_state.lease_generation is distinct from v_recovered_generation
    or v_state.last_run_id is not null
    or v_state.next_reporting_date is distinct from v_start
    or v_state.next_offset is distinct from 0 then
    raise exception 'Expired lease recovery changed the replay cursor or failed to fence the new owner';
  end if;

  select run.*
  into v_run
  from public.market_sync_runs as run
  where run.id = v_run_id;
  if v_run.status is distinct from 'partial'
    or v_run.error_code is distinct from 'worker_lease_recovered' then
    raise exception 'Abandoned replay run was not safely marked partial';
  end if;
end;
$expired_lease_recovery$;

set local role anon;
do $anonymous_permissions$
declare
  v_denied boolean;
begin
  v_denied := false;
  begin
    perform count(*) from public.market_sync_replay_windows;
  exception when insufficient_privilege then
    v_denied := true;
  end;
  if not v_denied then
    raise exception 'anon unexpectedly read replay metadata';
  end if;

  v_denied := false;
  begin
    perform public.market_initialize_historical_replay(
      gen_random_uuid(), current_date - 2, current_date - 2
    );
  exception when insufficient_privilege then
    v_denied := true;
  end;
  if not v_denied then
    raise exception 'anon unexpectedly executed replay initialization';
  end if;
end;
$anonymous_permissions$;
reset role;

set local role authenticated;
do $authenticated_permissions$
declare
  v_denied boolean;
begin
  v_denied := false;
  begin
    perform count(*) from public.market_sync_replay_windows;
  exception when insufficient_privilege then
    v_denied := true;
  end;
  if not v_denied then
    raise exception 'authenticated unexpectedly read replay metadata';
  end if;

  v_denied := false;
  begin
    perform public.market_initialize_historical_replay(
      gen_random_uuid(), current_date - 2, current_date - 2
    );
  exception when insufficient_privilege then
    v_denied := true;
  end;
  if not v_denied then
    raise exception 'authenticated unexpectedly executed replay initialization';
  end if;
end;
$authenticated_permissions$;
reset role;

rollback;
