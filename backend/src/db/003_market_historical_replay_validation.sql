-- Catalog validation for migration 003.
-- Run against the approved temporary project before any replay is initialized.
-- This complements, but does not replace, the transaction-wrapped behavioral validation.

begin;
set local statement_timeout = '10s';

do $validation$
declare
  v_expected record;
  v_actual_privilege text;
  v_expected_privilege boolean;
  v_table_oid oid;
  v_definition text;
  v_count integer;
begin
  if pg_catalog.to_regclass('public.market_sync_replay_windows') is null
    or pg_catalog.to_regclass('public.market_sync_replay_function_backup') is null then
    raise exception 'Replay migration tables are missing';
  end if;

  if not exists (
    select 1
    from pg_catalog.pg_class as relation
    where relation.oid = 'public.market_sync_replay_windows'::regclass
      and relation.relrowsecurity
  ) or not exists (
    select 1
    from pg_catalog.pg_class as relation
    where relation.oid = 'public.market_sync_replay_function_backup'::regclass
      and relation.relrowsecurity
  ) then
    raise exception 'Replay metadata and function backup tables must both enable RLS';
  end if;
  if exists (
    select 1
    from pg_catalog.pg_policy as policy
    where policy.polrelid in (
      'public.market_sync_replay_windows'::regclass,
      'public.market_sync_replay_function_backup'::regclass
    )
  ) then
    raise exception 'Replay metadata tables must not have direct-access RLS policies';
  end if;

  for v_expected in
    select expected.signature
    from (values
      ('public.market_initialize_historical_replay(uuid,date,date)'),
      ('public.market_get_historical_replay_window(uuid)'),
      ('public.market_claim_historical_replay_lease(text,uuid,integer)'),
      ('public.market_begin_historical_replay_run(text,uuid,bigint,uuid,date,date)'),
      ('public.market_claim_sync_lease(text,text,text,uuid,integer)'),
      ('public.market_begin_sync_run(text,uuid,bigint,uuid,date)'),
      ('public.market_renew_sync_lease(text,uuid,bigint,integer)'),
      ('public.market_release_sync_lease(text,uuid,bigint,uuid,text,text,text,timestamptz)'),
      ('public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'),
      ('public.market_record_sync_page_failure(text,uuid,bigint,uuid,text,text)'),
      ('public.market_database_usage()'),
      ('public.market_prune_price_records()'),
      ('public.market_prune_sync_runs()')
    ) as expected(signature)
  loop
    v_table_oid := pg_catalog.to_regprocedure(v_expected.signature);
    if v_table_oid is null then
      raise exception 'Expected exact RPC signature % is missing', v_expected.signature;
    end if;
    if not exists (
      select 1
      from pg_catalog.pg_proc as procedure
      where procedure.oid = v_table_oid
        and procedure.prosecdef
        and procedure.proconfig @> array['search_path=pg_catalog']
    ) then
      raise exception 'RPC % is not SECURITY DEFINER with a hardened search_path',
        v_expected.signature;
    end if;

    if not pg_catalog.has_function_privilege('service_role', v_table_oid, 'EXECUTE')
      or pg_catalog.has_function_privilege('anon', v_table_oid, 'EXECUTE')
      or pg_catalog.has_function_privilege('authenticated', v_table_oid, 'EXECUTE')
      or exists (
        select 1
        from pg_catalog.pg_proc as procedure
        cross join lateral pg_catalog.aclexplode(
          coalesce(procedure.proacl, pg_catalog.acldefault('f', procedure.proowner))
        ) as acl
        where procedure.oid = v_table_oid
          and acl.grantee = 0
          and acl.privilege_type = 'EXECUTE'
      ) then
      raise exception 'RPC % does not have service-role-only execution',
        v_expected.signature;
    end if;
  end loop;

  select count(*)
  into v_count
  from pg_catalog.pg_proc as procedure
  join pg_catalog.pg_namespace as namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'public'
    and procedure.proname in (
      'market_initialize_historical_replay',
      'market_get_historical_replay_window',
      'market_claim_historical_replay_lease',
      'market_begin_historical_replay_run',
      'market_claim_sync_lease',
      'market_begin_sync_run',
      'market_renew_sync_lease',
      'market_release_sync_lease',
      'market_commit_sync_page',
      'market_record_sync_page_failure',
      'market_database_usage',
      'market_prune_price_records',
      'market_prune_sync_runs'
    );
  if v_count <> 13 then
    raise exception 'Expected exactly thirteen replay/synchronization RPC signatures, found %', v_count;
  end if;

  for v_expected in
    select expected.table_name, expected.service_privileges
    from (values
      ('market_commodities', array['SELECT', 'INSERT', 'UPDATE']::text[]),
      ('market_commodity_aliases', array['SELECT', 'INSERT', 'UPDATE']::text[]),
      ('market_locations', array['SELECT', 'INSERT', 'UPDATE']::text[]),
      ('market_price_records', array['SELECT']::text[]),
      ('market_sync_runs', array['SELECT', 'INSERT']::text[]),
      ('market_sync_state', array['SELECT']::text[]),
      ('market_sync_replay_windows', array[]::text[]),
      ('market_sync_replay_function_backup', array[]::text[])
    ) as expected(table_name, service_privileges)
  loop
    v_table_oid := pg_catalog.to_regclass('public.' || v_expected.table_name);
    if v_table_oid is null then
      raise exception 'Expected table public.% is missing', v_expected.table_name;
    end if;

    for v_actual_privilege in
      select unnest(array[
        'SELECT', 'INSERT', 'UPDATE', 'DELETE',
        'TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN'
      ]::text[])
    loop
      v_expected_privilege := v_actual_privilege = any(v_expected.service_privileges);
      if pg_catalog.has_table_privilege(
        'service_role', v_table_oid, v_actual_privilege
      ) is distinct from v_expected_privilege then
        raise exception 'Unexpected service_role % privilege on public.%',
          v_actual_privilege, v_expected.table_name;
      end if;

      if pg_catalog.has_table_privilege('anon', v_table_oid, v_actual_privilege)
        or pg_catalog.has_table_privilege('authenticated', v_table_oid, v_actual_privilege) then
        raise exception 'anon/authenticated have % on public.% ',
          v_actual_privilege, v_expected.table_name;
      end if;
    end loop;

    if exists (
      select 1
      from pg_catalog.pg_class as relation
      cross join lateral pg_catalog.aclexplode(
        coalesce(relation.relacl, pg_catalog.acldefault('r', relation.relowner))
      ) as acl
      where relation.oid = v_table_oid
        and acl.grantee = 0
    ) then
      raise exception 'PUBLIC has direct privileges on public.%', v_expected.table_name;
    end if;
  end loop;

  select relation.oid
  into v_table_oid
  from pg_catalog.pg_class as relation
  where relation.oid = 'public.market_sync_replay_windows'::regclass;

  if not exists (
    select 1 from pg_catalog.pg_constraint as constraint_row
    where constraint_row.conrelid = v_table_oid
      and constraint_row.conname = 'market_sync_replay_windows_pkey'
      and constraint_row.contype = 'p'
      and constraint_row.convalidated
  ) or not exists (
    select 1 from pg_catalog.pg_constraint as constraint_row
    where constraint_row.conrelid = v_table_oid
      and constraint_row.conname = 'market_sync_replay_windows_sync_key_key'
      and constraint_row.contype = 'u'
      and constraint_row.convalidated
  ) or not exists (
    select 1 from pg_catalog.pg_constraint as constraint_row
    where constraint_row.conrelid = v_table_oid
      and constraint_row.conname = 'market_sync_replay_windows_range_check'
      and constraint_row.contype = 'c'
      and constraint_row.convalidated
  ) or not exists (
    select 1 from pg_catalog.pg_constraint as constraint_row
    where constraint_row.conrelid = v_table_oid
      and constraint_row.conname = 'market_sync_replay_windows_sync_key_check'
      and constraint_row.contype = 'c'
      and constraint_row.convalidated
  ) or not exists (
    select 1 from pg_catalog.pg_constraint as constraint_row
    where constraint_row.conrelid = v_table_oid
      and constraint_row.conname = 'market_sync_replay_windows_state_fk'
      and constraint_row.contype = 'f'
      and constraint_row.convalidated
      and constraint_row.condeferrable
      and constraint_row.condeferred
      and constraint_row.confdeltype = 'a'
      and constraint_row.confrelid = 'public.market_sync_state'::regclass
  ) then
    raise exception 'Replay metadata constraints or state foreign key are incomplete';
  end if;

  if exists (select 1 from public.market_sync_replay_windows)
    or exists (
      select 1 from public.market_sync_state as state
      where pg_catalog.left(state.sync_key, pg_catalog.length('test:market-replay:'))
        = 'test:market-replay:'
    )
    or exists (
      select 1 from public.market_sync_runs as run
      where pg_catalog.left(run.sync_key, pg_catalog.length('test:market-replay:'))
        = 'test:market-replay:'
    ) then
    raise exception 'Catalog validation must run before replay initialization';
  end if;

  select pg_catalog.lower(pg_catalog.pg_get_functiondef(
    'public.market_claim_sync_lease(text,text,text,uuid,integer)'::regprocedure
  ))
  into v_definition;
  if pg_catalog.strpos(v_definition, 'test:market-replay:') = 0
    or pg_catalog.strpos(v_definition, 'dedicated replay lease rpc') = 0 then
    raise exception 'Generic lease claim is missing the replay namespace guard';
  end if;

  select pg_catalog.lower(pg_catalog.pg_get_functiondef(
    'public.market_begin_sync_run(text,uuid,bigint,uuid,date)'::regprocedure
  ))
  into v_definition;
  if pg_catalog.strpos(v_definition, 'test:market-replay:') = 0
    or pg_catalog.strpos(v_definition, 'dedicated replay run rpc') = 0 then
    raise exception 'Generic run registration is missing the replay namespace guard';
  end if;

  select pg_catalog.lower(pg_catalog.pg_get_functiondef(
    'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'::regprocedure
  ))
  into v_definition;
  if pg_catalog.strpos(v_definition, 'source_total > 1000') = 0
    or pg_catalog.strpos(v_definition, 'returned_record_count <> p_source_total') = 0
    or pg_catalog.strpos(v_definition, 'immutable registered range') = 0 then
    raise exception 'Page commit lacks immutable replay coverage enforcement';
  end if;

  select pg_catalog.lower(pg_catalog.pg_get_functiondef(
    'public.market_release_sync_lease(text,uuid,bigint,uuid,text,text,text,timestamptz)'::regprocedure
  ))
  into v_definition;
  if pg_catalog.strpos(v_definition, 'immutable window and cursor') = 0
    or pg_catalog.strpos(v_definition, 'v_window.through_date + 1') = 0 then
    raise exception 'Lease release lacks replay completion-boundary enforcement';
  end if;

  select count(*)
  into v_count
  from public.market_sync_replay_function_backup as backup;
  if v_count <> 4 then
    raise exception 'Original RPC rollback backup contains % rows instead of four', v_count;
  end if;
  if exists (
    select 1
    from public.market_sync_replay_function_backup as backup
    cross join lateral pg_catalog.aclexplode(backup.function_acl) as acl
    left join pg_catalog.pg_roles as role_row on role_row.oid = acl.grantee
    where acl.grantee = 0
      or role_row.rolname in ('anon', 'authenticated')
      or (role_row.rolname = 'service_role' and acl.privilege_type <> 'EXECUTE')
  ) or exists (
    select 1
    from public.market_sync_replay_function_backup as backup
    where not exists (
      select 1
      from pg_catalog.aclexplode(backup.function_acl) as acl
      join pg_catalog.pg_roles as role_row on role_row.oid = acl.grantee
      where role_row.rolname = 'service_role'
        and acl.privilege_type = 'EXECUTE'
    )
  ) then
    raise exception 'Captured original RPC permissions do not match the service-role-only contract';
  end if;
end;
$validation$;

select state.sync_key, state.status, state.next_reporting_date, state.next_offset,
  state.lease_generation, state.last_run_id
from public.market_sync_state as state
where state.sync_key = 'state:karnataka';

select pg_catalog.current_database() as database_name,
  pg_catalog.pg_database_size(pg_catalog.current_database()) as database_size_bytes;

rollback;
