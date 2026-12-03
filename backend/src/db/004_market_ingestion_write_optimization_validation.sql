-- Read-only catalog validation for Migration 004.
-- Run only against the approved isolated PostgreSQL 17 validation database.

\set ON_ERROR_STOP on
select pg_catalog.set_config('agri.expected_database', :'expected_database', false);
select pg_catalog.set_config('agri.expected_data_dir', :'expected_data_dir', false);
select pg_catalog.set_config('agri.expected_port', :'expected_port', false);

do $catalog_assertions$
declare
  v_expected_database text := pg_catalog.current_setting('agri.expected_database');
  v_expected_port integer := pg_catalog.current_setting('agri.expected_port')::integer;
  v_expected_data_dir text := replace(
    pg_catalog.current_setting('agri.expected_data_dir'), chr(92), '/'
  );
  v_actual_data_dir text := replace(
    pg_catalog.current_setting('data_directory'), chr(92), '/'
  );
  v_signature regprocedure;
  v_definition text;
  v_result text;
  v_is_security_definer boolean;
  v_function_config text[];
  v_business_field text;
  v_dimension_fields text[];
  v_expected_indexes text[] := array[
    'market_price_records_pkey',
    'market_price_records_source_key_unique',
    'market_price_records_commodity_date_idx',
    'market_price_records_location_date_idx',
    'market_price_records_retrieved_idx',
    'market_price_records_last_sync_run_idx',
    'market_price_records_observation_idx',
    'market_price_records_verified_price_idx',
    'market_price_records_retention_idx'
  ];
  v_actual_indexes text[];
begin
  if v_expected_database !~ '^agrinode_market_write_treatment_(5|10000|50000)_r[1-3]$'
    or pg_catalog.current_database() <> v_expected_database
    or v_expected_port <> 55443
    or pg_catalog.current_setting('port')::integer <> v_expected_port
    or pg_catalog.current_setting('server_version_num') <> '170012'
    or pg_catalog.inet_server_addr() <> '127.0.0.1'::inet
    or v_actual_data_dir <> v_expected_data_dir then
    raise exception 'Catalog validation requires the exact isolated treatment target identity';
  end if;

  if not exists (
    select 1
    from pg_catalog.pg_constraint as identity_constraint
    where identity_constraint.conrelid = 'public.market_price_records'::regclass
      and identity_constraint.conname = 'market_price_records_source_key_unique'
      and identity_constraint.contype = 'u'
      and (
        select pg_catalog.array_agg(attribute.attname order by key_column.ordinality)
        from pg_catalog.unnest(identity_constraint.conkey)
          with ordinality as key_column(attnum, ordinality)
        join pg_catalog.pg_attribute as attribute
          on attribute.attrelid = identity_constraint.conrelid
         and attribute.attnum = key_column.attnum
      ) = array['source', 'source_resource_id', 'source_record_key']::name[]
  ) then
    raise exception 'Price source identity constraint or ordered columns differ from the approved contract';
  end if;

  if not exists (
    select 1
    from pg_catalog.pg_constraint as identity_constraint
    where identity_constraint.conrelid = 'public.market_commodities'::regclass
      and identity_constraint.conname = 'market_commodities_normalized_name_key'
      and identity_constraint.contype = 'u'
      and pg_catalog.pg_get_constraintdef(identity_constraint.oid)
        = 'UNIQUE (normalized_name)'
  ) or not exists (
    select 1
    from pg_catalog.pg_constraint as identity_constraint
    where identity_constraint.conrelid = 'public.market_locations'::regclass
      and identity_constraint.conname = 'market_locations_location_key_key'
      and identity_constraint.contype = 'u'
      and pg_catalog.pg_get_constraintdef(identity_constraint.oid)
        = 'UNIQUE (location_key)'
  ) then
    raise exception 'Commodity or location natural-key constraint differs from the approved schema';
  end if;

  select pg_catalog.array_agg(index_name order by index_name)
  into v_actual_indexes
  from (
    select index_relation.relname as index_name
    from pg_catalog.pg_index as index_definition
    join pg_catalog.pg_class as table_relation
      on table_relation.oid = index_definition.indrelid
    join pg_catalog.pg_namespace as table_namespace
      on table_namespace.oid = table_relation.relnamespace
    join pg_catalog.pg_class as index_relation
      on index_relation.oid = index_definition.indexrelid
    where table_namespace.nspname = 'public'
      and table_relation.relname = 'market_price_records'
  ) as indexes;

  if v_actual_indexes is distinct from (
    select pg_catalog.array_agg(index_name order by index_name)
    from pg_catalog.unnest(v_expected_indexes) as expected(index_name)
  ) then
    raise exception 'Market price index inventory changed; inspect before proceeding';
  end if;

  if pg_catalog.has_table_privilege('service_role', 'public.market_price_records', 'INSERT')
    or pg_catalog.has_table_privilege('service_role', 'public.market_price_records', 'UPDATE')
    or pg_catalog.has_table_privilege('service_role', 'public.market_price_records', 'DELETE')
    or pg_catalog.has_table_privilege('service_role', 'public.market_price_records', 'TRUNCATE') then
    raise exception 'service_role has direct market price mutation privileges';
  end if;

  v_signature := pg_catalog.to_regprocedure(
    'public.market_commit_sync_page_v2(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)'
  );
  if v_signature is null then
    raise exception 'V2 market page RPC is missing';
  end if;
  select pg_catalog.pg_get_function_result(procedure.oid),
         pg_catalog.pg_get_functiondef(procedure.oid),
         procedure.prosecdef,
         procedure.proconfig
  into v_result, v_definition, v_is_security_definer, v_function_config
  from pg_catalog.pg_proc as procedure
  where procedure.oid = v_signature;
  if v_result <> 'TABLE(processed_candidates integer, price_records_inserted integer, price_records_updated integer, price_records_unchanged integer)'
    or not v_is_security_definer
    or v_function_config is null
    or not (v_function_config @> array['search_path=pg_catalog'])
    or pg_catalog.strpos(v_definition, 'market_price_records_source_key_unique') = 0
    or pg_catalog.strpos(pg_catalog.upper(v_definition), 'IS DISTINCT FROM') = 0
    or pg_catalog.strpos(v_definition, 'pg_advisory_xact_lock(1095583041, 1296849986)') = 0
    or pg_catalog.strpos(v_definition, 'MARKET_INGESTION_PAUSED_STORAGE_LIMIT') = 0
    or pg_catalog.strpos(v_definition, 'transaction_isolation') = 0
    or pg_catalog.strpos(v_definition, 'v_write_candidates') = 0
    or pg_catalog.strpos(pg_catalog.lower(v_definition),
      'coalesce(candidate.variety, ''unknown'')') = 0
    or pg_catalog.strpos(pg_catalog.lower(v_definition),
      'coalesce(candidate.unit_verified, false)') = 0
    or pg_catalog.strpos(v_definition, '23502') = 0
    or pg_catalog.strpos(v_definition, '23514') = 0
    or pg_catalog.strpos(v_definition, '23503') = 0
    or pg_catalog.strpos(v_definition, 'Price candidate is missing a required market price field') = 0
    or pg_catalog.strpos(v_definition, 'Price candidate violates a market price check constraint') = 0
    or pg_catalog.strpos(v_definition, 'Price candidate references a missing commodity or market location') = 0
    or pg_catalog.strpos(v_definition, 'classified_candidates as') = 0
    or pg_catalog.strpos(v_definition, 'Price candidate is missing a required market price field')
      > pg_catalog.strpos(v_definition, 'classified_candidates as')
    or pg_catalog.strpos(v_definition, 'Price candidate violates a market price check constraint')
      > pg_catalog.strpos(v_definition, 'classified_candidates as')
    or pg_catalog.strpos(v_definition, 'Price candidate references a missing commodity or market location')
      > pg_catalog.strpos(v_definition, 'classified_candidates as') then
    raise exception 'V2 RPC result, conditional write, serialization lock, or storage guard differs from the approved contract';
  end if;

  foreach v_business_field in array array[
    'commodity_id', 'market_location_id', 'variety', 'grade',
    'reporting_date', 'minimum_price', 'maximum_price', 'modal_price',
    'original_unit', 'unit_verified', 'source', 'source_resource_id',
    'source_record_id', 'observation_key', 'source_record_key'
  ] loop
    if pg_catalog.strpos(v_definition, 'stored.' || v_business_field) = 0
      or pg_catalog.strpos(v_definition, 'candidate.' || v_business_field) = 0 then
      raise exception 'V2 null-safe business comparison omits field %', v_business_field;
    end if;
  end loop;

  if pg_catalog.strpos(pg_catalog.lower(v_definition), 'first_retrieved_at = excluded') > 0 then
    raise exception 'V2 upsert must preserve first_retrieved_at';
  end if;

  v_signature := pg_catalog.to_regprocedure(
    'public.market_upsert_commodities_v2(jsonb)'
  );
  if v_signature is null then
    raise exception 'Conditional commodity upsert RPC is missing';
  end if;
  select pg_catalog.pg_get_function_result(procedure.oid),
         pg_catalog.pg_get_functiondef(procedure.oid),
         procedure.prosecdef,
         procedure.proconfig
  into v_result, v_definition, v_is_security_definer, v_function_config
  from pg_catalog.pg_proc as procedure
  where procedure.oid = v_signature;
  if v_result <> 'TABLE(normalized_name text, id uuid)'
    or not v_is_security_definer
    or v_function_config is null
    or not (v_function_config @> array['search_path=pg_catalog'])
    or pg_catalog.strpos(
      pg_catalog.lower(v_definition),
      'on conflict on constraint market_commodities_normalized_name_key'
    ) = 0
    or pg_catalog.strpos(
      pg_catalog.lower(v_definition),
      'where stored.canonical_name is distinct from excluded.canonical_name'
    ) = 0
    or pg_catalog.strpos(v_definition, 'commodity.normalized_name') = 0
    or pg_catalog.strpos(v_definition, 'commodity.id') = 0 then
    raise exception 'Conditional commodity upsert or complete ID resolution differs from the approved contract';
  end if;

  v_signature := pg_catalog.to_regprocedure(
    'public.market_upsert_locations_v2(jsonb)'
  );
  if v_signature is null then
    raise exception 'Conditional location upsert RPC is missing';
  end if;
  select pg_catalog.pg_get_function_result(procedure.oid),
         pg_catalog.pg_get_functiondef(procedure.oid),
         procedure.prosecdef,
         procedure.proconfig
  into v_result, v_definition, v_is_security_definer, v_function_config
  from pg_catalog.pg_proc as procedure
  where procedure.oid = v_signature;
  if v_result <> 'TABLE(location_key text, id uuid)'
    or not v_is_security_definer
    or v_function_config is null
    or not (v_function_config @> array['search_path=pg_catalog'])
    or pg_catalog.strpos(
      pg_catalog.lower(v_definition),
      'on conflict on constraint market_locations_location_key_key'
    ) = 0
    or pg_catalog.strpos(v_definition, 'is distinct from') = 0
    or pg_catalog.strpos(v_definition, 'location.location_key') = 0
    or pg_catalog.strpos(v_definition, 'location.id') = 0 then
    raise exception 'Conditional location upsert or complete ID resolution differs from the approved contract';
  end if;

  v_dimension_fields := array[
    'market_name', 'normalized_market_name', 'district', 'normalized_district',
    'state', 'normalized_state', 'market_code', 'district_code', 'state_code',
    'latitude', 'longitude', 'source'
  ];
  foreach v_business_field in array v_dimension_fields loop
    if pg_catalog.strpos(v_definition, 'stored.' || v_business_field) = 0
      or pg_catalog.strpos(v_definition, 'excluded.' || v_business_field) = 0 then
      raise exception 'Conditional location comparison omits material field %', v_business_field;
    end if;
  end loop;

  if pg_catalog.has_table_privilege('service_role', 'public.market_price_records', 'INSERT')
    or pg_catalog.has_table_privilege('service_role', 'public.market_price_records', 'UPDATE')
    or pg_catalog.has_table_privilege('service_role', 'public.market_price_records', 'DELETE')
    or pg_catalog.has_table_privilege('service_role', 'public.market_price_records', 'TRUNCATE')
    or exists (
      select 1
      from pg_catalog.pg_trigger as trigger_row
      where trigger_row.tgrelid = 'public.market_price_records'::regclass
        and not trigger_row.tgisinternal
    )
    or exists (
      select 1
      from pg_catalog.pg_rewrite as rewrite_rule
      where rewrite_rule.ev_class = 'public.market_price_records'::regclass
        and rewrite_rule.rulename <> '_RETURN'
    ) then
    raise exception 'Price-table write permissions, triggers, or rules invalidate the serialized write contract';
  end if;

  if pg_catalog.has_function_privilege(
    'service_role',
    'public.market_commit_sync_page_legacy_impl_004(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)',
    'EXECUTE'
  ) then
    raise exception 'service_role can bypass the optimized V2 page RPC';
  end if;

  if not pg_catalog.has_function_privilege(
    'service_role',
    'public.market_commit_sync_page(text,uuid,bigint,uuid,date,integer,bigint,integer,integer,integer,jsonb,date,integer)',
    'EXECUTE'
  ) then
    raise exception 'Backward-compatible legacy page RPC is not executable by service_role';
  end if;

  if not pg_catalog.has_function_privilege('service_role', 'public.market_upsert_commodities_v2(jsonb)', 'EXECUTE')
    or not pg_catalog.has_function_privilege('service_role', 'public.market_upsert_locations_v2(jsonb)', 'EXECUTE') then
    raise exception 'Conditional dimension RPC grants are incomplete';
  end if;

  if not exists (
    select 1
    from information_schema.columns as column_info
    where column_info.table_schema = 'public'
      and column_info.table_name = 'market_sync_runs'
      and column_info.column_name = 'price_records_inserted'
      and column_info.is_nullable = 'YES'
      and column_info.column_default = '0'
  ) or not exists (
    select 1
    from information_schema.columns as column_info
    where column_info.table_schema = 'public'
      and column_info.table_name = 'market_sync_runs'
      and column_info.column_name = 'coverage_from_reporting_date'
  ) or not exists (
    select 1
    from information_schema.columns as column_info
    where column_info.table_schema = 'public'
      and column_info.table_name = 'market_sync_state'
      and column_info.column_name = 'latest_covered_reporting_date'
  ) then
    raise exception 'Mutation counters or explicit coverage fields are missing';
  end if;

  if not exists (
    select 1
    from pg_catalog.pg_constraint as counter_constraint
    where counter_constraint.conrelid = 'public.market_sync_runs'::regclass
      and counter_constraint.conname = 'market_sync_runs_price_mutation_counters_check'
      and counter_constraint.contype = 'c'
  ) then
    raise exception 'Mutation counters are not constrained to reconcile with committed candidates';
  end if;
end;
$catalog_assertions$;

select
  procedure_namespace.nspname as schema_name,
  procedure.proname as function_name,
  procedure.prokind as function_kind,
  procedure.prosecdef as security_definer,
  pg_catalog.pg_get_function_identity_arguments(procedure.oid) as identity_arguments,
  pg_catalog.has_function_privilege(
    'service_role',
    procedure.oid,
    'EXECUTE'
  ) as service_role_can_execute
from pg_catalog.pg_proc as procedure
join pg_catalog.pg_namespace as procedure_namespace
  on procedure_namespace.oid = procedure.pronamespace
where procedure_namespace.nspname = 'public'
  and (
    pg_catalog.strpos(
      pg_catalog.lower(procedure.prosrc), 'insert into public.market_price_records'
    ) > 0
    or pg_catalog.strpos(
      pg_catalog.lower(procedure.prosrc), 'update public.market_price_records'
    ) > 0
    or pg_catalog.strpos(
      pg_catalog.lower(procedure.prosrc), 'delete from public.market_price_records'
    ) > 0
  )
order by procedure.proname;

select
  table_name,
  column_name,
  is_nullable,
  column_default
from information_schema.columns
where table_schema = 'public'
  and (
    (table_name = 'market_sync_runs' and column_name in (
      'records_upserted',
      'price_records_inserted',
      'price_records_updated',
      'price_records_unchanged',
      'from_reporting_date',
      'through_reporting_date',
      'coverage_from_reporting_date',
      'coverage_through_reporting_date'
    ))
    or (table_name = 'market_sync_state' and column_name in (
      'latest_reporting_date',
      'latest_covered_reporting_date'
    ))
  )
order by table_name, ordinal_position;
