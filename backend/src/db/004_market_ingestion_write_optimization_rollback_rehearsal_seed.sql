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
    raise exception 'Rollback rehearsal seed requires the exact isolated rollback target identity';
  end if;

  if pg_catalog.to_regprocedure(
    'public.market_commit_sync_page_v2(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
  ) is null
    or not exists (
      select 1
      from public.market_sync_runs as run
      where run.sync_key = 'test:phase-3oc-rollback-historical:r1'
        and run.price_records_inserted is null
        and run.price_records_updated is null
        and run.price_records_unchanged is null
    )
    or exists (
      select 1
      from public.market_sync_runs as run
      where run.sync_key = 'test:phase-3oc-rollback-mutation:r1'
    ) then
    raise exception 'Rollback rehearsal seed requires migration 004 and the historical NULL-counter sentinel';
  end if;
end;
$target_guard$;

insert into public.market_sync_runs (
  id, sync_key, scope, state_name, status, started_at, completed_at,
  required_from_date, required_through_date, from_reporting_date,
  through_reporting_date, records_upserted, price_records_inserted,
  price_records_updated, price_records_unchanged,
  coverage_from_reporting_date, coverage_through_reporting_date
) values (
  '8f000000-0000-4000-8000-000000000002',
  'test:phase-3oc-rollback-mutation:r1',
  'state',
  'Karnataka',
  'succeeded',
  timestamptz '2025-11-19 00:00:00+00',
  timestamptz '2025-11-19 00:01:00+00',
  date '2025-11-19',
  date '2025-11-19',
  date '2025-11-19',
  date '2025-11-19',
  1,
  1,
  0,
  0,
  date '2025-11-19',
  date '2025-11-19'
);

insert into public.market_sync_state (
  sync_key, scope, state_name, status, next_reporting_date, next_offset,
  latest_covered_reporting_date, last_run_id
) values (
  'test:phase-3oc-rollback-mutation:r1',
  'state',
  'Karnataka',
  'succeeded',
  date '2025-11-20',
  0,
  date '2025-11-19',
  '8f000000-0000-4000-8000-000000000002'
);

commit;
