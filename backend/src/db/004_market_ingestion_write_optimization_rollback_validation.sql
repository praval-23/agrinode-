\set ON_ERROR_STOP on
\if :{?validation_phase}
\else
\echo 'validation_phase must be post_rollback or post_reapplication'
\quit 3
\endif
select pg_catalog.set_config('agri.expected_database', :'expected_database', false);
select pg_catalog.set_config('agri.expected_data_dir', :'expected_data_dir', false);
select pg_catalog.set_config('agri.expected_port', :'expected_port', false);
select pg_catalog.set_config('agri.validation_phase', :'validation_phase', false);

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
    or pg_catalog.current_setting('agri.expected_port')::integer <> 55444
    or pg_catalog.current_setting('port')::integer <> 55444
    or pg_catalog.current_setting('server_version_num') <> '170012'
    or pg_catalog.inet_server_addr() <> '127.0.0.1'::inet
    or replace(pg_catalog.current_setting('data_directory'), chr(92), '/')
      <> v_expected_data_dir then
    raise exception 'Rollback validation requires the exact isolated rollback target identity';
  end if;
end;
$target_guard$;

do $rollback_assertions$
declare
  v_phase text := pg_catalog.current_setting('agri.validation_phase');
  v_legacy regprocedure := pg_catalog.to_regprocedure(
    'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
  );
  v_v2 regprocedure := pg_catalog.to_regprocedure(
    'public.market_commit_sync_page_v2(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
  );
  v_sample_run uuid;
  v_inserted integer;
  v_updated integer;
  v_unchanged integer;
begin
  if v_phase = 'post_rollback' then
    if v_legacy is null or v_v2 is not null
      or pg_catalog.to_regprocedure(
        'public.market_commit_sync_page_legacy_impl_004(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
      ) is not null
      or pg_catalog.to_regprocedure('public.market_upsert_commodities_v2(jsonb)') is not null
      or pg_catalog.to_regprocedure('public.market_upsert_locations_v2(jsonb)') is not null
      or pg_catalog.pg_get_function_result(v_legacy::oid) <> 'integer'
      or not pg_catalog.has_function_privilege('service_role', v_legacy, 'EXECUTE')
      or pg_catalog.has_function_privilege('anon', v_legacy, 'EXECUTE')
      or pg_catalog.has_function_privilege('authenticated', v_legacy, 'EXECUTE') then
      raise exception 'Rollback did not restore the legacy integer RPC and its service_role-only grant';
    end if;

    if pg_catalog.col_description(
      'public.market_price_records'::regclass,
      (select attribute.attnum from pg_catalog.pg_attribute as attribute
       where attribute.attrelid = 'public.market_price_records'::regclass
         and attribute.attname = 'last_retrieved_at')
    ) is not null
      or pg_catalog.col_description(
        'public.market_price_records'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_price_records'::regclass
           and attribute.attname = 'last_sync_run_id')
      ) is not null
      or pg_catalog.col_description(
        'public.market_commodities'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_commodities'::regclass
           and attribute.attname = 'last_seen_at')
      ) is not null
      or pg_catalog.col_description(
        'public.market_locations'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_locations'::regclass
           and attribute.attname = 'last_seen_at')
      ) is not null
      or pg_catalog.col_description(
        'public.market_sync_runs'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_runs'::regclass
           and attribute.attname = 'from_reporting_date')
      ) is not null
      or pg_catalog.col_description(
        'public.market_sync_runs'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_runs'::regclass
           and attribute.attname = 'through_reporting_date')
      ) is not null
      or pg_catalog.col_description(
        'public.market_sync_state'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_state'::regclass
           and attribute.attname = 'latest_reporting_date')
      ) is not null
      or pg_catalog.col_description(
        'public.market_sync_runs'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_runs'::regclass
           and attribute.attname = 'coverage_from_reporting_date')
      ) not like 'NULL after Migration 004 rollback%'
      or pg_catalog.col_description(
        'public.market_sync_state'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_state'::regclass
           and attribute.attname = 'latest_covered_reporting_date')
      ) not like 'NULL after Migration 004 rollback%'
      or pg_catalog.col_description(
        'public.market_sync_runs'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_runs'::regclass
           and attribute.attname = 'price_records_inserted')
      ) not like 'NULL means the actual price mutation breakdown is unavailable%'
      or pg_catalog.col_description(
        'public.market_sync_runs'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_runs'::regclass
           and attribute.attname = 'coverage_through_reporting_date')
      ) not like 'NULL after Migration 004 rollback%' then
      raise exception 'Rollback did not clear or correctly describe Migration 004 metadata';
    end if;

    if exists (
      select 1
      from information_schema.columns as column_info
      where column_info.table_schema = 'public'
        and column_info.table_name = 'market_sync_runs'
        and column_info.column_name in (
          'price_records_inserted', 'price_records_updated', 'price_records_unchanged'
        )
        and column_info.column_default is not null
    ) or not exists (
      select 1
      from public.market_sync_runs as run
      where run.price_records_inserted is not null
         or run.price_records_updated is not null
         or run.price_records_unchanged is not null
    ) then
      raise exception 'Rollback counters have defaults or no retained exact Migration 004 history';
    end if;

    if not exists (
      select 1
      from public.market_sync_runs as run
      where run.sync_key = 'test:phase-3oc-rollback-historical:r1'
        and run.price_records_inserted is null
        and run.price_records_updated is null
        and run.price_records_unchanged is null
    ) then
      raise exception 'Pre-migration historical mutation counters must remain NULL after rollback';
    end if;

    if (select count(*) from public.market_sync_runs
        where coverage_from_reporting_date is not null
           or coverage_through_reporting_date is not null) > 0
      or (select count(*) from public.market_sync_state
          where latest_covered_reporting_date is not null) > 0 then
      raise exception 'Legacy synchronization coverage fields were not cleared';
    end if;

    if not exists (
      select 1
      from pg_catalog.pg_trigger as trigger_row
      where trigger_row.tgrelid = 'public.market_sync_runs'::regclass
        and trigger_row.tgname = 'market_sync_runs_invalidate_mutation_counters_trg'
        and not trigger_row.tgisinternal
        and trigger_row.tgfoid = pg_catalog.to_regprocedure(
          'public.market_sync_runs_invalidate_mutation_counters()'
        )::oid
    ) then
      raise exception 'Rollback mutation-counter invalidation trigger is missing';
    end if;
    if pg_catalog.has_function_privilege(
      'service_role',
      'public.market_sync_runs_invalidate_mutation_counters()',
      'EXECUTE'
    ) then
      raise exception 'Rollback trigger helper must remain non-callable by service_role';
    end if;

    select run.id into v_sample_run
    from public.market_sync_runs as run
    where run.price_records_inserted is not null
       or run.price_records_updated is not null
       or run.price_records_unchanged is not null
    order by run.started_at
    limit 1;
    if v_sample_run is null then
      raise exception 'Rollback rehearsal requires at least one isolated fixture run';
    end if;
    update public.market_sync_runs as run
    set records_upserted = run.records_upserted + 1
    where run.id = v_sample_run;
    select run.price_records_inserted, run.price_records_updated, run.price_records_unchanged
      into v_inserted, v_updated, v_unchanged
    from public.market_sync_runs as run
    where run.id = v_sample_run;
    if v_inserted is not null or v_updated is not null or v_unchanged is not null then
      raise exception 'A legacy records_upserted update left misleading actual-mutation counters';
    end if;
  elsif v_phase = 'post_reapplication' then
    if v_legacy is null or v_v2 is null
      or pg_catalog.pg_get_function_result(v_legacy::oid) <> 'integer'
      or pg_catalog.obj_description(v_legacy::oid, 'pg_proc')
        not like 'Backward-compatible integer-returning wrapper%'
      or pg_catalog.to_regprocedure('public.market_upsert_commodities_v2(jsonb)') is null
      or pg_catalog.to_regprocedure('public.market_upsert_locations_v2(jsonb)') is null
      or not pg_catalog.has_function_privilege('service_role', v_v2, 'EXECUTE')
      or not pg_catalog.has_function_privilege('service_role', v_legacy, 'EXECUTE')
      or pg_catalog.has_function_privilege(
        'service_role',
        'public.market_commit_sync_page_legacy_impl_004(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)',
        'EXECUTE'
      )
      or pg_catalog.to_regprocedure(
        'public.market_commit_sync_page_legacy_impl_004(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
      ) is null
      or pg_catalog.to_regprocedure('public.market_sync_runs_invalidate_mutation_counters()') is not null then
      raise exception 'Reapplication did not restore the V2 RPCs, legacy wrapper, grants, or implementation boundary';
    end if;

    if exists (
      select 1
      from information_schema.columns as column_info
      where column_info.table_schema = 'public'
        and column_info.table_name = 'market_sync_runs'
        and column_info.column_name in (
          'price_records_inserted', 'price_records_updated', 'price_records_unchanged'
        )
        and (
          column_info.column_default is distinct from '0'
          or column_info.is_nullable <> 'YES'
        )
    ) then
      raise exception 'Reapplication did not restore nullable mutation counters with additive defaults';
    end if;

    if exists (
      select 1
      from public.market_sync_runs as run
      where run.sync_key like 'test:phase-3oc-rollback-historical:%'
        and (
          run.price_records_inserted is not null
          or run.price_records_updated is not null
          or run.price_records_unchanged is not null
        )
    ) then
      raise exception 'Reapplication fabricated exact mutation counters for historical runs';
    end if;

    if exists (
      select 1
      from public.market_sync_runs as run
      where run.sync_key like 'test:phase-3oc-rollback-historical:%'
        and (
          run.coverage_from_reporting_date is not null
          or run.coverage_through_reporting_date is not null
        )
    ) or exists (
      select 1
      from public.market_sync_state as state
      where state.sync_key like 'test:phase-3oc-rollback-historical:%'
        and state.latest_covered_reporting_date is not null
    ) then
      raise exception 'Reapplication fabricated coverage for runs checked by legacy synchronization';
    end if;

    if pg_catalog.col_description(
      'public.market_price_records'::regclass,
      (select attribute.attnum from pg_catalog.pg_attribute as attribute
       where attribute.attrelid = 'public.market_price_records'::regclass
         and attribute.attname = 'last_retrieved_at')
    ) not like '%not an exact last-observed timestamp%'
      or pg_catalog.col_description(
        'public.market_price_records'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_price_records'::regclass
           and attribute.attname = 'last_sync_run_id')
      ) not like '%not the last run that observed it%'
      or pg_catalog.col_description(
        'public.market_commodities'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_commodities'::regclass
           and attribute.attname = 'last_seen_at')
      ) not like '%run coverage is authoritative%'
      or pg_catalog.col_description(
        'public.market_locations'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_locations'::regclass
           and attribute.attname = 'last_seen_at')
      ) not like '%run coverage is authoritative%'
      or pg_catalog.col_description(
        'public.market_sync_runs'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_runs'::regclass
           and attribute.attname = 'coverage_from_reporting_date')
      ) not like '%including dates with no price records%'
      or pg_catalog.col_description(
        'public.market_sync_state'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_state'::regclass
           and attribute.attname = 'latest_covered_reporting_date')
      ) not like '%including dates with no price records%'
      or pg_catalog.col_description(
        'public.market_sync_runs'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_runs'::regclass
           and attribute.attname = 'coverage_through_reporting_date')
      ) not like '%including dates with no price records%'
      or pg_catalog.col_description(
        'public.market_sync_runs'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_runs'::regclass
           and attribute.attname = 'from_reporting_date')
      ) not like 'Earliest reporting date with at least one valid unique price candidate%'
      or pg_catalog.col_description(
        'public.market_sync_state'::regclass,
        (select attribute.attnum from pg_catalog.pg_attribute as attribute
         where attribute.attrelid = 'public.market_sync_state'::regclass
           and attribute.attname = 'latest_reporting_date')
      ) not like 'Latest reporting date with at least one valid unique price candidate%' then
      raise exception 'Reapplication did not restore accurate material-write metadata comments';
    end if;
  else
    raise exception 'validation_phase must be post_rollback or post_reapplication';
  end if;
end;
$rollback_assertions$;

select pg_catalog.current_setting('agri.validation_phase') || ' assertions passed';

rollback;
