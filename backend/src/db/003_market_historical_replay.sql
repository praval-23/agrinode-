-- DRAFT ONLY: apply to the temporary Supabase project after review and approval.
-- Adds isolated, fenced historical replay support without changing migration 002.

begin;

set local lock_timeout = '5s';
lock table public.market_sync_state, public.market_sync_runs
  in share row exclusive mode;

do $replay_namespace_preflight$
begin
  if exists (
    select 1
    from public.market_sync_state as state
    where pg_catalog.left(state.sync_key, pg_catalog.length('test:market-replay:'))
      = 'test:market-replay:'
  ) or exists (
    select 1
    from public.market_sync_runs as run
    where pg_catalog.left(run.sync_key, pg_catalog.length('test:market-replay:'))
      = 'test:market-replay:'
  ) then
    raise exception 'Migration 003 requires an unused historical replay namespace';
  end if;
end;
$replay_namespace_preflight$;

create table public.market_sync_replay_windows (
  replay_id uuid primary key,
  sync_key text not null unique,
  start_date date not null,
  through_date date not null,
  created_at timestamptz not null default now(),
  constraint market_sync_replay_windows_range_check
    check (start_date <= through_date and through_date - start_date < 7),
  constraint market_sync_replay_windows_sync_key_check
    check (sync_key = 'test:market-replay:' || replay_id::text),
  constraint market_sync_replay_windows_state_fk
    foreign key (sync_key) references public.market_sync_state(sync_key)
    on delete no action deferrable initially deferred
);

alter table public.market_sync_replay_windows enable row level security;
revoke all on table public.market_sync_replay_windows
  from public, anon, authenticated, service_role;

create table public.market_sync_replay_function_backup (
  function_identity text primary key,
  function_definition text not null,
  function_acl aclitem[] not null,
  function_owner name not null,
  function_comment text
);
alter table public.market_sync_replay_function_backup enable row level security;
revoke all on table public.market_sync_replay_function_backup
  from public, anon, authenticated, service_role;

insert into public.market_sync_replay_function_backup (
  function_identity,
  function_definition,
  function_acl,
  function_owner,
  function_comment
)
select required_signature.function_identity,
  pg_catalog.pg_get_functiondef(procedure.oid),
  coalesce(
    procedure.proacl,
    pg_catalog.acldefault('f', procedure.proowner)
  ),
  owner_role.rolname,
  pg_catalog.obj_description(procedure.oid, 'pg_proc')
from (values
  ('public.market_claim_sync_lease(text,text,text,uuid,integer)'),
  ('public.market_begin_sync_run(text,uuid,bigint,uuid,date)'),
  ('public.market_release_sync_lease(text,uuid,bigint,uuid,text,text,text,timestamptz)'),
  ('public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)')
) as required_signature(function_identity)
join pg_catalog.pg_proc as procedure
  on procedure.oid = pg_catalog.to_regprocedure(required_signature.function_identity)
join pg_catalog.pg_roles as owner_role
  on owner_role.oid = procedure.proowner;

do $backup_validation$
begin
  if (select count(*) from public.market_sync_replay_function_backup) <> 4 then
    raise exception 'Could not snapshot all four original synchronization RPC definitions';
  end if;
end;
$backup_validation$;

create function public.market_initialize_historical_replay(
  p_replay_id uuid,
  p_start_date date,
  p_through_date date
) returns table (
  replay_id uuid,
  sync_key text,
  start_date date,
  through_date date,
  initialized boolean
)
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_sync_key text;
  v_window public.market_sync_replay_windows%rowtype;
  v_state public.market_sync_state%rowtype;
  v_inserted integer;
begin
  if p_replay_id is null or p_start_date is null or p_through_date is null then
    raise exception 'replay identifier and explicit reporting dates are required'
      using errcode = '22023';
  end if;
  if p_start_date > p_through_date
    or p_through_date - p_start_date >= 7
    or p_through_date > (pg_catalog.clock_timestamp() at time zone 'Asia/Kolkata')::date - 1 then
    raise exception 'historical replay range must contain 1 to 7 completed reporting days'
      using errcode = '22023';
  end if;

  v_sync_key := 'test:market-replay:' || p_replay_id::text;
  insert into public.market_sync_replay_windows (replay_id, sync_key, start_date, through_date)
  values (p_replay_id, v_sync_key, p_start_date, p_through_date)
  on conflict on constraint market_sync_replay_windows_pkey do nothing;
  get diagnostics v_inserted = row_count;

  if v_inserted = 0 then
    select *
    into v_window
    from public.market_sync_replay_windows
    where market_sync_replay_windows.replay_id = p_replay_id
    for update;
    if not found
      or v_window.sync_key is distinct from v_sync_key
      or v_window.start_date is distinct from p_start_date
      or v_window.through_date is distinct from p_through_date then
      raise exception 'replay identifier is already bound to another historical range'
        using errcode = '22023';
    end if;

    select *
    into v_state
    from public.market_sync_state
    where market_sync_state.sync_key = v_sync_key
    for update;
    if not found or v_state.scope is distinct from 'state'
      or v_state.state_name is distinct from 'Karnataka' then
      raise exception 'existing replay state does not match the isolated Karnataka replay'
        using errcode = '22023';
    end if;
    if v_state.status = 'succeeded' then
      raise exception 'completed replay identifiers cannot be reinitialized; use a new replay identifier'
        using errcode = '55000';
    end if;
    return query select p_replay_id, v_sync_key, p_start_date, p_through_date, false;
    return;
  end if;

  insert into public.market_sync_state (
    sync_key, scope, state_name, status, next_reporting_date, next_offset
  )
  values (v_sync_key, 'state', 'Karnataka', 'idle', p_start_date, 0);

  return query select p_replay_id, v_sync_key, p_start_date, p_through_date, true;
end;
$function$;

create function public.market_get_historical_replay_window(
  p_replay_id uuid
) returns table (
  replay_id uuid,
  sync_key text,
  start_date date,
  through_date date
)
language sql
security definer
set search_path = pg_catalog
as $function$
  select replay_window.replay_id, replay_window.sync_key,
    replay_window.start_date, replay_window.through_date
  from public.market_sync_replay_windows as replay_window
  where replay_window.replay_id = p_replay_id;
$function$;

create function public.market_claim_historical_replay_lease(
  p_sync_key text,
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
  v_window public.market_sync_replay_windows%rowtype;
begin
  if p_sync_key is null or p_lease_owner is null
    or p_lease_seconds is null or p_lease_seconds < 30 or p_lease_seconds > 3600 then
    raise exception 'valid replay sync key, lease owner, and lease duration are required'
      using errcode = '22023';
  end if;

  select *
  into v_window
  from public.market_sync_replay_windows
  where market_sync_replay_windows.sync_key = p_sync_key;
  if not found then
    raise exception 'sync key is not registered as a historical replay'
      using errcode = '22023';
  end if;

  select *
  into v_state
  from public.market_sync_state
  where market_sync_state.sync_key = p_sync_key
  for update;
  if not found
    or v_state.scope is distinct from 'state'
    or v_state.state_name is distinct from 'Karnataka' then
    raise exception 'historical replay state is missing or has an invalid scope'
      using errcode = '22023';
  end if;
  if v_state.status = 'succeeded' then
    return null;
  end if;
  if v_state.next_reporting_date < v_window.start_date
    or v_state.next_reporting_date > v_window.through_date + 1
    or v_state.next_offset <> 0 then
    raise exception 'historical replay cursor is outside its safe date and offset bounds'
      using errcode = '22023';
  end if;
  if (v_state.next_attempt_at is not null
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
        error_message = 'Previous historical replay run was abandoned after its lease expired'
    where id = v_state.last_run_id
      and sync_key = p_sync_key
      and status = 'running';
  end if;

  update public.market_sync_state
  set status = 'running',
      lease_owner = p_lease_owner,
      lease_generation = lease_generation + 1,
      last_run_id = case when v_state.status = 'running' then null else last_run_id end,
      lease_expires_at = pg_catalog.clock_timestamp()
        + pg_catalog.make_interval(secs => p_lease_seconds::double precision),
      last_attempt_at = pg_catalog.clock_timestamp(),
      updated_at = pg_catalog.clock_timestamp()
  where sync_key = p_sync_key
    and scope = 'state'
    and state_name = 'Karnataka'
    and (next_attempt_at is null or next_attempt_at <= pg_catalog.clock_timestamp())
    and (lease_expires_at is null or lease_expires_at <= pg_catalog.clock_timestamp())
  returning lease_generation into v_generation;

  return v_generation;
end;
$function$;

create function public.market_begin_historical_replay_run(
  p_sync_key text,
  p_lease_owner uuid,
  p_lease_generation bigint,
  p_run_id uuid,
  p_required_from_date date,
  p_required_through_date date
) returns boolean
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_state public.market_sync_state%rowtype;
  v_window public.market_sync_replay_windows%rowtype;
  v_run public.market_sync_runs%rowtype;
begin
  if p_sync_key is null or p_lease_owner is null
    or p_lease_generation is null or p_run_id is null
    or p_required_from_date is null or p_required_through_date is null then
    raise exception 'replay run identity, lease, and explicit range are required'
      using errcode = '22023';
  end if;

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

  select *
  into v_window
  from public.market_sync_replay_windows
  where market_sync_replay_windows.sync_key = p_sync_key;
  if not found
    or p_required_from_date is distinct from v_window.start_date
    or p_required_through_date is distinct from v_window.through_date then
    raise exception 'run range does not match the immutable historical replay window'
      using errcode = '22023';
  end if;
  if v_state.next_reporting_date < v_window.start_date
    or v_state.next_reporting_date > v_window.through_date + 1
    or v_state.next_offset <> 0 then
    return false;
  end if;

  select *
  into v_run
  from public.market_sync_runs
  where id = p_run_id
    and sync_key = p_sync_key
    and scope = 'state'
    and state_name = 'Karnataka'
    and status = 'running'
  for update;
  if not found then
    return false;
  end if;

  if v_state.last_run_id = p_run_id then
    return coalesce(
      v_run.required_from_date = v_window.start_date
      and v_run.required_through_date = v_window.through_date,
      false
    );
  end if;
  if v_run.required_from_date is not null or v_run.required_through_date is not null then
    return false;
  end if;

  update public.market_sync_runs
  set status = 'partial',
      completed_at = pg_catalog.clock_timestamp(),
      error_code = 'worker_lease_recovered',
      error_message = 'Previous historical replay run was abandoned after its lease expired'
  where sync_key = p_sync_key
    and id <> p_run_id
    and scope = 'state'
    and state_name = 'Karnataka'
    and status = 'running';

  update public.market_sync_runs
  set required_from_date = v_window.start_date,
      required_through_date = v_window.through_date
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

revoke all on function public.market_initialize_historical_replay(uuid, date, date)
  from public, anon, authenticated;
revoke all on function public.market_get_historical_replay_window(uuid)
  from public, anon, authenticated;
revoke all on function public.market_claim_historical_replay_lease(text, uuid, integer)
  from public, anon, authenticated;
revoke all on function public.market_begin_historical_replay_run(text, uuid, bigint, uuid, date, date)
  from public, anon, authenticated;

grant execute on function public.market_initialize_historical_replay(uuid, date, date)
  to service_role;
grant execute on function public.market_get_historical_replay_window(uuid)
  to service_role;
grant execute on function public.market_claim_historical_replay_lease(text, uuid, integer)
  to service_role;
grant execute on function public.market_begin_historical_replay_run(text, uuid, bigint, uuid, date, date)
  to service_role;

create or replace function public.market_claim_sync_lease(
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
  if p_sync_key is not null and (
    pg_catalog.left(p_sync_key, pg_catalog.length('test:market-replay:')) = 'test:market-replay:'
    or exists (
      select 1
      from public.market_sync_replay_windows as replay_window
      where replay_window.sync_key = p_sync_key
    )
  ) then
    raise exception 'historical replay keys must use the dedicated replay lease RPC'
      using errcode = '22023';
  end if;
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

  select state.*
  into v_state
  from public.market_sync_state as state
  where state.sync_key = p_sync_key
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

  update public.market_sync_state as state
  set status = 'running',
      lease_owner = p_lease_owner,
      lease_generation = state.lease_generation + 1,
      last_run_id = case
        when v_state.status = 'running'
          and (v_state.lease_expires_at is null
            or v_state.lease_expires_at <= pg_catalog.clock_timestamp()) then null
        else state.last_run_id
      end,
      next_reporting_date = case
        when state.status = 'succeeded'
          then least(state.next_reporting_date, current_date - 3)
        else state.next_reporting_date
      end,
      next_offset = case
        when state.status = 'succeeded' and state.next_reporting_date > current_date - 3 then 0
        else state.next_offset
      end,
      lease_expires_at = pg_catalog.clock_timestamp()
        + pg_catalog.make_interval(secs => p_lease_seconds::double precision),
      last_attempt_at = pg_catalog.clock_timestamp(),
      updated_at = pg_catalog.clock_timestamp()
  where state.sync_key = p_sync_key
    and state.scope = p_scope
    and state.state_name is not distinct from p_state_name
    and (state.next_attempt_at is null or state.next_attempt_at <= pg_catalog.clock_timestamp())
    and (state.lease_expires_at is null or state.lease_expires_at <= pg_catalog.clock_timestamp())
  returning state.lease_generation into v_generation;

  return v_generation;
end;
$function$;

create or replace function public.market_begin_sync_run(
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
  if p_sync_key is not null and (
    pg_catalog.left(p_sync_key, pg_catalog.length('test:market-replay:')) = 'test:market-replay:'
    or exists (
      select 1
      from public.market_sync_replay_windows as replay_window
      where replay_window.sync_key = p_sync_key
    )
  ) then
    raise exception 'historical replay keys must use the dedicated replay run RPC'
      using errcode = '22023';
  end if;

  select state.*
  into v_state
  from public.market_sync_state as state
  where state.sync_key = p_sync_key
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

  select run.*
  into v_run
  from public.market_sync_runs as run
  where run.id = p_run_id
    and run.sync_key = p_sync_key
    and run.scope = v_state.scope
    and run.state_name is not distinct from v_state.state_name
    and run.status = 'running'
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

create or replace function public.market_release_sync_lease(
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
  v_window public.market_sync_replay_windows%rowtype;
  v_is_replay boolean := false;
begin
  if p_lease_owner is null or p_lease_generation is null or p_run_id is null then
    raise exception 'lease owner, generation, and run identifier are required'
      using errcode = '22023';
  end if;
  if p_final_status is null
    or p_final_status not in ('succeeded', 'partial', 'failed', 'backoff') then
    raise exception 'invalid final synchronization status' using errcode = '22023';
  end if;

  select state.*
  into v_state
  from public.market_sync_state as state
  where state.sync_key = p_sync_key
    and state.lease_owner = p_lease_owner
    and state.lease_generation = p_lease_generation
    and state.last_run_id = p_run_id
    and state.lease_expires_at > pg_catalog.clock_timestamp()
  for update;

  if not found then
    return false;
  end if;

  select run.*
  into v_run
  from public.market_sync_runs as run
  where run.id = p_run_id
    and run.sync_key = p_sync_key
    and run.scope = v_state.scope
    and run.state_name is not distinct from v_state.state_name
    and run.status = 'running'
  for update;

  if not found then
    return false;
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
      or v_state.scope is distinct from 'state'
      or v_state.state_name is distinct from 'Karnataka'
      or v_run.required_from_date is distinct from v_window.start_date
      or v_run.required_through_date is distinct from v_window.through_date
      or v_state.next_reporting_date < v_window.start_date
      or v_state.next_reporting_date > v_window.through_date + 1
      or v_state.next_offset <> 0 then
      raise exception 'replay lease release does not match its immutable window and cursor'
        using errcode = '55000';
    end if;
  end if;

  if p_final_status = 'succeeded' and (
    v_run.required_from_date is null
    or v_run.required_through_date is null
    or v_state.next_reporting_date <> v_run.required_through_date + 1
    or v_state.next_offset <> 0
    or v_run.pages_failed > 0
    or v_run.records_rejected > 0
    or (v_is_replay and (
      v_run.required_from_date is distinct from v_window.start_date
      or v_run.required_through_date is distinct from v_window.through_date
      or v_state.next_reporting_date is distinct from v_window.through_date + 1
    ))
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

create or replace function public.market_commit_sync_page(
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
  v_run public.market_sync_runs%rowtype;
  v_window public.market_sync_replay_windows%rowtype;
  v_upserted integer;
  v_is_replay boolean := false;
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

commit;
