import { createHash, randomUUID } from 'node:crypto';
import {
  GovernmentMarketDataError,
  normalizeGovernmentRecordForSync,
  sanitizeGovernmentDiagnosticText,
  type GovernmentPage,
  type GovernmentSyncRecord,
} from './governmentMarketDataProvider';
import { rawGovernmentRecordFingerprint } from './marketSourceReconciliation';

export const MARKET_SYNC_LIMITS = {
  warningStorageBytes: 350_000_000,
  pauseStorageBytes: 400_000_000,
  pageSize: 1_000,
  maxPages: 24,
  maxRequests: 36,
  maxRecords: 10_000,
  maxDurationMs: 10 * 60 * 1000,
  leaseSeconds: 600,
  maxRetries: 2,
} as const;

export const MARKET_SYNC_DIMENSION_BATCH_SIZE = 100;
export const MARKET_SYNC_DB_REQUEST_TIMEOUT_MS = 30_000;
export const MARKET_SYNC_DB_CLEANUP_TIMEOUT_MS = 10_000;

export const MARKET_SYNC_KEY = 'state:karnataka';
export const PILOT_PROJECT_REF = 'bnpmvhlbvvughfbpeeuj';
export const PRODUCTION_PROJECT_REF = 'rheacskuxmrxcoxvycmf';

export type MarketSyncState = {
  status: string;
  next_reporting_date: string;
  next_offset: number;
  last_run_id: string | null;
  next_attempt_at: string | null;
  lease_owner?: string | null;
  lease_generation?: number;
  lease_expires_at?: string | null;
};

export type MarketSyncRun = {
  id: string;
  status: string;
  required_from_date: string | null;
  required_through_date: string | null;
  error_code: string | null;
  pages_succeeded?: number;
  records_upserted?: number;
  price_records_inserted?: number | null;
  price_records_updated?: number | null;
  price_records_unchanged?: number | null;
};

export type MarketSyncPageCommitResult = {
  processedCandidates: number;
  priceRecordsInserted: number;
  priceRecordsUpdated: number;
  priceRecordsUnchanged: number;
};

export type MarketCommodityUpsert = {
  canonical_name: string;
  normalized_name: string;
  last_seen_at: string;
};

export type MarketLocationUpsert = Record<string, unknown> & {
  location_key: string;
};

export type MarketDatabaseUsage = {
  databaseName: string;
  sizeBytes: number;
  warningThresholdBytes: number;
  pauseThresholdBytes: number;
  measuredAt: string;
};

export type MarketSyncLog = (event: Record<string, unknown>) => void;

type MarketSyncRow = {
  sync_key: string;
  scope: 'state';
  state_name: 'Karnataka';
  status: 'running';
  id: string;
  price_records_inserted: number;
  price_records_updated: number;
  price_records_unchanged: number;
};

type SyncPageInput = {
  syncKey: string;
  leaseOwner: string;
  leaseGeneration: number;
  runId: string;
  expectedDate: string;
  expectedOffset: number;
  sourceTotal: number;
  returnedRecordCount: number;
  rejectedRecordCount: number;
  deduplicatedRecordCount: number;
  records: Array<Record<string, unknown>>;
  nextDate: string;
  nextOffset: number;
};

export interface MarketSyncDatabase {
  getDatabaseUsage(signal?: AbortSignal): Promise<MarketDatabaseUsage>;
  getSyncState(syncKey: string, signal?: AbortSignal): Promise<MarketSyncState | undefined>;
  getRun(runId: string, signal?: AbortSignal): Promise<MarketSyncRun | undefined>;
  claimLease(syncKey: string, leaseOwner: string, leaseSeconds: number, signal?: AbortSignal): Promise<number | null>;
  claimHistoricalReplayLease?(
    syncKey: string,
    leaseOwner: string,
    leaseSeconds: number,
    signal?: AbortSignal,
  ): Promise<number | null>;
  insertRun(run: MarketSyncRow, signal?: AbortSignal): Promise<void>;
  beginRun(input: {
    syncKey: string;
    leaseOwner: string;
    leaseGeneration: number;
    runId: string;
    requiredThroughDate: string;
  }, signal?: AbortSignal): Promise<boolean>;
  beginHistoricalReplayRun?(input: {
    syncKey: string;
    leaseOwner: string;
    leaseGeneration: number;
    runId: string;
    requiredFromDate: string;
    requiredThroughDate: string;
  }, signal?: AbortSignal): Promise<boolean>;
  renewLease(syncKey: string, leaseOwner: string, leaseGeneration: number, leaseSeconds: number, signal?: AbortSignal): Promise<boolean>;
  upsertCommodities(rows: MarketCommodityUpsert[], signal?: AbortSignal): Promise<Map<string, string>>;
  upsertLocations(rows: MarketLocationUpsert[], signal?: AbortSignal): Promise<Map<string, string>>;
  commitPage(input: SyncPageInput, signal?: AbortSignal): Promise<MarketSyncPageCommitResult>;
  recordPageFailure(input: {
    syncKey: string;
    leaseOwner: string;
    leaseGeneration: number;
    runId: string;
    errorCode: string;
    errorMessage: string;
  }, signal?: AbortSignal): Promise<boolean>;
  releaseLease(input: {
    syncKey: string;
    leaseOwner: string;
    leaseGeneration: number;
    runId: string;
    finalStatus: 'succeeded' | 'partial' | 'failed' | 'backoff';
    errorCode: string | null;
    errorMessage: string | null;
    nextAttemptAt: string | null;
  }, signal?: AbortSignal): Promise<boolean>;
}

export interface MarketSyncProvider {
  getExactDatePage(
    reportingDate: string,
    offset: number,
    limit: number,
    signal?: AbortSignal,
  ): Promise<GovernmentPage>;
}

export type MarketSyncDateResult = {
  date: string;
  status: 'pending' | 'completed' | 'empty' | 'partial' | 'failed';
  returnedRecords: number;
  normalizedRecords: number;
  uniqueSourceIdentities: number;
  exactRepeatedIdentities: number;
  sourceIdentityCollisions: number;
  rejectedRecords: number;
  deduplicatedRecords: number;
  upsertedRecords: number;
  priceRecordsInserted: number;
  priceRecordsUpdated: number;
  priceRecordsUnchanged: number;
  sourceTotal: number | null;
  totalChanged: boolean;
};

export type MarketSyncCoverageIssue = {
  reportingDate: string;
  reason: string;
  sourceTotal: number | null;
  rawRecordsReceived: number;
  normalizedRecords: number;
  uniqueSourceIdentities: number;
  exactRepeatedIdentities: number;
  rejectedRecords: number;
  sourceIdentityCollisions: number;
};

export type MarketSyncSummary = {
  syncKey: string;
  requestedStartDate: string;
  requestedThroughDate: string;
  requestedDates: string[];
  completedDates: string[];
  emptyDates: string[];
  partialDates: string[];
  failedDates: string[];
  dateResults: MarketSyncDateResult[];
  governmentRequestCount: number;
  pagesFetched: number;
  returnedRecords: number;
  rawRecordsReceived: number;
  normalizedRecords: number;
  uniqueSourceIdentities: number;
  exactRepeatedIdentities: number;
  sourceIdentityCollisions: number;
  rejectedRecords: number;
  deduplicatedRecords: number;
  upsertedRecords: number;
  successfulUpsertOperations: number;
  priceRecordsInserted: number;
  priceRecordsUpdated: number;
  priceRecordsUnchanged: number;
  coverageUnresolvedDates: MarketSyncCoverageIssue[];
  insertedRecords: null;
  updatedRecords: null;
  retryCount: number;
  sourceTotalChanges: number;
  savedCursor: { reportingDate: string; offset: number } | null;
  finalRunStatus: 'dry-run' | 'succeeded' | 'partial' | 'failed' | 'backoff' | 'busy' | 'paused-storage' | 'interrupted';
  executionDurationMs: number;
  databaseRequestCount: number;
  databaseRequestDurationMs: number;
  storageBefore: MarketDatabaseUsage;
  storageAfter: MarketDatabaseUsage | null;
  storageAfterError: string | null;
  storageWarning: boolean;
  resumed: boolean;
  mode: 'dry-run' | 'write';
  interrupted: boolean;
  leaseRetainedForReconciliation: boolean;
  uncertainCommit: boolean;
  failureCode: string | null;
  failureMessage: string | null;
};

type PilotOptions = {
  write: boolean;
  resourceId: string;
  historicalReplay?: {
    syncKey: string;
    startDate: string;
    throughDate: string;
    initialize?: (signal: AbortSignal) => Promise<void>;
  };
  budget?: Partial<typeof MARKET_SYNC_LIMITS>;
  now?: () => Date;
  sleep?: (milliseconds: number, signal?: AbortSignal) => Promise<void>;
  createId?: () => string;
  signal?: AbortSignal;
  log?: MarketSyncLog;
  getShutdownSignal?: () => 'SIGINT' | 'SIGTERM' | null;
  databaseRequestTimeoutMs?: number;
  databaseCleanupTimeoutMs?: number;
};

function isoDateInTimezone(date: Date, timeZone: string): string {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(date);
  const values = Object.fromEntries(parts.map((part) => [part.type, part.value]));
  return `${values.year}-${values.month}-${values.day}`;
}

export function addCalendarDays(value: string, amount: number): string {
  const match = value.match(/^(\d{4})-(\d{2})-(\d{2})$/);
  if (!match) throw new Error(`Invalid ISO date: ${value}`);
  const date = new Date(Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3])));
  if (date.toISOString().slice(0, 10) !== value) throw new Error(`Invalid ISO date: ${value}`);
  date.setUTCDate(date.getUTCDate() + amount);
  return date.toISOString().slice(0, 10);
}

export function getKarnatakaPilotDateRange(now: Date): { start: string; through: string; dates: string[] } {
  const localToday = isoDateInTimezone(now, 'Asia/Kolkata');
  const through = addCalendarDays(localToday, -1);
  const start = addCalendarDays(through, -6);
  const dates = Array.from({ length: 7 }, (_, index) => addCalendarDays(start, index));
  return { start, through, dates };
}

export function formatGovernmentDate(isoDate: string): string {
  const [year, month, day] = isoDate.split('-');
  return `${day}/${month}/${year}`;
}

function explicitReplayRange(startDate: string, throughDate: string): { start: string; through: string; dates: string[] } {
  addCalendarDays(startDate, 0);
  addCalendarDays(throughDate, 0);
  if (startDate > throughDate) throw new Error('Historical replay start date must be on or before its through date.');
  const dates: string[] = [];
  for (let date = startDate; date <= throughDate; date = addCalendarDays(date, 1)) {
    dates.push(date);
    if (dates.length > 7) throw new Error('Historical replay cannot exceed seven inclusive reporting days.');
  }
  return { start: startDate, through: throughDate, dates };
}

function normalizedName(value: string): string {
  return value.normalize('NFKC').trim().toLowerCase().replace(/\s+/g, ' ');
}

function locationRow(record: GovernmentSyncRecord, lastSeenAt: string): MarketLocationUpsert {
  const normalizedMarket = normalizedName(record.market);
  const normalizedDistrict = normalizedName(record.district);
  const normalizedState = normalizedName(record.state);
  const identity = [
    normalizedState,
    normalizedDistrict,
    normalizedMarket,
    record.stateCode ?? '',
    record.districtCode ?? '',
    record.marketCode ?? '',
  ].join('\u0000');
  const locationKey = `data.gov.in:${createHash('sha256').update(identity).digest('hex')}`;
  return {
    location_key: locationKey,
    market_name: record.market,
    normalized_market_name: normalizedMarket,
    district: record.district,
    normalized_district: normalizedDistrict,
    state: record.state,
    normalized_state: normalizedState,
    market_code: record.marketCode,
    district_code: record.districtCode,
    state_code: record.stateCode,
    latitude: record.latitude,
    longitude: record.longitude,
    source: 'data.gov.in',
    last_seen_at: lastSeenAt,
  };
}

function chunks<T>(values: T[], size: number): T[][] {
  const result: T[][] = [];
  for (let index = 0; index < values.length; index += size) {
    result.push(values.slice(index, index + size));
  }
  return result;
}

function priceRow(
  record: GovernmentSyncRecord,
  commodityId: string,
  marketLocationId: string,
  resourceId: string,
): Record<string, unknown> {
  return {
    commodity_id: commodityId,
    market_location_id: marketLocationId,
    variety: record.variety,
    grade: record.grade,
    reporting_date: record.reportingDate,
    minimum_price: record.minimumPrice,
    maximum_price: record.maximumPrice,
    modal_price: record.modalPrice,
    original_unit: record.originalUnit,
    unit_verified: false,
    source: 'data.gov.in',
    source_resource_id: resourceId,
    source_record_id: record.sourceRecordId,
    observation_key: record.observationKey,
    source_record_key: record.sourceRecordKey,
  };
}

function safeMessage(error: unknown): string {
  const message = error instanceof Error ? error.message : String(error);
  return sanitizeGovernmentDiagnosticText(message);
}

function isRetryable(error: unknown): boolean {
  return error instanceof GovernmentMarketDataError
    && ['timeout', 'rate_limit', 'request', 'invalid_response'].includes(error.kind);
}

class BudgetReachedError extends Error {
  constructor(message: string, readonly code: string) {
    super(message);
    this.name = 'BudgetReachedError';
  }
}

class DatabaseRequestTimeoutError extends Error {
  constructor(operation: string, cause: unknown) {
    super(`Database request timed out during ${operation}.`, { cause });
    this.name = 'DatabaseRequestTimeoutError';
  }
}

class PilotInterruptedError extends Error {
  constructor(signalName: string | undefined) {
    super(`Market synchronization interrupted${signalName ? ` by ${signalName}` : ''}.`);
    this.name = 'PilotInterruptedError';
  }
}

function dateResult(date: string): MarketSyncDateResult {
  return {
    date,
    status: 'pending',
    returnedRecords: 0,
    normalizedRecords: 0,
    uniqueSourceIdentities: 0,
    exactRepeatedIdentities: 0,
    sourceIdentityCollisions: 0,
    rejectedRecords: 0,
    deduplicatedRecords: 0,
    upsertedRecords: 0,
    priceRecordsInserted: 0,
    priceRecordsUpdated: 0,
    priceRecordsUnchanged: 0,
    sourceTotal: null,
    totalChanged: false,
  };
}

export async function runKarnatakaMarketPilot(
  database: MarketSyncDatabase,
  provider: MarketSyncProvider,
  options: PilotOptions,
): Promise<MarketSyncSummary> {
  const now = options.now ?? (() => new Date());
  const sleep = options.sleep ?? ((milliseconds: number, signal?: AbortSignal) =>
    new Promise<void>((resolve, reject) => {
      if (signal?.aborted) {
        reject(new PilotInterruptedError(options.getShutdownSignal?.() ?? undefined));
        return;
      }
      const timer = setTimeout(() => {
        signal?.removeEventListener('abort', onAbort);
        resolve();
      }, milliseconds);
      const onAbort = () => {
        clearTimeout(timer);
        signal?.removeEventListener('abort', onAbort);
        reject(new PilotInterruptedError(options.getShutdownSignal?.() ?? undefined));
      };
      signal?.addEventListener('abort', onAbort, { once: true });
    }));
  const createId = options.createId ?? randomUUID;
  const syncKey = options.historicalReplay?.syncKey ?? MARKET_SYNC_KEY;
  const budget = { ...MARKET_SYNC_LIMITS, ...options.budget };
  const startedAt = now().getTime();
  const log = options.log ?? ((event: Record<string, unknown>) => {
    console.info('[market-pilot]', JSON.stringify(event));
  });
  let databaseRequestCount = 0;
  let databaseRequestDurationMs = 0;
  let activeSummary: MarketSyncSummary | undefined;
  const emit = (event: Record<string, unknown>) => {
    log({ component: 'market-sync', timestamp: now().toISOString(), ...event });
  };
  const databaseRequest = async <T>(
    operation: string,
    action: (signal: AbortSignal) => Promise<T>,
    cleanup = false,
  ): Promise<T> => {
    if (!cleanup && options.signal?.aborted) {
      throw new PilotInterruptedError(options.getShutdownSignal?.() ?? undefined);
    }
    const remaining = budget.maxDurationMs - (now().getTime() - startedAt);
    if (!cleanup && remaining <= 0) {
      throw new BudgetReachedError('Execution-time budget reached before a database request.', 'execution_budget_exhausted');
    }
    const timeoutMs = cleanup
      ? options.databaseCleanupTimeoutMs ?? MARKET_SYNC_DB_CLEANUP_TIMEOUT_MS
      : Math.max(1, Math.min(
        options.databaseRequestTimeoutMs ?? MARKET_SYNC_DB_REQUEST_TIMEOUT_MS,
        remaining,
      ));
    const controller = new AbortController();
    let timedOut = false;
    const timeout = setTimeout(() => {
      timedOut = true;
      controller.abort();
    }, timeoutMs);
    const abortFromCaller = () => controller.abort();
    if (!cleanup && options.signal?.aborted) controller.abort();
    else if (!cleanup) options.signal?.addEventListener('abort', abortFromCaller, { once: true });
    const requestNumber = ++databaseRequestCount;
    if (activeSummary) activeSummary.databaseRequestCount = databaseRequestCount;
    emit({ stage: 'database_request_started', operation, requestNumber, timeoutMs });
    const requestStartedAt = now().getTime();
    try {
      const result = await action(controller.signal);
      const durationMs = Math.max(0, now().getTime() - requestStartedAt);
      databaseRequestDurationMs += durationMs;
      if (activeSummary) {
        activeSummary.databaseRequestDurationMs = databaseRequestDurationMs;
        activeSummary.databaseRequestCount = databaseRequestCount;
      }
      emit({ stage: 'database_request_completed', operation, requestNumber, durationMs });
      return result;
    } catch (error) {
      const durationMs = Math.max(0, now().getTime() - requestStartedAt);
      databaseRequestDurationMs += durationMs;
      if (activeSummary) {
        activeSummary.databaseRequestDurationMs = databaseRequestDurationMs;
        activeSummary.databaseRequestCount = databaseRequestCount;
      }
      emit({
        stage: 'database_request_failed',
        operation,
        requestNumber,
        durationMs,
        error: safeMessage(error),
      });
      if (options.signal?.aborted && !cleanup) {
        throw new PilotInterruptedError(options.getShutdownSignal?.() ?? undefined);
      }
      if (timedOut) throw new DatabaseRequestTimeoutError(operation, error);
      throw error;
    } finally {
      clearTimeout(timeout);
      options.signal?.removeEventListener('abort', abortFromCaller);
    }
  };
  const initialRange = options.historicalReplay
    ? explicitReplayRange(options.historicalReplay.startDate, options.historicalReplay.throughDate)
    : getKarnatakaPilotDateRange(new Date(startedAt));
  emit({
    stage: 'run_initializing',
    mode: options.write ? 'write' : 'dry-run',
    requestedStartDate: initialRange.start,
    requestedThroughDate: initialRange.through,
  });
  const storageBefore = await databaseRequest('market_database_usage_before', (signal) => database.getDatabaseUsage(signal));
  emit({
    stage: 'storage_measured',
    measurement: 'before',
    sizeBytes: storageBefore.sizeBytes,
    warningThresholdBytes: storageBefore.warningThresholdBytes,
    pauseThresholdBytes: storageBefore.pauseThresholdBytes,
  });
  if (storageBefore.warningThresholdBytes !== budget.warningStorageBytes
    || storageBefore.pauseThresholdBytes !== budget.pauseStorageBytes) {
    throw new Error('market_database_usage thresholds do not match the reviewed V4 storage safeguards.');
  }
  let throughDate = initialRange.through;
  let startDate = options.historicalReplay?.startDate ?? addCalendarDays(throughDate, -6);
  let requestedDates = options.historicalReplay
    ? initialRange.dates
    : Array.from({ length: 7 }, (_, index) => addCalendarDays(startDate, index));
  const dateResults = new Map(requestedDates.map((date) => [date, dateResult(date)]));
  const summary: MarketSyncSummary = {
    syncKey,
    requestedStartDate: startDate,
    requestedThroughDate: throughDate,
    requestedDates,
    completedDates: [],
    emptyDates: [],
    partialDates: [],
    failedDates: [],
    dateResults: [...dateResults.values()],
    governmentRequestCount: 0,
    pagesFetched: 0,
    returnedRecords: 0,
    rawRecordsReceived: 0,
    normalizedRecords: 0,
    uniqueSourceIdentities: 0,
    exactRepeatedIdentities: 0,
    sourceIdentityCollisions: 0,
    rejectedRecords: 0,
    deduplicatedRecords: 0,
    upsertedRecords: 0,
    successfulUpsertOperations: 0,
    priceRecordsInserted: 0,
    priceRecordsUpdated: 0,
    priceRecordsUnchanged: 0,
    coverageUnresolvedDates: [],
    insertedRecords: null,
    updatedRecords: null,
    retryCount: 0,
    sourceTotalChanges: 0,
    savedCursor: null,
    finalRunStatus: 'dry-run',
    executionDurationMs: 0,
    databaseRequestCount,
    databaseRequestDurationMs,
    storageBefore,
    storageAfter: null,
    storageAfterError: null,
    storageWarning: storageBefore.sizeBytes >= budget.warningStorageBytes,
    resumed: false,
    mode: options.write ? 'write' : 'dry-run',
    interrupted: false,
    leaseRetainedForReconciliation: false,
    uncertainCommit: false,
    failureCode: null,
    failureMessage: null,
  };
  activeSummary = summary;
  const observedSourceIdentityKeys = new Set<string>();

  const readStorageAfter = async () => {
    try {
      summary.storageAfter = await databaseRequest(
        'market_database_usage_after',
        (signal) => database.getDatabaseUsage(signal),
        true,
      );
      summary.storageWarning ||= summary.storageAfter.sizeBytes >= budget.warningStorageBytes;
      emit({
        stage: 'storage_measured',
        measurement: 'after',
        sizeBytes: summary.storageAfter.sizeBytes,
      });
    } catch (error) {
      summary.storageAfterError = safeMessage(error);
    }
  };
  const finish = async () => {
    for (const result of dateResults.values()) {
      if (result.status !== 'pending') continue;
      result.status = 'partial';
      if (!summary.coverageUnresolvedDates.some((issue) => issue.reportingDate === result.date)) {
        summary.coverageUnresolvedDates.push({
          reportingDate: result.date,
          reason: summary.failureCode ?? 'not_attempted',
          sourceTotal: result.sourceTotal,
          rawRecordsReceived: result.returnedRecords,
          normalizedRecords: result.normalizedRecords,
          uniqueSourceIdentities: result.uniqueSourceIdentities,
          exactRepeatedIdentities: result.exactRepeatedIdentities,
          rejectedRecords: result.rejectedRecords,
          sourceIdentityCollisions: result.sourceIdentityCollisions,
        });
      }
    }
    summary.dateResults = [...dateResults.values()];
    summary.completedDates = summary.dateResults
      .filter((result) => result.status === 'completed' || result.status === 'empty')
      .map((result) => result.date);
    summary.emptyDates = summary.dateResults.filter((result) => result.status === 'empty').map((result) => result.date);
    summary.partialDates = summary.dateResults.filter((result) => result.status === 'partial').map((result) => result.date);
    summary.failedDates = summary.dateResults.filter((result) => result.status === 'failed').map((result) => result.date);
    summary.executionDurationMs = Math.max(0, now().getTime() - startedAt);
    await readStorageAfter();
    return summary;
  };

  if (storageBefore.sizeBytes >= budget.pauseStorageBytes) {
    summary.finalRunStatus = 'paused-storage';
    summary.failureCode = 'storage_pause_threshold';
    summary.failureMessage = `Database size ${storageBefore.sizeBytes} bytes is at or above the ${budget.pauseStorageBytes}-byte ingestion pause threshold.`;
    return finish();
  }

  if (options.write && options.historicalReplay?.initialize) {
    await databaseRequest(
      'market_initialize_historical_replay',
      (signal) => options.historicalReplay!.initialize!(signal),
    );
  }

  const priorState = await databaseRequest(
    'market_sync_state_read',
    (signal) => database.getSyncState(syncKey, signal),
  );
  const priorRun = priorState?.last_run_id
    ? await databaseRequest('market_sync_run_read', (signal) => database.getRun(priorState.last_run_id!, signal))
    : undefined;
  if (!options.historicalReplay && priorRun
    && ['partial', 'failed', 'backoff', 'running'].includes(priorRun.status)
    && priorRun.required_through_date) {
    throughDate = priorRun.required_through_date;
    startDate = addCalendarDays(throughDate, -6);
    requestedDates = Array.from({ length: 7 }, (_, index) => addCalendarDays(startDate, index));
    dateResults.clear();
    for (const date of requestedDates) dateResults.set(date, dateResult(date));
  }
  const resumed = Boolean(priorRun && (
    options.historicalReplay
    || ['partial', 'failed', 'backoff', 'running'].includes(priorRun.status)
      && priorRun.required_through_date !== null
  ));
  if (options.historicalReplay && priorRun?.required_through_date
    && priorRun.required_through_date !== throughDate) {
    throw new Error('Existing replay run range does not match the requested historical replay range.');
  }
  summary.requestedStartDate = startDate;
  summary.requestedThroughDate = throughDate;
  summary.requestedDates = requestedDates;
  summary.dateResults = [...dateResults.values()];
  summary.resumed = resumed;

  const savedOffset = priorState?.next_offset ?? 0;
  if (savedOffset !== 0) {
    const reportingDate = priorState!.next_reporting_date;
    const result = dateResults.get(reportingDate);
    if (result) result.status = 'partial';
    summary.coverageUnresolvedDates.push({
      reportingDate,
      reason: 'legacy_nonzero_cursor',
      sourceTotal: result?.sourceTotal ?? null,
      rawRecordsReceived: 0,
      normalizedRecords: 0,
      uniqueSourceIdentities: 0,
      exactRepeatedIdentities: 0,
      rejectedRecords: 0,
      sourceIdentityCollisions: 0,
    });
    summary.savedCursor = { reportingDate, offset: savedOffset };
    summary.failureCode = 'legacy_nonzero_cursor';
    summary.failureMessage = 'The saved cursor has a nonzero offset from the legacy paginated strategy; no request or cursor mutation was attempted.';
    summary.finalRunStatus = 'partial';
    emit({
      stage: 'coverage_unresolved',
      reportingDate,
      reason: summary.failureCode,
      savedOffset,
    });
    return finish();
  }

  if (options.write && priorRun?.error_code === 'upstream_total_changed') {
    const reportingDate = priorState?.next_reporting_date ?? startDate;
    const result = dateResults.get(reportingDate);
    if (result) result.status = 'partial';
    summary.coverageUnresolvedDates.push({
      reportingDate,
      reason: 'prior_upstream_total_change_requires_review',
      sourceTotal: null,
      rawRecordsReceived: 0,
      normalizedRecords: 0,
      uniqueSourceIdentities: 0,
      exactRepeatedIdentities: 0,
      rejectedRecords: 0,
      sourceIdentityCollisions: 0,
    });
    summary.savedCursor = { reportingDate, offset: 0 };
    summary.failureCode = 'prior_upstream_total_change_requires_review';
    summary.failureMessage = 'The previous run detected a changing upstream total; operator review is required before automatic resume.';
    summary.finalRunStatus = 'partial';
    emit({ stage: 'coverage_unresolved', reportingDate, reason: summary.failureCode });
    return finish();
  }

  if (options.write && priorState?.status === 'succeeded') {
    throw new Error('This synchronization key already succeeded; use a new isolated replay identifier instead of resetting its cursor.');
  }
  if (options.write && options.historicalReplay && !priorState) {
    throw new Error('Historical replay state must be initialized by the dedicated replay RPC before write mode.');
  }
  if (options.write && priorState && !priorRun
    && !['idle', 'failed', 'backoff', 'partial'].includes(priorState.status)) {
    throw new Error(`Cannot safely resume from market sync state ${priorState.status} without its run record.`);
  }
  if (options.write && !options.historicalReplay && !priorState
    && isoDateInTimezone(new Date(startedAt), 'UTC') !== isoDateInTimezone(new Date(startedAt), 'Asia/Kolkata')) {
    throw new Error('The UTC and Asia/Kolkata calendar dates differ. Wait until they match before initializing the V4 cursor so CURRENT_DATE - 7 is exactly the pilot start date.');
  }
  const replayCompletionCursor = options.historicalReplay
    && priorState?.next_reporting_date === addCalendarDays(throughDate, 1)
    && priorState.next_offset === 0;
  if (options.write && priorState
    && (priorState.next_reporting_date < startDate
      || (priorState.next_reporting_date > throughDate && !replayCompletionCursor))) {
    throw new Error(`Saved cursor ${priorState.next_reporting_date} is outside the fixed seven-day pilot window ${startDate}..${throughDate}.`);
  }

  let cursorDate = priorState?.next_reporting_date ?? startDate;
  let cursorOffset = priorState?.next_offset ?? 0;
  for (const date of requestedDates) {
    if (date < cursorDate) dateResults.get(date)!.status = 'completed';
  }
  if (options.write) {
    const utcToday = isoDateInTimezone(new Date(startedAt), 'UTC');
    const indiaToday = isoDateInTimezone(new Date(startedAt), 'Asia/Kolkata');
    if (!priorRun && utcToday === indiaToday && cursorDate !== startDate) {
      throw new Error(`Initial V4 cursor is ${cursorDate}; expected ${startDate}. Refusing to ingest outside the seven-day pilot window.`);
    }
  }

  let leaseOwner: string | null = null;
  let leaseGeneration: number | null = null;
  let runId: string | null = null;
  let runRegistered = false;
  let leaseClaimAttempted = false;
  let finalStatus: 'succeeded' | 'partial' | 'failed' | 'backoff' = 'partial';
  let finalErrorCode: string | null = null;
  let finalErrorMessage: string | null = null;
  let nextAttemptAt: string | null = null;
  let leaseLost = false;
  const renewWriteLease = async (operation: string, reportingDate: string, offset: number) => {
    const renewed = await databaseRequest(
      operation,
      (signal) => database.renewLease(
        syncKey,
        leaseOwner!,
        leaseGeneration!,
        budget.leaseSeconds,
        signal,
      ),
    );
    if (!renewed) {
      leaseLost = true;
      throw new Error(`Synchronization lease was lost during ${operation}; no stale write will be attempted.`);
    }
    emit({ stage: 'lease_renewed', runId, leaseGeneration, reportingDate, offset, operation });
  };
  const markCoverageUnresolved = async (
    reportingDate: string,
    result: MarketSyncDateResult,
    reason: string,
    message: string,
  ) => {
    result.status = 'partial';
    finalStatus = 'partial';
    finalErrorCode = reason;
    finalErrorMessage = message;
    summary.coverageUnresolvedDates.push({
      reportingDate,
      reason,
      sourceTotal: result.sourceTotal,
      rawRecordsReceived: result.returnedRecords,
      normalizedRecords: result.normalizedRecords,
      uniqueSourceIdentities: result.uniqueSourceIdentities,
      exactRepeatedIdentities: result.exactRepeatedIdentities,
      rejectedRecords: result.rejectedRecords,
      sourceIdentityCollisions: result.sourceIdentityCollisions,
    });
    emit({
      stage: 'coverage_unresolved',
      runId,
      reportingDate,
      reason,
      sourceTotal: result.sourceTotal,
      rawRecordsReceived: result.returnedRecords,
      normalizedRecords: result.normalizedRecords,
      uniqueSourceIdentities: result.uniqueSourceIdentities,
      exactRepeatedIdentities: result.exactRepeatedIdentities,
      rejectedRecords: result.rejectedRecords,
      sourceIdentityCollisions: result.sourceIdentityCollisions,
    });
    if (options.write && runRegistered) {
      const logged = await databaseRequest('market_record_sync_page_coverage_failure', (signal) =>
        database.recordPageFailure({
          syncKey,
          leaseOwner: leaseOwner!,
          leaseGeneration: leaseGeneration!,
          runId: runId!,
          errorCode: reason,
          errorMessage: message,
        }, signal));
      if (!logged) {
        leaseLost = true;
        throw new Error('Database rejected coverage-failure logging because the lease was no longer current.');
      }
    }
  };

  try {
    if (options.write) {
      if (options.signal?.aborted) throw new PilotInterruptedError(options.getShutdownSignal?.() ?? undefined);
      leaseOwner = createId();
      const claimHistoricalReplayLease = options.historicalReplay
        ? database.claimHistoricalReplayLease
        : undefined;
      if (options.historicalReplay && !claimHistoricalReplayLease) {
        throw new Error('The database adapter does not support fenced historical replay leases.');
      }
      leaseGeneration = await databaseRequest(
        options.historicalReplay ? 'market_claim_historical_replay_lease' : 'market_claim_sync_lease',
        (signal) => {
          leaseClaimAttempted = true;
          return options.historicalReplay
            ? claimHistoricalReplayLease!.call(database, syncKey, leaseOwner!, budget.leaseSeconds, signal)
            : database.claimLease(syncKey, leaseOwner!, budget.leaseSeconds, signal);
        },
      );
      if (leaseGeneration === null) {
        summary.finalRunStatus = 'busy';
        summary.failureCode = 'lease_unavailable';
        summary.failureMessage = 'The Karnataka market synchronization lease is held or in backoff.';
        return finish();
      }
      emit({ stage: 'lease_acquired', leaseGeneration });
      const claimedState = await databaseRequest(
        'market_sync_state_read_after_claim',
        (signal) => database.getSyncState(syncKey, signal),
      );
      if (!claimedState) throw new Error('Lease was claimed but market_sync_state could not be read.');
      cursorDate = claimedState.next_reporting_date;
      cursorOffset = claimedState.next_offset;
      const claimedReplayCompletionCursor = options.historicalReplay
        && cursorDate === addCalendarDays(throughDate, 1)
        && cursorOffset === 0;
      if (cursorDate < startDate || (cursorDate > throughDate && !claimedReplayCompletionCursor)) {
        throw new Error(`Claimed cursor ${cursorDate} is outside the fixed pilot range ${startDate}..${throughDate}; refusing writes.`);
      }
      for (const date of requestedDates) {
        const result = dateResults.get(date)!;
        if (date < cursorDate) result.status = 'completed';
        else if (result.status === 'completed') result.status = 'pending';
      }
      runId = createId();
      emit({
        stage: 'run_registering',
        runId,
        reportingDate: cursorDate,
        offset: cursorOffset,
        requiredThroughDate: throughDate,
      });
      await databaseRequest('market_sync_run_insert', (signal) => database.insertRun({
        id: runId!,
        sync_key: syncKey,
        scope: 'state',
        state_name: 'Karnataka',
        status: 'running',
        price_records_inserted: 0,
        price_records_updated: 0,
        price_records_unchanged: 0,
      }, signal), true);
      const registered = await databaseRequest(
        options.historicalReplay ? 'market_begin_historical_replay_run' : 'market_begin_sync_run',
        (signal) => options.historicalReplay
          ? database.beginHistoricalReplayRun
            ? database.beginHistoricalReplayRun({
              syncKey,
              leaseOwner: leaseOwner!,
              leaseGeneration: leaseGeneration!,
              runId: runId!,
              requiredFromDate: startDate,
              requiredThroughDate: throughDate,
            }, signal)
            : Promise.reject(new Error('The database adapter does not support fenced historical replay run registration.'))
          : database.beginRun({
            syncKey,
            leaseOwner: leaseOwner!,
            leaseGeneration: leaseGeneration!,
            runId: runId!,
            requiredThroughDate: throughDate,
          }, signal),
        true,
      );
      if (!registered) {
        throw new Error('The database rejected run registration because the lease or cursor changed.');
      }
      runRegistered = true;
      emit({ stage: 'run_registered', runId, leaseGeneration });
    }

    for (const date of requestedDates) {
      if (date < cursorDate) continue;
      if (date > throughDate) break;
      const result = dateResults.get(date)!;
      if (date !== cursorDate) cursorOffset = 0;
      if (cursorOffset !== 0) {
        await markCoverageUnresolved(
          date,
          result,
          'legacy_nonzero_cursor',
          'The claimed cursor has a nonzero offset from the legacy paginated strategy; no government request or page commit was attempted.',
        );
        break;
      }
      let pageCountForDate = 0;

      while (true) {
        if (options.signal?.aborted) {
          await markCoverageUnresolved(date, result, 'interrupted', 'Synchronization stopped before starting the reporting-date request.');
          break;
        }
        const elapsed = now().getTime() - startedAt;
        if (elapsed >= budget.maxDurationMs) {
          await markCoverageUnresolved(
            date,
            result,
            'execution_budget_exhausted',
            'Execution-time budget reached before this reporting date was fully covered.',
          );
          break;
        }
        if (summary.governmentRequestCount >= budget.maxRequests
          || summary.returnedRecords >= budget.maxRecords
          || summary.pagesFetched >= budget.maxPages) {
          await markCoverageUnresolved(
            date,
            result,
            'pilot_budget_exhausted',
            'Request, record, or page budget was reached before this reporting date was fully covered.',
          );
          break;
        }
        if (pageCountForDate >= budget.maxPages) {
          await markCoverageUnresolved(
            date,
            result,
            'page_budget_exhausted',
            'Page budget was reached before this reporting date was fully covered.',
          );
          break;
        }
        emit({
          stage: 'page_start',
          runId,
          reportingDate: date,
          offset: 0,
          pageLimit: Math.min(budget.pageSize, 1_000, budget.maxRecords - summary.returnedRecords),
        });

        if (options.write) {
          const usage = await databaseRequest(
            'market_database_usage_page_preflight',
            (signal) => database.getDatabaseUsage(signal),
          );
          emit({ stage: 'storage_measured', measurement: 'page_preflight', sizeBytes: usage.sizeBytes });
          if (usage.sizeBytes >= budget.warningStorageBytes) summary.storageWarning = true;
          if (usage.sizeBytes >= budget.pauseStorageBytes) {
            await markCoverageUnresolved(
              date,
              result,
              'storage_pause_threshold',
              `Database size reached ${usage.sizeBytes} bytes; ingestion paused at ${budget.pauseStorageBytes} bytes.`,
            );
            break;
          }
          await renewWriteLease(
            'market_renew_sync_lease_before_fetch',
            date,
            cursorOffset,
          );
        }

        const remainingRecords = budget.maxRecords - summary.returnedRecords;
        const limit = Math.min(budget.pageSize, 1_000, remainingRecords);
        let page: GovernmentPage | undefined;
        let requestFailure: unknown;
        for (let attempt = 0; attempt <= budget.maxRetries; attempt += 1) {
          if (summary.governmentRequestCount >= budget.maxRequests) {
            requestFailure = new BudgetReachedError('Government request budget reached.', 'request_budget_exhausted');
            break;
          }
          const remainingTime = budget.maxDurationMs - (now().getTime() - startedAt);
          if (remainingTime <= 0) {
            requestFailure = new BudgetReachedError('Execution-time budget reached.', 'execution_budget_exhausted');
            break;
          }
          const controller = new AbortController();
          const timeout = setTimeout(() => controller.abort(), remainingTime);
          const abortFromCaller = () => controller.abort();
          if (options.signal?.aborted) controller.abort();
          else options.signal?.addEventListener('abort', abortFromCaller, { once: true });
          summary.governmentRequestCount += 1;
          const requestStartedAt = now().getTime();
          try {
            page = await provider.getExactDatePage(formatGovernmentDate(date), 0, limit, controller.signal);
            requestFailure = undefined;
            emit({
              stage: 'government_page_fetched',
              runId,
              reportingDate: date,
              offset: 0,
              limit,
              total: page.total,
              returnedRecords: page.returnedRecordCount,
              durationMs: Math.max(0, now().getTime() - requestStartedAt),
            });
            break;
          } catch (error) {
            requestFailure = error;
            if (options.signal?.aborted) break;
            if (!isRetryable(error) || attempt >= budget.maxRetries) break;
            const retryAfterMs = error instanceof GovernmentMarketDataError
              ? error.retryAfterMs
              : null;
            const delay = retryAfterMs ?? 1_000 * (2 ** attempt);
            if (budget.maxDurationMs - (now().getTime() - startedAt) <= delay) break;
            summary.retryCount += 1;
            await sleep(delay, options.signal);
          } finally {
            clearTimeout(timeout);
            options.signal?.removeEventListener('abort', abortFromCaller);
          }
        }

        if (!page) {
          if (options.signal?.aborted) {
            await markCoverageUnresolved(date, result, 'interrupted', 'Synchronization was interrupted while fetching the reporting-date response.');
            break;
          }
          if (now().getTime() - startedAt >= budget.maxDurationMs) {
            await markCoverageUnresolved(
              date,
              result,
              'execution_budget_exhausted',
              'Execution-time budget was reached while fetching the reporting-date response.',
            );
            break;
          }
          if (requestFailure instanceof BudgetReachedError) {
            await markCoverageUnresolved(date, result, requestFailure.code, requestFailure.message);
            break;
          }
          const failureMessage = safeMessage(requestFailure);
          const failureCode = requestFailure instanceof GovernmentMarketDataError
            ? requestFailure.kind === 'invalid_response' && /invalid total/i.test(failureMessage)
              ? 'invalid_source_total'
              : requestFailure.kind === 'invalid_response'
                ? 'invalid_upstream_response'
                : requestFailure.kind
            : 'upstream_request_failed';
          await markCoverageUnresolved(date, result, failureCode, failureMessage);
          finalStatus = isRetryable(requestFailure) ? 'backoff' : 'failed';
          if (finalStatus === 'backoff') {
            nextAttemptAt = new Date(now().getTime() + 60_000).toISOString();
          }
          break;
        }

        pageCountForDate += 1;
        summary.pagesFetched += 1;
        const rawCount = page.returnedRecordCount;
        const validRawCount = Number.isSafeInteger(rawCount) && rawCount >= 0;
        if (validRawCount) {
          summary.returnedRecords += rawCount;
          summary.rawRecordsReceived += rawCount;
          result.returnedRecords += rawCount;
        }
        result.sourceTotal = Number.isSafeInteger(page.total) && page.total >= 0 ? page.total : null;
        if (!Number.isSafeInteger(page.total) || page.total < 0) {
          await markCoverageUnresolved(date, result, 'invalid_source_total', 'The government response did not contain a valid non-negative integer total.');
          break;
        }
        if (page.total > 1_000) {
          await markCoverageUnresolved(
            date,
            result,
            'reported_total_exceeds_single_request_limit',
            `The reporting date contains ${page.total} reported records, exceeding the verified single-request limit of 1000.`,
          );
          break;
        }
        if (page.total > limit) {
          await markCoverageUnresolved(
            date,
            result,
            'request_limit_below_reported_total',
            `The request limit of ${limit} cannot cover the reported total of ${page.total} records in one response.`,
          );
          break;
        }
        if (!validRawCount
          || rawCount > limit
          || !Array.isArray(page.records)
          || !Number.isSafeInteger(page.rejectedRecordShapeCount)
          || page.rejectedRecordShapeCount < 0
          || rawCount !== page.records.length + page.rejectedRecordShapeCount
          || rawCount !== page.total) {
          const reason = validRawCount && rawCount < page.total
            ? 'single_response_truncated'
            : 'inconsistent_response_counts';
          await markCoverageUnresolved(
            date,
            result,
            reason,
            `The single response returned ${validRawCount ? rawCount : 'an invalid count'} rows for a reported total of ${page.total}; the date was not committed.`,
          );
          break;
        }
        if (page.rejectedRecordShapeCount > 0) {
          result.rejectedRecords += page.rejectedRecordShapeCount;
          summary.rejectedRecords += page.rejectedRecordShapeCount;
          await markCoverageUnresolved(
            date,
            result,
            'malformed_record_shape',
            `${page.rejectedRecordShapeCount} malformed source records were reported; no part of the date was committed.`,
          );
          break;
        }
        const normalizedBySourceKey = new Map<
          string,
          Map<string, { record: GovernmentSyncRecord; occurrences: number }>
        >();
        const normalizationRejectionReasons = new Map<string, number>();
        let normalizedCount = 0;
        for (const rawRecord of page.records) {
          try {
            const record = normalizeGovernmentRecordForSync(rawRecord, date);
            normalizedCount += 1;
            const rawFingerprint = rawGovernmentRecordFingerprint(rawRecord);
            const rawVariants = normalizedBySourceKey.get(record.sourceRecordKey)
              ?? new Map<string, { record: GovernmentSyncRecord; occurrences: number }>();
            const existingVariant = rawVariants.get(rawFingerprint);
            if (existingVariant) existingVariant.occurrences += 1;
            else rawVariants.set(rawFingerprint, { record, occurrences: 1 });
            normalizedBySourceKey.set(record.sourceRecordKey, rawVariants);
          } catch (error) {
            const errorMessage = safeMessage(error);
            const reason = /outside the Karnataka/i.test(errorMessage)
              ? 'unexpected_state'
              : /reporting date/i.test(errorMessage)
                ? 'unexpected_reporting_date'
                : 'normalization_rejected';
            normalizationRejectionReasons.set(reason, (normalizationRejectionReasons.get(reason) ?? 0) + 1);
          }
        }
        const collisionGroups = [...normalizedBySourceKey.values()].filter((variants) => variants.size > 1);
        const collisionRecordCount = collisionGroups.reduce(
          (sum, variants) => sum + [...variants.values()].reduce((variantTotal, variant) => variantTotal + variant.occurrences, 0),
          0,
        );
        const distinctRawVariantCount = [...normalizedBySourceKey.values()]
          .reduce((sum, variants) => sum + variants.size, 0);
        const exactRepeatedCount = normalizedCount - distinctRawVariantCount;
        const rejectedCount = page.rejectedRecordShapeCount
          + [...normalizationRejectionReasons.values()].reduce((sum, count) => sum + count, 0)
          + collisionRecordCount;
        const uniqueRecords = new Map<string, GovernmentSyncRecord>();
        for (const [sourceKey, variants] of normalizedBySourceKey) {
          if (variants.size === 1) uniqueRecords.set(sourceKey, variants.values().next().value!.record);
        }
        const deduplicatedCount = Math.max(0, exactRepeatedCount);
        result.normalizedRecords += normalizedCount;
        summary.normalizedRecords += normalizedCount;
        result.uniqueSourceIdentities += normalizedBySourceKey.size;
        for (const sourceKey of normalizedBySourceKey.keys()) {
          if (observedSourceIdentityKeys.has(sourceKey)) continue;
          observedSourceIdentityKeys.add(sourceKey);
          summary.uniqueSourceIdentities += 1;
        }
        result.exactRepeatedIdentities += deduplicatedCount;
        summary.exactRepeatedIdentities += deduplicatedCount;
        result.sourceIdentityCollisions += collisionGroups.length;
        summary.sourceIdentityCollisions += collisionGroups.length;
        result.rejectedRecords += rejectedCount;
        summary.rejectedRecords += rejectedCount;
        summary.deduplicatedRecords += deduplicatedCount;
        result.deduplicatedRecords += deduplicatedCount;
        emit({
          stage: 'page_normalized',
          runId,
          reportingDate: date,
          offset: 0,
          rawRecordsReceived: rawCount,
          normalizedRecords: normalizedCount,
          uniqueSourceIdentities: normalizedBySourceKey.size,
          validUniqueRecords: uniqueRecords.size,
          rejectedRecords: rejectedCount,
          exactRepeatedIdentities: deduplicatedCount,
          sourceIdentityCollisions: collisionGroups.length,
        });
        if (normalizationRejectionReasons.size > 0 || collisionGroups.length > 0) {
          const reasons = [
            ...[...normalizationRejectionReasons].map(([reason, count]) => `${reason}: ${count}`),
            ...(collisionGroups.length > 0 ? [`source_identity_collision: ${collisionGroups.length}`] : []),
          ];
          await markCoverageUnresolved(
            date,
            result,
            collisionGroups.length > 0 ? 'source_identity_collision' : [...normalizationRejectionReasons.keys()][0],
            `The source response contains unresolved records (${reasons.join(', ')}); no dimensions or prices were committed.`,
          );
          break;
        }

        const isLastPage = true;
        const nextDate = addCalendarDays(date, 1);
        const nextOffset = 0;
        const records: Array<Record<string, unknown>> = [];
        if (options.write) {
          const observedAt = now().toISOString();
          const commodityRows = new Map<string, MarketCommodityUpsert>();
          const locationRows = new Map<string, MarketLocationUpsert>();
          const recordKeys = new Map<string, { normalizedCommodity: string; locationKey: string }>();
          for (const record of uniqueRecords.values()) {
            const normalizedCommodity = normalizedName(record.commodity);
            const location = locationRow(record, observedAt);
            commodityRows.set(normalizedCommodity, {
              canonical_name: record.commodity,
              normalized_name: normalizedCommodity,
              last_seen_at: observedAt,
            });
            locationRows.set(location.location_key, location);
            recordKeys.set(record.sourceRecordKey, {
              normalizedCommodity,
              locationKey: location.location_key,
            });
          }
          emit({
            stage: 'dimension_resolution_started',
            runId,
            reportingDate: date,
            offset: cursorOffset,
            validUniqueRecords: uniqueRecords.size,
            uniqueCommodities: commodityRows.size,
            uniqueLocations: locationRows.size,
            maxBatchSize: MARKET_SYNC_DIMENSION_BATCH_SIZE,
          });
          // Dimension upserts are idempotent preparation; price rows and cursor remain atomic in commitPage.
          const commodityIds = new Map<string, string>();
          const commodityBatches = chunks([...commodityRows.values()], MARKET_SYNC_DIMENSION_BATCH_SIZE);
          for (const [index, batch] of commodityBatches.entries()) {
            await renewWriteLease('market_renew_sync_lease_before_commodity_batch', date, cursorOffset);
            emit({
              stage: 'dimension_batch_started',
              entity: 'commodity',
              batchIndex: index + 1,
              batchCount: commodityBatches.length,
              rowCount: batch.length,
            });
            const resolved = await databaseRequest(
              'market_commodities_bulk_upsert',
              (signal) => database.upsertCommodities(batch, signal),
            );
            for (const row of batch) {
              const id = resolved.get(row.normalized_name);
              if (!id) throw new Error(`Supabase did not resolve commodity key ${row.normalized_name}.`);
              commodityIds.set(row.normalized_name, id);
            }
            emit({
              stage: 'dimension_batch_completed',
              entity: 'commodity',
              batchIndex: index + 1,
              batchCount: commodityBatches.length,
              rowCount: batch.length,
              resolvedCount: resolved.size,
            });
          }

          const locationIds = new Map<string, string>();
          const locationBatches = chunks([...locationRows.values()], MARKET_SYNC_DIMENSION_BATCH_SIZE);
          for (const [index, batch] of locationBatches.entries()) {
            await renewWriteLease('market_renew_sync_lease_before_location_batch', date, cursorOffset);
            emit({
              stage: 'dimension_batch_started',
              entity: 'location',
              batchIndex: index + 1,
              batchCount: locationBatches.length,
              rowCount: batch.length,
            });
            const resolved = await databaseRequest(
              'market_locations_bulk_upsert',
              (signal) => database.upsertLocations(batch, signal),
            );
            for (const row of batch) {
              const id = resolved.get(row.location_key);
              if (!id) throw new Error(`Supabase did not resolve location key ${row.location_key}.`);
              locationIds.set(row.location_key, id);
            }
            emit({
              stage: 'dimension_batch_completed',
              entity: 'location',
              batchIndex: index + 1,
              batchCount: locationBatches.length,
              rowCount: batch.length,
              resolvedCount: resolved.size,
            });
          }

          for (const record of uniqueRecords.values()) {
            const keys = recordKeys.get(record.sourceRecordKey);
            const commodityId = keys ? commodityIds.get(keys.normalizedCommodity) : undefined;
            const marketLocationId = keys ? locationIds.get(keys.locationKey) : undefined;
            if (!commodityId || !marketLocationId) {
              throw new Error('Supabase did not resolve every price record dimension ID.');
            }
            records.push(priceRow(record, commodityId, marketLocationId, options.resourceId));
          }
          await renewWriteLease(
            'market_renew_sync_lease_before_commit',
            date,
            cursorOffset,
          );
          const commitInput = {
            syncKey,
            leaseOwner: leaseOwner!,
            leaseGeneration: leaseGeneration!,
            runId: runId!,
            expectedDate: date,
            expectedOffset: cursorOffset,
            sourceTotal: page.total,
            returnedRecordCount: rawCount,
            rejectedRecordCount: rejectedCount,
            deduplicatedRecordCount: deduplicatedCount,
            records,
            nextDate,
            nextOffset,
          };
          emit({
            stage: 'price_page_commit_started',
            runId,
            reportingDate: date,
            offset: cursorOffset,
            recordCount: records.length,
            nextReportingDate: nextDate,
            nextOffset,
          });
          let commitResult: MarketSyncPageCommitResult;
          try {
            commitResult = await databaseRequest(
              'market_commit_sync_page',
              (signal) => database.commitPage(commitInput, signal),
            );
            if (commitResult.processedCandidates !== records.length) {
              throw new Error('Database returned a candidate count that does not match the submitted unique records.');
            }
            emit({
              stage: 'price_page_commit_completed',
              runId,
              reportingDate: date,
              offset: cursorOffset,
              successfulUpsertOperations: commitResult.processedCandidates,
              priceRecordsInserted: commitResult.priceRecordsInserted,
              priceRecordsUpdated: commitResult.priceRecordsUpdated,
              priceRecordsUnchanged: commitResult.priceRecordsUnchanged,
            });
          } catch (commitError) {
            summary.uncertainCommit = true;
            summary.leaseRetainedForReconciliation = true;
            emit({
              stage: 'price_page_commit_uncertain',
              runId,
              reportingDate: date,
              offset: cursorOffset,
              error: safeMessage(commitError),
            });
            const authoritativeState = await databaseRequest(
              'market_sync_state_reconcile_commit',
              (signal) => database.getSyncState(syncKey, signal),
              true,
            );
            const authoritativeRun = authoritativeState?.last_run_id === runId
              ? await databaseRequest(
                'market_sync_run_reconcile_commit',
                (signal) => database.getRun(runId!, signal),
                true,
              )
              : undefined;
            const leaseStillOwned = authoritativeState?.lease_owner === leaseOwner
              && authoritativeState.lease_generation === leaseGeneration;
            const cursorMatches = rejectedCount > 0
              ? authoritativeState?.next_reporting_date === date
                && authoritativeState.next_offset === cursorOffset
                && (authoritativeRun?.pages_succeeded ?? 0) >= summary.pagesFetched
              : authoritativeState?.next_reporting_date === nextDate
                && authoritativeState.next_offset === nextOffset;
            const runCountersMatch = (authoritativeRun?.pages_succeeded ?? 0) >= summary.pagesFetched;
            if (authoritativeState?.last_run_id === runId
              && leaseStillOwned
              && cursorMatches
              && runCountersMatch
              && authoritativeRun?.records_upserted !== undefined
              && authoritativeRun.records_upserted >= summary.upsertedRecords
              && authoritativeRun.price_records_inserted !== null
              && authoritativeRun.price_records_inserted !== undefined
              && authoritativeRun.price_records_updated !== null
              && authoritativeRun.price_records_updated !== undefined
              && authoritativeRun.price_records_unchanged !== null
              && authoritativeRun.price_records_unchanged !== undefined
              && authoritativeRun.price_records_inserted >= summary.priceRecordsInserted
              && authoritativeRun.price_records_updated >= summary.priceRecordsUpdated
              && authoritativeRun.price_records_unchanged >= summary.priceRecordsUnchanged) {
              const processedCandidates = authoritativeRun.records_upserted - summary.upsertedRecords;
              const priceRecordsInserted = authoritativeRun.price_records_inserted - summary.priceRecordsInserted;
              const priceRecordsUpdated = authoritativeRun.price_records_updated - summary.priceRecordsUpdated;
              const priceRecordsUnchanged = authoritativeRun.price_records_unchanged - summary.priceRecordsUnchanged;
              if (processedCandidates !== priceRecordsInserted + priceRecordsUpdated + priceRecordsUnchanged) {
                finalErrorCode = 'commit_outcome_uncertain';
                finalErrorMessage = 'Page commit response was lost and the authoritative mutation counters do not reconcile with processed candidates.';
                throw new Error(finalErrorMessage);
              }
              commitResult = {
                processedCandidates,
                priceRecordsInserted,
                priceRecordsUpdated,
                priceRecordsUnchanged,
              };
              summary.uncertainCommit = false;
              summary.leaseRetainedForReconciliation = false;
              emit({
                stage: 'price_page_commit_reconciled',
                runId,
                reportingDate: date,
                offset: cursorOffset,
                successfulUpsertOperations: processedCandidates,
                priceRecordsInserted,
                priceRecordsUpdated,
                priceRecordsUnchanged,
                authoritativeCursor: {
                  reportingDate: authoritativeState.next_reporting_date,
                  offset: authoritativeState.next_offset,
                },
              });
            } else {
              if (authoritativeState) {
                cursorDate = authoritativeState.next_reporting_date;
                cursorOffset = authoritativeState.next_offset;
              }
              finalErrorCode = 'commit_outcome_uncertain';
              finalErrorMessage = 'Page commit response was lost and the authoritative cursor/run counters do not confirm its outcome. Lease retained for automatic expiry recovery; do not retry manually.';
              throw new Error(`${finalErrorMessage} ${safeMessage(commitError)}`);
            }
          }
          summary.upsertedRecords += commitResult.processedCandidates;
          result.upsertedRecords += commitResult.processedCandidates;
          summary.successfulUpsertOperations += commitResult.processedCandidates;
          summary.priceRecordsInserted += commitResult.priceRecordsInserted;
          summary.priceRecordsUpdated += commitResult.priceRecordsUpdated;
          summary.priceRecordsUnchanged += commitResult.priceRecordsUnchanged;
          result.priceRecordsInserted += commitResult.priceRecordsInserted;
          result.priceRecordsUpdated += commitResult.priceRecordsUpdated;
          result.priceRecordsUnchanged += commitResult.priceRecordsUnchanged;
          if (!summary.uncertainCommit) {
            emit({
              stage: 'cursor_advanced',
              runId,
              reportingDate: nextDate,
              offset: nextOffset,
            });
          }
        } else {
          result.upsertedRecords = 0;
        }

        cursorDate = nextDate;
        cursorOffset = nextOffset;
        if (options.signal?.aborted) {
          result.status = 'partial';
          finalErrorCode = 'interrupted';
          finalErrorMessage = 'Synchronization interrupted after the current page completed.';
          break;
        }
        if (isLastPage) {
          result.status = page.total === 0 ? 'empty' : 'completed';
          break;
        }
      }

      if (result.status === 'failed' || result.status === 'partial') break;
    }

    const completedThroughRange = cursorDate > throughDate
      && summary.rejectedRecords === 0
      && [...dateResults.values()].every((result) => result.status === 'completed' || result.status === 'empty');
    if (finalStatus !== 'backoff' && finalStatus !== 'failed') {
      finalStatus = completedThroughRange ? 'succeeded' : 'partial';
    }
    if (options.signal?.aborted && finalStatus !== 'failed' && finalStatus !== 'backoff') {
      finalStatus = 'partial';
      finalErrorCode = 'interrupted';
      finalErrorMessage = 'Synchronization stopped safely after the in-flight operation completed.';
    }
    if (options.write && runRegistered) {
      const released = await databaseRequest('market_release_sync_lease', (signal) => database.releaseLease({
          syncKey,
          leaseOwner: leaseOwner!,
          leaseGeneration: leaseGeneration!,
          runId: runId!,
          finalStatus,
          errorCode: finalErrorCode,
          errorMessage: finalErrorMessage,
          nextAttemptAt,
        }, signal), true);
      if (!released) {
        leaseLost = true;
        throw new Error('Database rejected lease release because this worker no longer owns the run.');
      }
      runRegistered = false;
      emit({ stage: 'lease_released', runId, finalStatus });
    }
  } catch (error) {
    const interrupted = options.signal?.aborted || error instanceof PilotInterruptedError;
    const budgetError = error instanceof BudgetReachedError ? error : undefined;
    const budgetExhausted = budgetError !== undefined;
    if (options.write && leaseOwner && leaseClaimAttempted && !runRegistered && !leaseLost) {
      summary.leaseRetainedForReconciliation = true;
      emit({
        stage: 'lease_cleanup_deferred',
        runId,
        reason: 'run_not_registered',
        message: 'Lease outcome cannot be safely released before run registration; automatic expiry recovery is required.',
      });
    }
    if (summary.uncertainCommit) {
      finalStatus = 'partial';
      finalErrorCode = 'commit_outcome_uncertain';
      finalErrorMessage = safeMessage(error);
      summary.leaseRetainedForReconciliation = true;
    } else if (budgetExhausted) {
      finalStatus = 'partial';
      finalErrorCode = budgetError.code;
      finalErrorMessage = safeMessage(error);
    } else {
      finalStatus = interrupted ? 'partial' : 'failed';
      finalErrorCode = interrupted ? 'interrupted' : 'worker_error';
      finalErrorMessage = safeMessage(error);
    }
    if (options.write && runRegistered && !leaseLost && !summary.uncertainCommit) {
      try {
        const released = await databaseRequest('market_release_sync_lease_after_error', (signal) =>
          database.releaseLease({
            syncKey,
            leaseOwner: leaseOwner!,
            leaseGeneration: leaseGeneration!,
            runId: runId!,
            finalStatus,
            errorCode: finalErrorCode,
            errorMessage: finalErrorMessage,
            nextAttemptAt: null,
          }, signal), true);
        if (!released) {
          throw new Error('Lease cleanup was rejected because this worker no longer owns the run.');
        }
        runRegistered = false;
        emit({ stage: 'lease_released', runId, finalStatus });
      } catch (cleanupError) {
        summary.leaseRetainedForReconciliation = true;
        error = new AggregateError(
          [error, cleanupError],
          `Market synchronization failed and lease cleanup also failed: ${safeMessage(cleanupError)}`,
        );
        finalErrorMessage = safeMessage(error);
      }
    }
    const activeResult = dateResults.get(cursorDate);
    if (activeResult && activeResult.status === 'pending') {
      activeResult.status = interrupted || budgetExhausted || summary.uncertainCommit || cursorOffset > 0
        ? 'partial'
        : 'failed';
    }
    emit({
      stage: interrupted ? 'interruption' : 'run_failed',
      runId,
      failureCode: finalErrorCode,
      error: finalErrorMessage,
      leaseRetainedForReconciliation: summary.leaseRetainedForReconciliation,
    });
  }

  summary.savedCursor = { reportingDate: cursorDate, offset: cursorOffset };
  summary.interrupted = options.signal?.aborted === true;
  summary.databaseRequestCount = databaseRequestCount;
  summary.databaseRequestDurationMs = databaseRequestDurationMs;
  summary.finalRunStatus = summary.interrupted
    ? 'interrupted'
    : options.write
      ? finalStatus
      : finalStatus === 'succeeded' ? 'dry-run' : finalStatus;
  summary.failureCode = finalErrorCode;
  summary.failureMessage = finalErrorMessage;
  return finish();
}

export function verifyPilotTargetProject(targetProject: string, supabaseUrl: string): void {
  let actualProject: string;
  try {
    const url = new URL(supabaseUrl);
    const match = url.hostname.match(/^([a-z0-9]+)\.supabase\.co$/i);
    if (url.protocol !== 'https:' || !match) throw new Error('Unexpected Supabase URL host');
    actualProject = match[1].toLowerCase();
  } catch {
    throw new Error('SUPABASE_URL must be the HTTPS project URL for the selected Supabase project.');
  }
  if (targetProject !== actualProject) {
    throw new Error(`Target project ${targetProject} does not match SUPABASE_URL project ${actualProject}.`);
  }
  if (targetProject === PRODUCTION_PROJECT_REF) {
    throw new Error('Production writes are disabled for the market synchronization pilot.');
  }
  if (targetProject !== PILOT_PROJECT_REF) {
    throw new Error(`Pilot writes are restricted to temporary project ${PILOT_PROJECT_REF}.`);
  }
}
