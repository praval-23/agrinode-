-- DRAFT ONLY: run only after review and approval.
-- Restores the Migration 003 page RPC without dropping Migration 004 data.

begin;

set local lock_timeout = '5s';

lock table
  public.market_sync_state,
  public.market_sync_runs,
  public.market_price_records,
  public.market_commodities,
  public.market_locations
in share row exclusive mode;

do $phase_3oc_rollback_preflight$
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
    raise exception 'Rollback requires paused workers and no running runs or retained leases';
  end if;

  if pg_catalog.to_regprocedure(
    'public.market_commit_sync_page_v2(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
  ) is null
    or pg_catalog.to_regprocedure(
      'public.market_commit_sync_page_legacy_impl_004(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
    ) is null then
    raise exception 'Migration 004 page RPCs are missing; refusing partial rollback';
  end if;
end;
$phase_3oc_rollback_preflight$;

drop function public.market_upsert_commodities_v2(jsonb);
drop function public.market_upsert_locations_v2(jsonb);
drop function public.market_commit_sync_page_v2(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
);
drop function public.market_commit_sync_page(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
);

alter function public.market_commit_sync_page_legacy_impl_004(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) rename to market_commit_sync_page;

revoke all on function public.market_commit_sync_page(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) from public, anon, authenticated;
grant execute on function public.market_commit_sync_page(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) to service_role;
comment on function public.market_commit_sync_page(
  text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer
) is 'Lease-fenced, cursor-checked atomic page upsert; advisory-lock serializes ingestion and stops at 400,000,000 bytes. Safeguard, not a physical cap: unrelated writes and an in-flight transaction can exceed it.';

alter table public.market_sync_runs
  alter column price_records_inserted drop default,
  alter column price_records_updated drop default,
  alter column price_records_unchanged drop default;

update public.market_sync_runs
set coverage_from_reporting_date = null,
    coverage_through_reporting_date = null;

update public.market_sync_state
set latest_covered_reporting_date = null;

create or replace function public.market_sync_runs_invalidate_mutation_counters()
returns trigger
language plpgsql
set search_path = pg_catalog
as $function$
begin
  if new.records_upserted is distinct from old.records_upserted then
    new.price_records_inserted := null;
    new.price_records_updated := null;
    new.price_records_unchanged := null;
  end if;
  return new;
end;
$function$;

revoke all on function public.market_sync_runs_invalidate_mutation_counters()
  from public, anon, authenticated, service_role;

drop trigger if exists market_sync_runs_invalidate_mutation_counters_trg
  on public.market_sync_runs;
create trigger market_sync_runs_invalidate_mutation_counters_trg
before update of records_upserted on public.market_sync_runs
for each row
execute function public.market_sync_runs_invalidate_mutation_counters();

comment on column public.market_sync_runs.price_records_inserted is
  'NULL means the actual price mutation breakdown is unavailable or was invalidated by legacy synchronization.';
comment on column public.market_sync_runs.price_records_updated is
  'NULL means the actual price mutation breakdown is unavailable or was invalidated by legacy synchronization.';
comment on column public.market_sync_runs.price_records_unchanged is
  'NULL means the actual price mutation breakdown is unavailable or was invalidated by legacy synchronization.';
comment on column public.market_sync_runs.coverage_from_reporting_date is
  'NULL after Migration 004 rollback; legacy synchronization does not maintain completed-date coverage.';
comment on column public.market_sync_runs.coverage_through_reporting_date is
  'NULL after Migration 004 rollback; legacy synchronization does not maintain completed-date coverage.';
comment on column public.market_sync_state.latest_covered_reporting_date is
  'NULL after Migration 004 rollback; legacy synchronization does not maintain completed-date coverage.';

comment on column public.market_price_records.last_retrieved_at is null;
comment on column public.market_price_records.last_sync_run_id is null;
comment on column public.market_commodities.last_seen_at is null;
comment on column public.market_locations.last_seen_at is null;
comment on column public.market_sync_runs.from_reporting_date is null;
comment on column public.market_sync_runs.through_reporting_date is null;
comment on column public.market_sync_state.latest_reporting_date is null;

notify pgrst, 'reload schema';

commit;
