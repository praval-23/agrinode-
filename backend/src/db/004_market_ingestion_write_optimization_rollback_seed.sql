\set ON_ERROR_STOP on
select pg_catalog.set_config('agri.expected_database', :'expected_database', false);
select pg_catalog.set_config('agri.expected_data_dir', :'expected_data_dir', false);

begin;

do $target_guard$
declare
  v_expected_database text := pg_catalog.current_setting('agri.expected_database');
  v_expected_data_dir text := replace(
    pg_catalog.current_setting('agri.expected_data_dir'), chr(92), '/'
  );
begin
  if v_expected_database <> 'agrinode_market_write_rollback_r1'
    or pg_catalog.current_database() <> v_expected_database
    or pg_catalog.current_setting('port') <> '55444'
    or pg_catalog.current_setting('server_version_num') <> '170012'
    or pg_catalog.inet_server_addr() <> '127.0.0.1'::inet
    or replace(pg_catalog.current_setting('data_directory'), chr(92), '/')
      <> v_expected_data_dir then
    raise exception 'Rollback seed requires the exact isolated rollback target identity';
  end if;

  if pg_catalog.to_regprocedure(
    'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
  ) is null
    or pg_catalog.to_regprocedure(
      'public.market_commit_sync_page_v2(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
    ) is not null
    or exists (
      select 1
      from public.market_sync_runs as run
      where run.sync_key like 'test:phase-3oc-rollback-historical:%'
    ) then
    raise exception 'Rollback seed requires migrations 002/003 only and an unused historical marker';
  end if;
end;
$target_guard$;

insert into public.market_sync_state (
  sync_key, scope, state_name, status, next_reporting_date, next_offset
) values (
  'test:phase-3oc-rollback-historical:r1',
  'state',
  'Karnataka',
  'succeeded',
  date '2025-11-18',
  0
);

insert into public.market_sync_runs (
  id, sync_key, scope, state_name, status, started_at, completed_at,
  required_from_date, required_through_date, records_upserted
) values (
  '8f000000-0000-4000-8000-000000000001',
  'test:phase-3oc-rollback-historical:r1',
  'state',
  'Karnataka',
  'succeeded',
  timestamptz '2025-11-18 00:00:00+00',
  timestamptz '2025-11-18 00:01:00+00',
  date '2025-11-18',
  date '2025-11-18',
  1
);

commit;
