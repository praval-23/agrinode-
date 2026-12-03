-- DRAFT ONLY: destructive rollback for 002_market_intelligence.sql.
-- Run only with explicit approval; this permanently deletes V4 market data.
-- Existing commerce tables and records are not referenced or modified.

begin;

drop function if exists public.market_prune_sync_runs();
drop function if exists public.market_prune_price_records();
drop function if exists public.market_database_usage();
drop function if exists public.market_record_sync_page_failure(text, uuid, bigint, uuid, text, text);
drop function if exists public.market_commit_sync_page(text, uuid, bigint, uuid, date, integer, bigint, integer, integer, integer, jsonb, date, integer);
drop function if exists public.market_release_sync_lease(text, uuid, bigint, uuid, text, text, text, timestamptz);
drop function if exists public.market_renew_sync_lease(text, uuid, bigint, integer);
drop function if exists public.market_begin_sync_run(text, uuid, bigint, uuid, date);
drop function if exists public.market_claim_sync_lease(text, text, text, uuid, integer);

drop table if exists public.market_sync_state;
drop table if exists public.market_price_records;
drop table if exists public.market_sync_runs;
drop table if exists public.market_locations;
drop table if exists public.market_commodity_aliases;
drop table if exists public.market_commodities;

commit;
