-- Rollback for 003_market_historical_replay.sql.
-- Refuses to remove replay state or history; never uses CASCADE or deletes records.
-- Restores the exact pre-003 definitions, owners, ACLs, and comments captured at migration time.

begin;

set local lock_timeout = '5s';
lock table public.market_sync_state, public.market_sync_runs,
  public.market_sync_replay_windows
  in share row exclusive mode;

do $rollback$
declare
  v_backup record;
  v_acl record;
  v_function_oid oid;
  v_owner_oid oid;
  v_grantee text;
  v_expected_count integer;
begin
  if pg_catalog.to_regclass('public.market_sync_replay_windows') is null
    or pg_catalog.to_regclass('public.market_sync_replay_function_backup') is null then
    raise exception 'historical replay migration backup objects are missing';
  end if;

  if exists (select 1 from public.market_sync_replay_windows)
    or exists (
      select 1
      from public.market_sync_state as state
      where pg_catalog.left(state.sync_key, pg_catalog.length('test:market-replay:'))
        = 'test:market-replay:'
    )
    or exists (
      select 1
      from public.market_sync_runs as run
      where pg_catalog.left(run.sync_key, pg_catalog.length('test:market-replay:'))
        = 'test:market-replay:'
    ) then
    raise exception 'rollback refused: replay metadata, cursor, or run history exists';
  end if;

  select count(*)
  into v_expected_count
  from public.market_sync_replay_function_backup as backup;
  if v_expected_count <> 4
    or not exists (
      select 1 from public.market_sync_replay_function_backup as backup
      where pg_catalog.to_regprocedure(backup.function_identity) =
        'public.market_claim_sync_lease(text,text,text,uuid,integer)'::regprocedure
    )
    or not exists (
      select 1 from public.market_sync_replay_function_backup as backup
      where pg_catalog.to_regprocedure(backup.function_identity) =
        'public.market_begin_sync_run(text,uuid,bigint,uuid,date)'::regprocedure
    )
    or not exists (
      select 1 from public.market_sync_replay_function_backup as backup
      where pg_catalog.to_regprocedure(backup.function_identity) =
        'public.market_release_sync_lease(text,uuid,bigint,uuid,text,text,text,timestamptz)'::regprocedure
    )
    or not exists (
      select 1 from public.market_sync_replay_function_backup as backup
      where pg_catalog.to_regprocedure(backup.function_identity) =
        'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'::regprocedure
    ) then
    raise exception 'rollback refused: original synchronization RPC backup is incomplete';
  end if;

  for v_backup in
    select backup.*
    from public.market_sync_replay_function_backup as backup
    order by backup.function_identity
  loop
    execute v_backup.function_definition;

    execute pg_catalog.format(
      'alter function %s owner to %I',
      v_backup.function_identity,
      v_backup.function_owner
    );

    v_function_oid := pg_catalog.to_regprocedure(v_backup.function_identity);
    select procedure.proowner
    into v_owner_oid
    from pg_catalog.pg_proc as procedure
    where procedure.oid = v_function_oid;

    execute pg_catalog.format(
      'revoke all privileges on function %s from public',
      v_backup.function_identity
    );
    for v_acl in
      select distinct role_row.rolname
      from pg_catalog.pg_proc as procedure
      cross join lateral pg_catalog.aclexplode(
        coalesce(procedure.proacl, pg_catalog.acldefault('f', procedure.proowner))
      ) as acl
      join pg_catalog.pg_roles as role_row on role_row.oid = acl.grantee
      where procedure.oid = v_function_oid
        and acl.grantee <> v_owner_oid
    loop
      execute pg_catalog.format(
        'revoke all privileges on function %s from %I',
        v_backup.function_identity,
        v_acl.rolname
      );
    end loop;

    for v_acl in
      select acl.grantee, acl.privilege_type, acl.is_grantable, role_row.rolname
      from pg_catalog.aclexplode(v_backup.function_acl) as acl
      left join pg_catalog.pg_roles as role_row on role_row.oid = acl.grantee
      where acl.grantee = 0 or acl.grantee <> v_owner_oid
    loop
      if v_acl.privilege_type <> 'EXECUTE' then
        raise exception 'rollback refused: unexpected function privilege in captured ACL';
      end if;
      if v_acl.grantee = 0 then
        v_grantee := 'PUBLIC';
      elsif v_acl.rolname is not null then
        v_grantee := pg_catalog.quote_ident(v_acl.rolname);
      else
        raise exception 'rollback refused: captured function ACL references a missing role';
      end if;

      execute pg_catalog.format(
        'grant execute on function %s to %s%s',
        v_backup.function_identity,
        v_grantee,
        case when v_acl.is_grantable then ' with grant option' else '' end
      );
    end loop;

    if v_backup.function_comment is null then
      execute pg_catalog.format(
        'comment on function %s is null',
        v_backup.function_identity
      );
    else
      execute pg_catalog.format(
        'comment on function %s is %L',
        v_backup.function_identity,
        v_backup.function_comment
      );
    end if;
  end loop;
end;
$rollback$;

drop function public.market_begin_historical_replay_run(text, uuid, bigint, uuid, date, date);
drop function public.market_claim_historical_replay_lease(text, uuid, integer);
drop function public.market_get_historical_replay_window(uuid);
drop function public.market_initialize_historical_replay(uuid, date, date);
drop table public.market_sync_replay_windows;
drop table public.market_sync_replay_function_backup;

commit;
