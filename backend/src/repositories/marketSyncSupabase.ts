import { createClient, type SupabaseClient } from '@supabase/supabase-js';
import {
  MARKET_SYNC_DB_REQUEST_TIMEOUT_MS,
  type MarketCommodityUpsert,
  type MarketDatabaseUsage,
  type MarketLocationUpsert,
  type MarketSyncPageCommitResult,
  type MarketSyncRun,
  type MarketSyncState,
} from '../services/marketSyncEngine';
import { sanitizeGovernmentDiagnosticText } from '../services/governmentMarketDataProvider';
import type {
  HistoricalReplayDatabase,
  HistoricalReplayWindow,
  StoredMarketSourceIdentity,
} from '../services/marketHistoricalReplay';

const REPLAY_IDENTITY_PAGE_SIZE = 1_000;
const MAX_REPLAY_IDENTITY_ROWS = 20_000;
const MAX_REPLAY_IDENTITY_READ_MS = 120_000;

type Row = Record<string, unknown>;

function isRow(value: unknown): value is Row {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function requiredText(row: Row, field: string): string {
  const value = row[field];
  if (typeof value !== 'string' || value.length === 0) {
    throw new Error(`Supabase returned an invalid ${field} value.`);
  }
  return value;
}

function optionalText(row: Row, field: string): string | null {
  const value = row[field];
  if (value === null || value === undefined) return null;
  if (typeof value !== 'string') throw new Error(`Supabase returned an invalid ${field} value.`);
  return value;
}

function integerValue(value: unknown, field: string): number {
  const parsed = typeof value === 'number' ? value : typeof value === 'string' ? Number(value) : Number.NaN;
  if (!Number.isSafeInteger(parsed) || parsed < 0) throw new Error(`Supabase returned an invalid ${field} value.`);
  return parsed;
}

function nullableIntegerValue(value: unknown, field: string): number | null {
  if (value === null || value === undefined) return null;
  return integerValue(value, field);
}

function nullableNumberValue(value: unknown, field: string): number | null {
  if (value === null || value === undefined) return null;
  const parsed = typeof value === 'number' ? value : typeof value === 'string' ? Number(value) : Number.NaN;
  if (!Number.isFinite(parsed)) throw new Error(`Supabase returned an invalid ${field} value.`);
  return parsed;
}

function requiredRow(value: unknown, description: string): Row {
  if (!isRow(value)) throw new Error(`Supabase returned no ${description}.`);
  return value;
}

export function mapReturnedIds(
  value: unknown,
  keyField: 'normalized_name' | 'location_key',
  expectedKeys: Set<string>,
): Map<string, string> {
  if (!Array.isArray(value)) throw new Error('Supabase returned an invalid dimension upsert result.');
  const result = new Map<string, string>();
  for (const item of value) {
    const row = requiredRow(item, 'dimension row');
    const key = requiredText(row, keyField);
    const id = requiredText(row, 'id');
    if (!expectedKeys.has(key)) throw new Error(`Supabase returned an unexpected ${keyField}.`);
    if (result.has(key)) throw new Error(`Supabase returned a duplicate ${keyField}.`);
    result.set(key, id);
  }
  if (result.size !== expectedKeys.size) {
    throw new Error(`Supabase did not return every requested ${keyField}.`);
  }
  return result;
}

export function parseMarketSyncPageCommitResult(value: unknown): MarketSyncPageCommitResult {
  const rows = Array.isArray(value) ? value : [value];
  if (rows.length !== 1) throw new Error('Supabase returned an invalid market page mutation result.');
  const row = requiredRow(rows[0], 'market page mutation result');
  const result = {
    processedCandidates: integerValue(row.processed_candidates, 'processed_candidates'),
    priceRecordsInserted: integerValue(row.price_records_inserted, 'price_records_inserted'),
    priceRecordsUpdated: integerValue(row.price_records_updated, 'price_records_updated'),
    priceRecordsUnchanged: integerValue(row.price_records_unchanged, 'price_records_unchanged'),
  };
  if (result.processedCandidates !== result.priceRecordsInserted
    + result.priceRecordsUpdated
    + result.priceRecordsUnchanged) {
    throw new Error('Supabase returned inconsistent market page mutation counters.');
  }
  return result;
}

function requestSignal(signal?: AbortSignal): AbortSignal {
  return signal ?? new AbortController().signal;
}

export function createMarketSyncSupabaseClient(
  url: string,
  serviceRoleKey: string,
  options: { timeoutMs?: number; fetch?: typeof fetch } = {},
): SupabaseClient {
  const timeoutMs = options.timeoutMs ?? MARKET_SYNC_DB_REQUEST_TIMEOUT_MS;
  if (!Number.isSafeInteger(timeoutMs) || timeoutMs < 1) {
    throw new Error('Market synchronization database timeout must be a positive integer.');
  }
  return createClient(url, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false },
    ...(options.fetch ? { global: { fetch: options.fetch } } : {}),
    db: {
      timeout: timeoutMs,
      retry: false,
    },
  });
}

export function createMarketSyncDatabase(
  client: SupabaseClient,
): HistoricalReplayDatabase {
  const request = async <T>(
    operation: string,
    signal: AbortSignal | undefined,
    execute: (signal: AbortSignal) => PromiseLike<{ data: unknown; error: { message: string } | null }>,
    parse: (data: unknown) => T,
  ): Promise<T> => {
    const activeSignal = requestSignal(signal);
    try {
      const { data, error } = await execute(activeSignal);
      if (error) throw new Error(error.message);
      return parse(data);
    } catch (error) {
      throw new Error(`${operation} failed: ${sanitizeGovernmentDiagnosticText(error instanceof Error ? error.message : String(error))}`, { cause: error });
    }
  };
  const oneRow = (description: string) => (data: unknown) =>
    requiredRow(Array.isArray(data) ? data[0] : data, description);
  const booleanResult = (data: unknown): boolean => data === true;

  return {
    async getDatabaseUsage(signal): Promise<MarketDatabaseUsage> {
      return request('market_database_usage', signal,
        (activeSignal) => client.rpc('market_database_usage').abortSignal(activeSignal),
        (data) => {
          const row = oneRow('database usage result')(data);
          return {
            databaseName: requiredText(row, 'database_name'),
            sizeBytes: integerValue(row.size_bytes, 'size_bytes'),
            warningThresholdBytes: integerValue(row.warning_threshold_bytes, 'warning_threshold_bytes'),
            pauseThresholdBytes: integerValue(row.ingestion_pause_threshold_bytes, 'ingestion_pause_threshold_bytes'),
            measuredAt: requiredText(row, 'measured_at'),
          };
        });
    },

    async getSyncState(syncKey: string, signal): Promise<MarketSyncState | undefined> {
      return request('market_sync_state_read', signal,
        (activeSignal) => client
          .from('market_sync_state')
          .select('status,next_reporting_date,next_offset,last_run_id,next_attempt_at,lease_owner,lease_generation,lease_expires_at')
          .eq('sync_key', syncKey)
          .abortSignal(activeSignal)
          .maybeSingle(),
        (data) => {
          if (data === null) return undefined;
          const row = requiredRow(data, 'market sync state');
          return {
            status: requiredText(row, 'status'),
            next_reporting_date: requiredText(row, 'next_reporting_date'),
            next_offset: integerValue(row.next_offset, 'next_offset'),
            last_run_id: optionalText(row, 'last_run_id'),
            next_attempt_at: optionalText(row, 'next_attempt_at'),
            lease_owner: optionalText(row, 'lease_owner'),
            lease_generation: integerValue(row.lease_generation, 'lease_generation'),
            lease_expires_at: optionalText(row, 'lease_expires_at'),
          };
        });
    },

    async getRun(runId: string, signal): Promise<MarketSyncRun | undefined> {
      return request('market_sync_run_read', signal,
        (activeSignal) => client
          .from('market_sync_runs')
          .select('id,status,required_from_date,required_through_date,error_code,pages_succeeded,records_upserted,price_records_inserted,price_records_updated,price_records_unchanged')
          .eq('id', runId)
          .abortSignal(activeSignal)
          .maybeSingle(),
        (data) => {
          if (data === null) return undefined;
          const row = requiredRow(data, 'market sync run');
          return {
            id: requiredText(row, 'id'),
            status: requiredText(row, 'status'),
            required_from_date: optionalText(row, 'required_from_date'),
            required_through_date: optionalText(row, 'required_through_date'),
            error_code: optionalText(row, 'error_code'),
            pages_succeeded: integerValue(row.pages_succeeded, 'pages_succeeded'),
            records_upserted: integerValue(row.records_upserted, 'records_upserted'),
            price_records_inserted: nullableIntegerValue(row.price_records_inserted, 'price_records_inserted'),
            price_records_updated: nullableIntegerValue(row.price_records_updated, 'price_records_updated'),
            price_records_unchanged: nullableIntegerValue(row.price_records_unchanged, 'price_records_unchanged'),
          };
        });
    },

    async claimLease(syncKey, leaseOwner, leaseSeconds, signal) {
      return request('market_claim_sync_lease', signal,
        (activeSignal) => client.rpc('market_claim_sync_lease', {
          p_sync_key: syncKey,
          p_scope: 'state',
          p_state_name: 'Karnataka',
          p_lease_owner: leaseOwner,
          p_lease_seconds: leaseSeconds,
        }).abortSignal(activeSignal),
        (data) => data === null ? null : integerValue(data, 'lease_generation'));
    },

    async claimHistoricalReplayLease(syncKey, leaseOwner, leaseSeconds, signal) {
      return request('market_claim_historical_replay_lease', signal,
        (activeSignal) => client.rpc('market_claim_historical_replay_lease', {
          p_sync_key: syncKey,
          p_lease_owner: leaseOwner,
          p_lease_seconds: leaseSeconds,
        }).abortSignal(activeSignal),
        (data) => data === null ? null : integerValue(data, 'lease_generation'));
    },

    async initializeHistoricalReplay(replayId, startDate, throughDate, signal): Promise<HistoricalReplayWindow> {
      return request('market_initialize_historical_replay', signal,
        (activeSignal) => client.rpc('market_initialize_historical_replay', {
          p_replay_id: replayId,
          p_start_date: startDate,
          p_through_date: throughDate,
        }).abortSignal(activeSignal),
        (data) => {
          const row = oneRow('historical replay initialization result')(data);
          const initialized = row.initialized;
          if (typeof initialized !== 'boolean') {
            throw new Error('Supabase returned an invalid historical replay initialization status.');
          }
          return {
            replayId: requiredText(row, 'replay_id'),
            syncKey: requiredText(row, 'sync_key'),
            startDate: requiredText(row, 'start_date'),
            throughDate: requiredText(row, 'through_date'),
            initialized,
          };
        });
    },

    async getHistoricalReplayWindow(replayId, signal): Promise<HistoricalReplayWindow | undefined> {
      return request('market_get_historical_replay_window', signal,
        (activeSignal) => client.rpc('market_get_historical_replay_window', {
          p_replay_id: replayId,
        }).abortSignal(activeSignal),
        (data) => {
          if (data === null || (Array.isArray(data) && data.length === 0)) return undefined;
          const row = oneRow('historical replay window')(data);
          return {
            replayId: requiredText(row, 'replay_id'),
            syncKey: requiredText(row, 'sync_key'),
            startDate: requiredText(row, 'start_date'),
            throughDate: requiredText(row, 'through_date'),
            initialized: false,
          };
        });
    },

    async listStoredPriceIdentities(startDate, throughDate, resourceId, signal): Promise<StoredMarketSourceIdentity[]> {
      const startedAt = Date.now();
      const identities: StoredMarketSourceIdentity[] = [];
      const seenKeys = new Set<string>();
      for (let offset = 0; offset < MAX_REPLAY_IDENTITY_ROWS; offset += REPLAY_IDENTITY_PAGE_SIZE) {
        if (Date.now() - startedAt >= MAX_REPLAY_IDENTITY_READ_MS) {
          throw new Error('Stored market identity scan exceeded its two-minute execution budget.');
        }
        const page = await request('market_replay_stored_identity_page', signal,
          (activeSignal) => client
            .from('market_price_records')
            .select('reporting_date,source_record_key,observation_key,minimum_price,maximum_price,modal_price,original_unit')
            .eq('source', 'data.gov.in')
            .eq('source_resource_id', resourceId)
            .gte('reporting_date', startDate)
            .lte('reporting_date', throughDate)
            .order('reporting_date', { ascending: true })
            .order('source_record_key', { ascending: true })
            .range(offset, offset + REPLAY_IDENTITY_PAGE_SIZE - 1)
            .abortSignal(activeSignal),
          (data) => {
            if (!Array.isArray(data)) throw new Error('Supabase returned an invalid stored market identity page.');
            return data.map((item) => {
              const row = requiredRow(item, 'stored market identity');
              return {
                reportingDate: requiredText(row, 'reporting_date'),
                sourceRecordKey: requiredText(row, 'source_record_key'),
                observationKey: requiredText(row, 'observation_key'),
                minimumPrice: nullableNumberValue(row.minimum_price, 'minimum_price'),
                maximumPrice: nullableNumberValue(row.maximum_price, 'maximum_price'),
                modalPrice: nullableNumberValue(row.modal_price, 'modal_price'),
                originalUnit: optionalText(row, 'original_unit'),
              };
            });
          });
        for (const identity of page) {
          if (seenKeys.has(identity.sourceRecordKey)) {
            throw new Error('Supabase returned a duplicate source record key during historical reconciliation.');
          }
          seenKeys.add(identity.sourceRecordKey);
          identities.push(identity);
        }
        if (page.length < REPLAY_IDENTITY_PAGE_SIZE) return identities;
      }
      throw new Error(`Stored market identity scan reached its ${MAX_REPLAY_IDENTITY_ROWS}-row safety bound without proving the scan complete.`);
    },

    async insertRun(run, signal) {
      await request('market_sync_run_insert', signal,
        (activeSignal) => client.from('market_sync_runs').insert(run).abortSignal(activeSignal),
        () => undefined);
    },

    async beginRun(input, signal) {
      return request('market_begin_sync_run', signal,
        (activeSignal) => client.rpc('market_begin_sync_run', {
          p_sync_key: input.syncKey,
          p_lease_owner: input.leaseOwner,
          p_lease_generation: input.leaseGeneration,
          p_run_id: input.runId,
          p_required_through_date: input.requiredThroughDate,
        }).abortSignal(activeSignal),
        booleanResult);
    },

    async beginHistoricalReplayRun(input, signal) {
      return request('market_begin_historical_replay_run', signal,
        (activeSignal) => client.rpc('market_begin_historical_replay_run', {
          p_sync_key: input.syncKey,
          p_lease_owner: input.leaseOwner,
          p_lease_generation: input.leaseGeneration,
          p_run_id: input.runId,
          p_required_from_date: input.requiredFromDate,
          p_required_through_date: input.requiredThroughDate,
        }).abortSignal(activeSignal),
        booleanResult);
    },

    async renewLease(syncKey, leaseOwner, leaseGeneration, leaseSeconds, signal) {
      return request('market_renew_sync_lease', signal,
        (activeSignal) => client.rpc('market_renew_sync_lease', {
          p_sync_key: syncKey,
          p_lease_owner: leaseOwner,
          p_lease_generation: leaseGeneration,
          p_lease_seconds: leaseSeconds,
        }).abortSignal(activeSignal),
        booleanResult);
    },

    async upsertCommodities(rows: MarketCommodityUpsert[], signal) {
      const expectedKeys = new Set(rows.map((row) => row.normalized_name));
      if (expectedKeys.size !== rows.length) throw new Error('Commodity bulk upsert contains duplicate normalized_name keys.');
      return request('market_commodities_bulk_upsert', signal,
        (activeSignal) => client.rpc('market_upsert_commodities_v2', {
          p_rows: rows,
        }).abortSignal(activeSignal),
        (data) => mapReturnedIds(data, 'normalized_name', expectedKeys));
    },

    async upsertLocations(rows: MarketLocationUpsert[], signal) {
      const expectedKeys = new Set(rows.map((row) => row.location_key));
      if (expectedKeys.size !== rows.length) throw new Error('Location bulk upsert contains duplicate location_key values.');
      return request('market_locations_bulk_upsert', signal,
        (activeSignal) => client.rpc('market_upsert_locations_v2', {
          p_rows: rows,
        }).abortSignal(activeSignal),
        (data) => mapReturnedIds(data, 'location_key', expectedKeys));
    },

    async commitPage(input, signal) {
      return request('market_commit_sync_page_v2', signal,
        (activeSignal) => client.rpc('market_commit_sync_page_v2', {
          p_sync_key: input.syncKey,
          p_lease_owner: input.leaseOwner,
          p_lease_generation: input.leaseGeneration,
          p_run_id: input.runId,
          p_expected_reporting_date: input.expectedDate,
          p_expected_offset: input.expectedOffset,
          p_source_total: input.sourceTotal,
          p_returned_record_count: input.returnedRecordCount,
          p_rejected_record_count: input.rejectedRecordCount,
          p_deduplicated_record_count: input.deduplicatedRecordCount,
          p_records: input.records,
          p_next_reporting_date: input.nextDate,
          p_next_offset: input.nextOffset,
        }).abortSignal(activeSignal),
        parseMarketSyncPageCommitResult);
    },

    async recordPageFailure(input, signal) {
      return request('market_record_sync_page_failure', signal,
        (activeSignal) => client.rpc('market_record_sync_page_failure', {
          p_sync_key: input.syncKey,
          p_lease_owner: input.leaseOwner,
          p_lease_generation: input.leaseGeneration,
          p_run_id: input.runId,
          p_error_code: input.errorCode,
          p_error_message: input.errorMessage,
        }).abortSignal(activeSignal),
        booleanResult);
    },

    async releaseLease(input, signal) {
      return request('market_release_sync_lease', signal,
        (activeSignal) => client.rpc('market_release_sync_lease', {
          p_sync_key: input.syncKey,
          p_lease_owner: input.leaseOwner,
          p_lease_generation: input.leaseGeneration,
          p_run_id: input.runId,
          p_final_status: input.finalStatus,
          p_error_code: input.errorCode,
          p_error_message: input.errorMessage,
          p_next_attempt_at: input.nextAttemptAt,
        }).abortSignal(activeSignal),
        booleanResult);
    },
  };
}
