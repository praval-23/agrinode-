import assert from 'node:assert/strict';
import { afterEach, test } from 'node:test';
import { env } from '../src/config/env';
import {
  buildGovernmentRequestUrl,
  GovernmentMarketDataError,
  normalizeGovernmentRecordForSync,
  type GovernmentPage,
} from '../src/services/governmentMarketDataProvider';
import {
  addCalendarDays,
  getKarnatakaPilotDateRange,
  MARKET_SYNC_KEY,
  MARKET_SYNC_DIMENSION_BATCH_SIZE,
  runKarnatakaMarketPilot,
  verifyPilotTargetProject,
  type MarketCommodityUpsert,
  type MarketLocationUpsert,
  type MarketDatabaseUsage,
  type MarketSyncDatabase,
  type MarketSyncRun,
  type MarketSyncState,
} from '../src/services/marketSyncEngine';
import {
  historicalReplaySyncKey,
  parseMarketSyncArguments,
  runKarnatakaHistoricalReplay,
  validateHistoricalReplayRange,
  type HistoricalReplayWindow,
  type StoredMarketSourceIdentity,
} from '../src/services/marketHistoricalReplay';

const fixedNow = new Date('2026-11-25T10:00:00.000Z');
const originalApiKey = env.government.apiKey;

afterEach(() => {
  env.government.apiKey = originalApiKey;
});

function sourceDate(isoDate: string): string {
  const [year, month, day] = isoDate.split('-');
  return `${day}/${month}/${year}`;
}

function governmentRecord(arrivalDate: string, overrides: Record<string, unknown> = {}) {
  return {
    State: 'Karnataka',
    State_Code: 'KA',
    District: 'Kolar',
    District_Code: 'KOL',
    Market: 'Bangarpet APMC',
    Market_Code: 'BAPMC',
    Commodity: 'Tomato',
    Variety: 'Local',
    Grade: 'FAQ',
    Arrival_Date: arrivalDate,
    Min_Price: '1000',
    Max_Price: 1500,
    Modal_Price: '1250',
    Unit: 'quintal',
    ...overrides,
  };
}

function page(records: unknown[], total = records.length): GovernmentPage {
  const validRecords = records.filter((record): record is Record<string, unknown> =>
    Boolean(record) && typeof record === 'object' && !Array.isArray(record));
  return {
    total,
    records: validRecords,
    returnedRecordCount: records.length,
    rejectedRecordShapeCount: records.length - validRecords.length,
  };
}

function recordsWithDimensions(date: string, count: number, commodityCount: number, locationCount: number) {
  return Array.from({ length: count }, (_value, index) => governmentRecord(date, {
    Commodity: `Commodity ${index % commodityCount}`,
    Market: `Market ${index % locationCount}`,
    Market_Code: `M${index % locationCount}`,
    Record_ID: `record-${index}`,
  }));
}

class FakeDatabase implements MarketSyncDatabase {
  usage: MarketDatabaseUsage = {
    databaseName: 'test',
    sizeBytes: 11_000_000,
    warningThresholdBytes: 350_000_000,
    pauseThresholdBytes: 400_000_000,
    measuredAt: fixedNow.toISOString(),
  };
  state: MarketSyncState | undefined;
  syncKey = MARKET_SYNC_KEY;
  readonly runs = new Map<string, MarketSyncRun>();
  readonly replayWindows = new Map<string, HistoricalReplayWindow>();
  readonly commits: Array<Parameters<MarketSyncDatabase['commitPage']>[0]> = [];
  readonly commodityBatches: MarketCommodityUpsert[][] = [];
  readonly locationBatches: MarketLocationUpsert[][] = [];
  readonly priceRowsByKey = new Map<string, Record<string, unknown>>();
  readonly registeredRuns: string[] = [];
  readonly apiFailureLogs: string[] = [];
  claimCalls = 0;
  replayInitializationCalls = 0;
  renewCalls = 0;
  busy = false;
  cursorOffsetAfterClaim: number | null = null;
  storageReads = 0;
  releaseStatuses: string[] = [];
  loseLeaseOnRenew = false;
  failCommodityUpsert = false;
  failCommodityBatchAt: number | null = null;
  failRenewCallAt: number | null = null;
  blockCommodityUntilAbort = false;
  onCommodityBatchStarted?: () => void;
  omitCommodityId = false;
  omitLocationId = false;
  commitMode: 'success' | 'throw-before' | 'throw-after' = 'success';
  commitCalls = 0;
  readonly commodityIds = new Map<string, string>();
  readonly locationIds = new Map<string, string>();
  private idCount = 0;

  async getDatabaseUsage() {
    this.storageReads += 1;
    return { ...this.usage };
  }

  async getSyncState(syncKey: string) {
    assert.equal(syncKey, this.syncKey);
    return this.state ? { ...this.state } : undefined;
  }

  async getRun(runId: string) {
    const run = this.runs.get(runId);
    return run ? { ...run } : undefined;
  }

  async claimLease(_syncKey: string, leaseOwner: string, leaseSeconds: number) {
    this.claimCalls += 1;
    if (this.busy) return null;
    if (!this.state) {
      this.state = {
        status: 'idle',
        next_reporting_date: getKarnatakaPilotDateRange(fixedNow).start,
        next_offset: 0,
        last_run_id: null,
        next_attempt_at: null,
        lease_generation: 0,
      };
    }
    if (this.state.status === 'running'
      && this.state.lease_expires_at
      && Date.parse(this.state.lease_expires_at) <= fixedNow.getTime()) {
      const abandonedRun = this.state.last_run_id ? this.runs.get(this.state.last_run_id) : undefined;
      if (abandonedRun?.status === 'running') {
        abandonedRun.status = 'partial';
        abandonedRun.error_code = 'worker_lease_recovered';
      }
      this.state.last_run_id = null;
    }
    this.state.lease_generation = (this.state.lease_generation ?? 0) + 1;
    this.state.lease_owner = leaseOwner;
    this.state.lease_expires_at = new Date(fixedNow.getTime() + leaseSeconds * 1_000).toISOString();
    this.state.status = 'running';
    if (this.cursorOffsetAfterClaim !== null) this.state.next_offset = this.cursorOffsetAfterClaim;
    return this.state.lease_generation;
  }

  async claimHistoricalReplayLease(syncKey: string, leaseOwner: string, leaseSeconds: number) {
    assert.equal(syncKey, this.syncKey);
    return this.claimLease(syncKey, leaseOwner, leaseSeconds);
  }

  async insertRun(run: Parameters<MarketSyncDatabase['insertRun']>[0]) {
    this.registeredRuns.push(run.id);
    this.runs.set(run.id, {
      id: run.id,
      status: 'running',
      required_from_date: null,
      required_through_date: null,
      error_code: null,
      pages_succeeded: 0,
      records_upserted: 0,
      price_records_inserted: 0,
      price_records_updated: 0,
      price_records_unchanged: 0,
    });
  }

  async beginRun(input: Parameters<MarketSyncDatabase['beginRun']>[0]) {
    const run = this.runs.get(input.runId);
    if (!run || !this.state) return false;
    run.required_from_date = this.state.next_reporting_date;
    run.required_through_date = input.requiredThroughDate;
    this.state.last_run_id = input.runId;
    return true;
  }

  async beginHistoricalReplayRun(input: Parameters<NonNullable<MarketSyncDatabase['beginHistoricalReplayRun']>>[0]) {
    const run = this.runs.get(input.runId);
    if (!run || !this.state) return false;
    run.required_from_date = input.requiredFromDate;
    run.required_through_date = input.requiredThroughDate;
    this.state.last_run_id = input.runId;
    return true;
  }

  async initializeHistoricalReplay(
    replayId: string,
    startDate: string,
    throughDate: string,
  ): Promise<HistoricalReplayWindow> {
    this.replayInitializationCalls += 1;
    const syncKey = historicalReplaySyncKey(replayId);
    const existing = this.replayWindows.get(replayId);
    if (existing) {
      if (existing.startDate !== startDate || existing.throughDate !== throughDate) {
        throw new Error('Replay identifier is already bound to another historical range.');
      }
      this.syncKey = syncKey;
      return { ...existing, initialized: false };
    }
    if (this.state && this.syncKey === syncKey) {
      throw new Error('Existing replay cursor cannot be initialized or overwritten.');
    }
    this.syncKey = syncKey;
    this.state = {
      status: 'idle',
      next_reporting_date: startDate,
      next_offset: 0,
      last_run_id: null,
      next_attempt_at: null,
      lease_generation: 0,
    };
    const window = { replayId, syncKey, startDate, throughDate, initialized: true };
    this.replayWindows.set(replayId, window);
    return { ...window };
  }

  async getHistoricalReplayWindow(replayId: string) {
    this.syncKey = historicalReplaySyncKey(replayId);
    const window = this.replayWindows.get(replayId);
    return window ? { ...window, initialized: false } : undefined;
  }

  async listStoredPriceIdentities(
    startDate: string,
    throughDate: string,
    _resourceId: string,
  ): Promise<StoredMarketSourceIdentity[]> {
    return [...this.priceRowsByKey.values()]
      .filter((row) => String(row.reporting_date) >= startDate && String(row.reporting_date) <= throughDate)
      .map((row) => ({
        reportingDate: String(row.reporting_date),
        sourceRecordKey: String(row.source_record_key),
        observationKey: String(row.observation_key),
        minimumPrice: Number(row.minimum_price),
        maximumPrice: Number(row.maximum_price),
        modalPrice: Number(row.modal_price),
        originalUnit: row.original_unit === null ? null : String(row.original_unit),
      }));
  }

  async renewLease(_syncKey: string, leaseOwner: string, leaseGeneration: number, leaseSeconds: number) {
    this.renewCalls += 1;
    if (this.loseLeaseOnRenew
      || this.failRenewCallAt === this.renewCalls
      || this.state?.lease_owner !== leaseOwner
      || this.state.lease_generation !== leaseGeneration) return false;
    this.state.lease_expires_at = new Date(fixedNow.getTime() + leaseSeconds * 1_000).toISOString();
    return true;
  }

  async upsertCommodities(rows: MarketCommodityUpsert[], signal?: AbortSignal) {
    this.commodityBatches.push(rows);
    if (this.failCommodityUpsert
      || (this.failCommodityBatchAt !== null && this.commodityBatches.length === this.failCommodityBatchAt)) {
      throw new Error('test commodity upsert failure');
    }
    if (this.blockCommodityUntilAbort) {
      this.onCommodityBatchStarted?.();
      await new Promise<void>((_resolve, reject) => {
        if (signal?.aborted) {
          reject(new Error('database request aborted'));
          return;
        }
        signal?.addEventListener('abort', () => reject(new Error('database request aborted')), { once: true });
      });
    }
    const result = new Map<string, string>();
    for (const row of rows) {
      let id = this.commodityIds.get(row.normalized_name);
      if (!id) {
        id = `commodity-${row.normalized_name}`;
        this.commodityIds.set(row.normalized_name, id);
      }
      if (!this.omitCommodityId) result.set(row.normalized_name, id);
    }
    return result;
  }

  async upsertLocations(rows: MarketLocationUpsert[]) {
    this.locationBatches.push(rows);
    const result = new Map<string, string>();
    for (const row of rows) {
      let id = this.locationIds.get(row.location_key);
      if (!id) {
        id = `location-${row.location_key}`;
        this.locationIds.set(row.location_key, id);
      }
      if (!this.omitLocationId) result.set(row.location_key, id);
    }
    return result;
  }

  async commitPage(input: Parameters<MarketSyncDatabase['commitPage']>[0]) {
    this.commitCalls += 1;
    if (this.commitMode === 'throw-before') throw new Error('simulated commit transport timeout');
    this.commits.push(input);
    let priceRecordsInserted = 0;
    let priceRecordsUpdated = 0;
    let priceRecordsUnchanged = 0;
    const businessFields = [
      'commodity_id',
      'market_location_id',
      'variety',
      'grade',
      'reporting_date',
      'minimum_price',
      'maximum_price',
      'modal_price',
      'original_unit',
      'unit_verified',
      'source',
      'source_resource_id',
      'source_record_id',
      'observation_key',
      'source_record_key',
    ];
    for (const row of input.records) {
      const sourceKey = String(row.source_record_key);
      const previous = this.priceRowsByKey.get(sourceKey);
      if (!previous) {
        priceRecordsInserted += 1;
      } else if (businessFields.some((field) => previous[field] !== row[field])) {
        priceRecordsUpdated += 1;
      } else {
        priceRecordsUnchanged += 1;
      }
      this.priceRowsByKey.set(sourceKey, row);
    }
    const processedCandidates = priceRecordsInserted + priceRecordsUpdated + priceRecordsUnchanged;
    const run = this.runs.get(input.runId);
    if (run) {
      run.pages_succeeded = (run.pages_succeeded ?? 0) + 1;
      run.records_upserted = (run.records_upserted ?? 0) + processedCandidates;
      run.price_records_inserted = (run.price_records_inserted ?? 0) + priceRecordsInserted;
      run.price_records_updated = (run.price_records_updated ?? 0) + priceRecordsUpdated;
      run.price_records_unchanged = (run.price_records_unchanged ?? 0) + priceRecordsUnchanged;
    }
    if (this.state) {
      this.state.last_run_id = input.runId;
      if (input.rejectedRecordCount === 0) {
        this.state.next_reporting_date = input.nextDate;
        this.state.next_offset = input.nextOffset;
      }
    }
    if (this.commitMode === 'throw-after') {
      this.commitMode = 'success';
      throw new Error('simulated lost commit response');
    }
    return {
      processedCandidates,
      priceRecordsInserted,
      priceRecordsUpdated,
      priceRecordsUnchanged,
    };
  }

  async recordPageFailure(input: Parameters<MarketSyncDatabase['recordPageFailure']>[0]) {
    this.apiFailureLogs.push(input.errorCode);
    return true;
  }

  async releaseLease(input: Parameters<MarketSyncDatabase['releaseLease']>[0]) {
    if (this.state?.lease_owner !== input.leaseOwner
      || this.state.lease_generation !== input.leaseGeneration
      || this.state.last_run_id !== input.runId) return false;
    this.releaseStatuses.push(input.finalStatus);
    if (this.state) {
      this.state.status = input.finalStatus;
      this.state.lease_owner = null;
      this.state.lease_expires_at = null;
    }
    const run = this.runs.get(input.runId);
    if (run) {
      run.status = input.finalStatus;
      run.error_code = input.errorCode;
    }
    return true;
  }

  nextId() {
    this.idCount += 1;
    return `test-${this.idCount}`;
  }
}

test('computes exactly seven completed Asia/Kolkata dates across UTC boundaries', () => {
  const afterMidnightIndia = getKarnatakaPilotDateRange(new Date('2026-11-24T20:00:00.000Z'));
  assert.equal(afterMidnightIndia.start, '2026-11-18');
  assert.equal(afterMidnightIndia.through, '2026-11-24');
  assert.equal(afterMidnightIndia.dates.length, 7);
  assert.equal(afterMidnightIndia.dates.includes('2026-11-25'), false);

  const beforeMidnightIndia = getKarnatakaPilotDateRange(new Date('2026-11-24T18:29:59.000Z'));
  assert.equal(beforeMidnightIndia.start, '2026-11-17');
  assert.equal(beforeMidnightIndia.through, '2026-11-23');
});

test('builds exact State and Arrival_Date filters with descending date sort', () => {
  env.government.apiKey = 'sync-test-key';
  const url = new URL(buildGovernmentRequestUrl(
    { state: 'Karnataka' },
    'state',
    100,
    200,
    true,
    '24/11/2026',
  ));
  assert.equal(url.searchParams.get('filters[State]'), 'Karnataka');
  assert.equal(url.searchParams.get('filters[Arrival_Date]'), '24/11/2026');
  assert.equal(url.searchParams.get('sort[Arrival_Date]'), 'desc');
  assert.equal(url.searchParams.get('offset'), '200');
  assert.throws(() => buildGovernmentRequestUrl(
    { state: 'Karnataka' },
    'state',
    100,
    0,
    true,
    '31/02/2026',
  ), /valid DD\/MM\/YYYY/);
});

test('normalizes source records without unit conversion and preserves price variants', () => {
  const date = '24/11/2026';
  const first = normalizeGovernmentRecordForSync(governmentRecord(date), '2026-11-24');
  const variant = normalizeGovernmentRecordForSync(
    governmentRecord(date, { Modal_Price: '1300' }),
    '2026-11-24',
  );
  assert.equal(first.reportingDate, '2026-11-24');
  assert.equal(first.minimumPrice, 1000);
  assert.equal(first.maximumPrice, 1500);
  assert.equal(first.modalPrice, 1250);
  assert.equal(first.originalUnit, 'quintal');
  assert.equal(first.sourceRecordKey === variant.sourceRecordKey, false);
  assert.equal(first.observationKey, variant.observationKey);
  assert.equal(first.marketCode, 'BAPMC');
  assert.throws(
    () => normalizeGovernmentRecordForSync(governmentRecord('23/11/2026'), '2026-11-24'),
    /does not match the requested reporting date/,
  );
  assert.throws(
    () => normalizeGovernmentRecordForSync(governmentRecord(date, { State: 'Tamil Nadu' }), '2026-11-24'),
    /outside the Karnataka pilot scope/,
  );
});

test('does not commit different raw records that collide on the production source key', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  const date = sourceDate(range.start);
  const first = governmentRecord(date);
  const second = governmentRecord(date, { Commodity: ' tomato ' });
  assert.equal(
    normalizeGovernmentRecordForSync(first, range.start).sourceRecordKey,
    normalizeGovernmentRecordForSync(second, range.start).sourceRecordKey,
  );
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate) {
      return requestedDate === date ? page([first, second], 2) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });
  assert.equal(summary.failureCode, 'source_identity_collision');
  assert.equal(summary.sourceIdentityCollisions, 1);
  assert.equal(summary.uniqueSourceIdentities, 1);
  assert.equal(summary.exactRepeatedIdentities, 0);
  assert.equal(summary.rejectedRecords, 2);
  assert.equal(database.commits.length, 0);
  assert.equal(database.commodityBatches.length, 0);
});

test('dry-run reads government pages but performs no database writes', async () => {
  const database = new FakeDatabase();
  const calls: string[] = [];
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date) {
      calls.push(date);
      return page([], 0);
    },
  }, {
    write: false,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    sleep: async () => {},
  });
  assert.equal(summary.finalRunStatus, 'dry-run');
  assert.equal(summary.emptyDates.length, 7);
  assert.equal(summary.governmentRequestCount, 7);
  assert.equal(calls.length, 7);
  assert.equal(database.claimCalls, 0);
  assert.equal(database.registeredRuns.length, 0);
  assert.equal(database.commits.length, 0);
  assert.equal(summary.storageAfter?.sizeBytes, database.usage.sizeBytes);
});

test('write run persists all dates through fenced page commits and preserves raw units', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date) {
      return page([governmentRecord(date)]);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });

  assert.equal(summary.finalRunStatus, 'succeeded');
  assert.equal(summary.completedDates.length, 7);
  assert.equal(summary.returnedRecords, 7);
  assert.equal(summary.rawRecordsReceived, 7);
  assert.equal(summary.normalizedRecords, 7);
  assert.equal(summary.uniqueSourceIdentities, 7);
  assert.equal(summary.upsertedRecords, 7);
  assert.equal(summary.successfulUpsertOperations, 7);
  assert.equal(summary.priceRecordsInserted, 7);
  assert.equal(summary.priceRecordsUpdated, 0);
  assert.equal(summary.priceRecordsUnchanged, 0);
  assert.equal(summary.insertedRecords, null);
  assert.equal(summary.updatedRecords, null);
  assert.equal(summary.governmentRequestCount, 7);
  assert.equal(database.claimCalls, 1);
  assert.equal(database.commits.length, 7);
  assert.equal(database.state?.next_reporting_date, addCalendarDays(range.through, 1));
  const stored = database.commits[0].records[0];
  assert.equal(stored.minimum_price, 1000);
  assert.equal(stored.modal_price, 1250);
  assert.equal(stored.original_unit, 'quintal');
  assert.equal(stored.unit_verified, false);
  assert.equal(stored.source, 'data.gov.in');
});

test('processes 684- and 904-record dates in one request each and records empty dates', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  const calls: Array<{ date: string; offset: number; limit: number }> = [];
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date, offset, limit) {
      calls.push({ date, offset, limit });
      if (date === sourceDate(range.dates[0])) {
        const records = recordsWithDimensions(date, 684, 12, 14);
        return page(records, 684);
      }
      if (date === sourceDate(range.dates[1])) {
        const records = recordsWithDimensions(date, 904, 15, 18);
        return page(records, 904);
      }
      return page([], 0);
    },
  }, {
    write: false,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
  });
  assert.equal(summary.finalRunStatus, 'dry-run');
  assert.equal(summary.completedDates.length, 7);
  assert.equal(summary.emptyDates.length, 5);
  assert.equal(summary.rawRecordsReceived, 1_588);
  assert.equal(summary.uniqueSourceIdentities, 1_588);
  assert.equal(summary.governmentRequestCount, 7);
  assert.equal(calls.length, 7);
  assert.ok(calls.every((call) => call.offset === 0 && call.limit === 1_000));
});

test('default bounded budgets process all seven dates with one request each', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  const calls: Array<{ date: string; offset: number; limit: number }> = [];
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date, offset, limit) {
      calls.push({ date, offset, limit });
      return page(recordsWithDimensions(date, 700, 10, 12), 700);
    },
  }, {
    write: false,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    sleep: async () => {},
  });

  assert.equal(summary.mode, 'dry-run');
  assert.equal(summary.finalRunStatus, 'dry-run');
  assert.deepEqual(summary.requestedDates, range.dates);
  assert.equal(summary.completedDates.length, 7);
  assert.equal(summary.returnedRecords, 4_900);
  assert.equal(summary.governmentRequestCount, 7);
  assert.equal(summary.pagesFetched, 7);
  assert.ok(calls.every((call) => call.limit === 1_000 && call.offset === 0));
  assert.equal(database.claimCalls, 0);
  assert.equal(database.commits.length, 0);
});

test('accepts exactly 1000 rows and commits the complete response in one fenced page', async () => {
  const database = new FakeDatabase();
  const date = sourceDate(getKarnatakaPilotDateRange(fixedNow).start);
  const records = recordsWithDimensions(date, 1_000, 1_000, 1_000);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate, offset, limit) {
      assert.equal(offset, 0);
      assert.equal(limit, 1_000);
      return requestedDate === date ? page(records, 1_000) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });
  assert.equal(summary.finalRunStatus, 'succeeded');
  assert.equal(summary.uniqueSourceIdentities, 1_000);
  assert.equal(summary.successfulUpsertOperations, 1_000);
  assert.equal(database.commits[0].records.length, 1_000);
  assert.ok(database.commits[0].records.length <= 1_000);
  assert.ok(database.commodityBatches.every((batch) => batch.length <= MARKET_SYNC_DIMENSION_BATCH_SIZE));
  assert.ok(database.locationBatches.every((batch) => batch.length <= MARKET_SYNC_DIMENSION_BATCH_SIZE));
});

test('leaves a date unresolved when its reported total exceeds 1000', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  const date = sourceDate(range.start);
  const records = recordsWithDimensions(date, 1_000, 10, 10);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate, offset, limit) {
      assert.equal(offset, 0);
      assert.equal(limit, 1_000);
      return requestedDate === date ? page(records, 1_001) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });
  assert.equal(summary.finalRunStatus, 'partial');
  assert.equal(summary.failureCode, 'reported_total_exceeds_single_request_limit');
  assert.equal(summary.savedCursor?.reportingDate, range.start);
  assert.equal(summary.savedCursor?.offset, 0);
  assert.equal(database.commits.length, 0);
  assert.equal(database.commodityBatches.length, 0);
});

test('rejects invalid reported totals without committing', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date) {
      return date === sourceDate(range.start)
        ? page([governmentRecord(date)], Number.NaN)
        : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });
  assert.equal(summary.failureCode, 'invalid_source_total');
  assert.equal(summary.finalRunStatus, 'partial');
  assert.equal(summary.savedCursor?.offset, 0);
  assert.equal(database.commits.length, 0);
});

test('rejects unexpected states and reporting dates as unresolved coverage', async () => {
  const range = getKarnatakaPilotDateRange(fixedNow);
  for (const [overrides, reason] of [
    [{ State: 'Maharashtra' }, 'unexpected_state'],
    [{ Arrival_Date: sourceDate(addCalendarDays(range.start, -1)) }, 'unexpected_reporting_date'],
  ] as const) {
    const database = new FakeDatabase();
    const summary = await runKarnatakaMarketPilot(database, {
      async getExactDatePage(date) {
        return date === sourceDate(range.start)
          ? page([governmentRecord(date, overrides)])
          : page([], 0);
      },
    }, {
      write: true,
      resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
      now: () => new Date(fixedNow),
      createId: () => database.nextId(),
    });
    assert.equal(summary.failureCode, reason);
    assert.equal(summary.savedCursor?.offset, 0);
    assert.equal(database.commits.length, 0);
    assert.equal(database.commodityBatches.length, 0);
  }
});

test('resolves repeated page dimensions in two keyed bulk requests', async () => {
  const database = new FakeDatabase();
  const date = sourceDate(getKarnatakaPilotDateRange(fixedNow).start);
  const records = recordsWithDimensions(date, 500, 63, 68);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate) {
      return requestedDate === date ? page(records, records.length) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });

  assert.equal(summary.finalRunStatus, 'succeeded');
  assert.deepEqual(database.commodityBatches.map((batch) => batch.length), [63]);
  assert.deepEqual(database.locationBatches.map((batch) => batch.length), [68]);
  assert.equal(summary.databaseRequestCount, 40);
  assert.equal(database.commits[0].records.length, 500);
});

test('chunks 500 unique dimensions into batches of at most 100 rows', async () => {
  const database = new FakeDatabase();
  const date = sourceDate(getKarnatakaPilotDateRange(fixedNow).start);
  const records = recordsWithDimensions(date, 500, 500, 500);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate) {
      return requestedDate === date ? page(records, records.length) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });

  assert.equal(summary.finalRunStatus, 'succeeded');
  assert.deepEqual(database.commodityBatches.map((batch) => batch.length), [100, 100, 100, 100, 100]);
  assert.deepEqual(database.locationBatches.map((batch) => batch.length), [100, 100, 100, 100, 100]);
  assert.equal(summary.databaseRequestCount, 56);
  assert.equal(database.commits[0].records.length, 500);
  assert.ok([...database.commodityBatches, ...database.locationBatches]
    .every((batch) => batch.length <= MARKET_SYNC_DIMENSION_BATCH_SIZE));
});

test('stops dimension batches when lease fencing fails and preserves the price cursor', async () => {
  const database = new FakeDatabase();
  database.failRenewCallAt = 3;
  const date = sourceDate(getKarnatakaPilotDateRange(fixedNow).start);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate) {
      return requestedDate === date ? page([governmentRecord(date)]) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });

  assert.equal(summary.finalRunStatus, 'failed');
  assert.equal(database.commodityBatches.length, 1);
  assert.equal(database.locationBatches.length, 0);
  assert.equal(database.commits.length, 0);
  assert.equal(database.state?.next_reporting_date, getKarnatakaPilotDateRange(fixedNow).start);
  assert.deepEqual(database.releaseStatuses, []);
});

test('reuses IDs returned for existing normalized dimension keys', async () => {
  const database = new FakeDatabase();
  const date = sourceDate(getKarnatakaPilotDateRange(fixedNow).start);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate) {
      if (requestedDate !== date) return page([], 0);
      return page([
        governmentRecord(date, {
          Record_ID: 'row-1',
          Modal_Price: '1201',
        }),
        governmentRecord(date, {
          Record_ID: 'row-2',
          Modal_Price: '1202',
        }),
      ], 2);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });

  assert.equal(summary.finalRunStatus, 'succeeded');
  assert.equal(database.commodityIds.size, 1);
  assert.equal(database.locationIds.size, 1);
  assert.equal(database.commits[0].records[0].commodity_id, database.commits[0].records[1].commodity_id);
  assert.equal(database.commits[0].records[0].market_location_id, database.commits[0].records[1].market_location_id);
});

test('does not commit when a bulk response omits a required dimension ID', async () => {
  const database = new FakeDatabase();
  database.omitLocationId = true;
  const date = sourceDate(getKarnatakaPilotDateRange(fixedNow).start);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate) {
      return requestedDate === date ? page([governmentRecord(date)]) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });

  assert.equal(summary.finalRunStatus, 'failed');
  assert.equal(database.commits.length, 0);
  assert.deepEqual(database.releaseStatuses, ['failed']);
});

test('partial dimension batch failure preserves cursor and releases the owned lease', async () => {
  const database = new FakeDatabase();
  database.failCommodityBatchAt = 2;
  const date = sourceDate(getKarnatakaPilotDateRange(fixedNow).start);
  const records = recordsWithDimensions(date, 500, 500, 500);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate) {
      return requestedDate === date ? page(records, records.length) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });

  assert.equal(summary.finalRunStatus, 'failed');
  assert.equal(database.commodityBatches.length, 2);
  assert.equal(database.locationBatches.length, 0);
  assert.equal(database.commits.length, 0);
  assert.equal(database.state?.next_reporting_date, getKarnatakaPilotDateRange(fixedNow).start);
  assert.deepEqual(database.releaseStatuses, ['failed']);
});

test('reconciles an uncertain commit response without replaying a committed price page', async () => {
  const database = new FakeDatabase();
  database.commitMode = 'throw-after';
  const date = sourceDate(getKarnatakaPilotDateRange(fixedNow).start);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate) {
      return requestedDate === date ? page([governmentRecord(date, { Record_ID: 'price-1' })]) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });

  assert.equal(summary.finalRunStatus, 'succeeded');
  assert.equal(summary.uncertainCommit, false);
  assert.equal(summary.leaseRetainedForReconciliation, false);
  assert.equal(database.commitCalls, 7);
  assert.equal(database.priceRowsByKey.size, 1);
  assert.equal(summary.upsertedRecords, 1);
  assert.equal(summary.priceRecordsInserted, 1);
  assert.equal(summary.priceRecordsUpdated, 0);
  assert.equal(summary.priceRecordsUnchanged, 0);
});

test('retains the lease when commit outcome cannot be confirmed and preserves the cursor', async () => {
  const database = new FakeDatabase();
  database.commitMode = 'throw-before';
  const start = getKarnatakaPilotDateRange(fixedNow).start;
  const date = sourceDate(start);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate) {
      return requestedDate === date ? page([governmentRecord(date, { Record_ID: 'price-1' })]) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });

  assert.equal(summary.finalRunStatus, 'partial');
  assert.equal(summary.failureCode, 'commit_outcome_uncertain');
  assert.equal(summary.uncertainCommit, true);
  assert.equal(summary.leaseRetainedForReconciliation, true);
  assert.deepEqual(summary.savedCursor, { reportingDate: start, offset: 0 });
  assert.equal(database.commits.length, 0);
  assert.equal(database.commitCalls, 1);
  assert.deepEqual(database.releaseStatuses, []);
});

test('expired lease recovery marks the abandoned run partial and resumes its cursor', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  database.state = {
    status: 'running',
    next_reporting_date: range.start,
    next_offset: 0,
    last_run_id: 'abandoned-run',
    next_attempt_at: null,
    lease_owner: 'previous-owner',
    lease_generation: 1,
    lease_expires_at: new Date(fixedNow.getTime() - 1_000).toISOString(),
  };
  database.runs.set('abandoned-run', {
    id: 'abandoned-run',
    status: 'running',
    required_from_date: range.start,
    required_through_date: range.through,
    error_code: null,
    pages_succeeded: 0,
    records_upserted: 0,
  });
  const firstPage: Array<{ date: string; offset: number }> = [];
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date, offset) {
      if (firstPage.length === 0) firstPage.push({ date, offset });
      return page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });

  assert.equal(summary.finalRunStatus, 'succeeded');
  assert.deepEqual(firstPage, [{ date: sourceDate(range.start), offset: 0 }]);
  assert.equal(database.runs.get('abandoned-run')?.status, 'partial');
  assert.equal(database.runs.get('abandoned-run')?.error_code, 'worker_lease_recovered');
  assert.equal(database.state?.lease_generation, 2);
});

test('bounds database calls and cancels an in-flight batch on timeout', async () => {
  const database = new FakeDatabase();
  database.blockCommodityUntilAbort = true;
  const date = sourceDate(getKarnatakaPilotDateRange(fixedNow).start);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate) {
      return requestedDate === date ? page([governmentRecord(date)]) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
    databaseRequestTimeoutMs: 10,
  });

  assert.equal(summary.finalRunStatus, 'failed');
  assert.match(summary.failureMessage ?? '', /timed out during market_commodities_bulk_upsert/);
  assert.equal(database.commits.length, 0);
  assert.deepEqual(database.releaseStatuses, ['failed']);
});

test('gracefully interrupts work, stops new pages, and releases the lease as partial', async () => {
  const database = new FakeDatabase();
  database.blockCommodityUntilAbort = true;
  const controller = new AbortController();
  database.onCommodityBatchStarted = () => controller.abort();
  const date = sourceDate(getKarnatakaPilotDateRange(fixedNow).start);
  let pageRequests = 0;
  const run = runKarnatakaMarketPilot(database, {
    async getExactDatePage(requestedDate) {
      pageRequests += 1;
      return requestedDate === date ? page([governmentRecord(date)]) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
    signal: controller.signal,
    getShutdownSignal: () => 'SIGINT',
  });
  const summary = await run;

  assert.equal(summary.finalRunStatus, 'interrupted');
  assert.equal(summary.interrupted, true);
  assert.equal(pageRequests, 1);
  assert.equal(database.commits.length, 0);
  assert.deepEqual(database.releaseStatuses, ['partial']);
});

test('resumes a fixed partial window from the saved exact-date cursor', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  const secondDate = range.dates[1];
  database.state = {
    status: 'partial',
    next_reporting_date: secondDate,
    next_offset: 0,
    last_run_id: 'prior-run',
    next_attempt_at: null,
  };
  database.runs.set('prior-run', {
    id: 'prior-run',
    status: 'partial',
    required_from_date: range.start,
    required_through_date: range.through,
  });
  const calls: string[] = [];
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date) {
      calls.push(date);
      return page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });
  assert.equal(summary.resumed, true);
  assert.equal(summary.requestedThroughDate, range.through);
  assert.equal(calls[0], sourceDate(secondDate));
  assert.equal(summary.completedDates.length, 7);
});

test('lease conflict performs no upstream request or run registration', async () => {
  const database = new FakeDatabase();
  database.busy = true;
  let requests = 0;
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage() {
      requests += 1;
      return page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
  });
  assert.equal(summary.finalRunStatus, 'busy');
  assert.equal(requests, 0);
  assert.equal(database.registeredRuns.length, 0);
});

test('stale workers stop before fetching and do not attempt lease release', async () => {
  const database = new FakeDatabase();
  database.loseLeaseOnRenew = true;
  let requests = 0;
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage() {
      requests += 1;
      return page([]);
    },
  }, { write: true, resourceId: 'resource', now: () => new Date(fixedNow), createId: () => database.nextId() });
  assert.equal(requests, 0);
  assert.equal(database.commits.length, 0);
  assert.deepEqual(database.releaseStatuses, []);
  assert.equal(summary.finalRunStatus, 'failed');
  assert.equal(summary.failureCode, 'worker_error');
});

test('unexpected page preparation errors release the registered lease as failed', async () => {
  const database = new FakeDatabase();
  database.failCommodityUpsert = true;
  const range = getKarnatakaPilotDateRange(fixedNow);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage() {
      return page([governmentRecord(sourceDate(range.start))]);
    },
  }, { write: true, resourceId: 'resource', now: () => new Date(fixedNow), createId: () => database.nextId() });
  assert.deepEqual(database.releaseStatuses, ['failed']);
  assert.equal(summary.finalRunStatus, 'failed');
  assert.match(summary.failureMessage ?? '', /test commodity upsert failure/);
});

test('rejects malformed rows without dimension upserts or a price commit', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date) {
      return page([governmentRecord(date, { Modal_Price: '-1' })]);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });
  assert.equal(summary.finalRunStatus, 'partial');
  assert.equal(summary.rejectedRecords, 1);
  assert.equal(summary.coverageUnresolvedDates[0].reason, 'normalization_rejected');
  assert.equal(summary.savedCursor?.reportingDate, range.start);
  assert.equal(summary.savedCursor?.offset, 0);
  assert.equal(database.commits.length, 0);
  assert.equal(database.commodityBatches.length, 0);
});

test('deduplicates exact page duplicates without collapsing distinct price variants', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date) {
      if (date !== sourceDate(range.start)) return page([], 0);
      const standard = governmentRecord(date);
      return page([
        standard,
        { ...standard },
        governmentRecord(date, { Modal_Price: 1300 }),
      ], 3);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });
  assert.equal(summary.finalRunStatus, 'succeeded');
  assert.equal(summary.deduplicatedRecords, 1);
  assert.equal(summary.rawRecordsReceived, 3);
  assert.equal(summary.normalizedRecords, 3);
  assert.equal(summary.uniqueSourceIdentities, 2);
  assert.equal(summary.exactRepeatedIdentities, 1);
  assert.equal(summary.successfulUpsertOperations, 2);
  assert.equal(database.commits[0].records.length, 2);
  assert.notEqual(
    database.commits[0].records[0].source_record_key,
    database.commits[0].records[1].source_record_key,
  );
  assert.equal(
    database.commits[0].records[0].observation_key,
    database.commits[0].records[1].observation_key,
  );
});

test('truncated single responses are unresolved and do not advance the cursor', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  database.priceRowsByKey.set('previously-committed', { source_record_key: 'previously-committed' });
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date) {
      if (date === sourceDate(range.start)) return page([governmentRecord(date)], 2);
      return page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
    budget: { maxPages: 1, maxRequests: 5, maxRecords: 5 },
  });
  assert.equal(summary.finalRunStatus, 'partial');
  assert.equal(summary.failureCode, 'single_response_truncated');
  assert.equal(summary.savedCursor?.reportingDate, range.start);
  assert.equal(summary.savedCursor?.offset, 0);
  assert.equal(summary.completedDates.length, 0);
  assert.equal(database.commits.length, 0);
  assert.equal(database.priceRowsByKey.has('previously-committed'), true);
});

test('execution budget exhaustion during page preparation is partial and releases the lease', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  let currentTime = fixedNow.getTime();
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date) {
      currentTime += 50;
      return date === sourceDate(range.start) ? page([governmentRecord(date)]) : page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(currentTime),
    createId: () => database.nextId(),
    budget: { maxDurationMs: 50 },
    log: () => {},
  });

  assert.equal(summary.finalRunStatus, 'partial');
  assert.equal(summary.failureCode, 'execution_budget_exhausted');
  assert.deepEqual(summary.savedCursor, { reportingDate: range.start, offset: 0 });
  assert.equal(database.commits.length, 0);
  assert.deepEqual(database.releaseStatuses, ['partial']);
});

test('does not commit when the remaining request limit cannot cover the reported total', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(_date, _offset, limit) {
      assert.equal(limit, 1);
      return page([
        governmentRecord(sourceDate(range.start)),
        governmentRecord(sourceDate(range.start), { Variety: 'Hybrid' }),
      ], 2);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
    budget: { maxRecords: 1 },
  });
  assert.equal(summary.finalRunStatus, 'partial');
  assert.equal(summary.failureCode, 'request_limit_below_reported_total');
  assert.equal(summary.savedCursor?.offset, 0);
  assert.equal(database.commits.length, 0);
});

test('inconsistent single-response totals stop without committing or advancing', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage(date) {
      if (date === sourceDate(range.start)) return page([governmentRecord(date)], 2);
      return page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });
  assert.equal(summary.finalRunStatus, 'partial');
  assert.equal(summary.sourceTotalChanges, 0);
  assert.equal(summary.failureCode, 'single_response_truncated');
  assert.equal(database.commits.length, 0);
  assert.equal(summary.savedCursor?.reportingDate, range.start);
  assert.equal(summary.savedCursor?.offset, 0);
  assert.deepEqual(database.apiFailureLogs, ['single_response_truncated']);
});

test('a legacy nonzero cursor cannot be resumed by the single-request strategy', async () => {
  const database = new FakeDatabase();
  const range = getKarnatakaPilotDateRange(fixedNow);
  database.state = {
    status: 'backoff',
    next_reporting_date: range.start,
    next_offset: 1,
    last_run_id: 'previous-run',
    next_attempt_at: null,
  };
  database.runs.set('previous-run', {
    id: 'previous-run',
    status: 'backoff',
    required_from_date: range.start,
    required_through_date: range.through,
    error_code: 'upstream_total_changed',
  });
  let requests = 0;
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage() {
      requests += 1;
      return page([]);
    },
  }, { write: true, resourceId: 'resource', now: () => new Date(fixedNow) });
  assert.equal(database.claimCalls, 0);
  assert.equal(requests, 0);
  assert.equal(summary.failureCode, 'legacy_nonzero_cursor');
  assert.equal(summary.finalRunStatus, 'partial');
  assert.deepEqual(summary.savedCursor, { reportingDate: range.start, offset: 1 });
});

test('rechecks the cursor after lease acquisition before requesting a page', async () => {
  const database = new FakeDatabase();
  database.cursorOffsetAfterClaim = 1;
  const range = getKarnatakaPilotDateRange(fixedNow);
  let requests = 0;
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage() {
      requests += 1;
      return page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    createId: () => database.nextId(),
  });
  assert.equal(summary.failureCode, 'legacy_nonzero_cursor');
  assert.equal(summary.savedCursor?.reportingDate, range.start);
  assert.equal(summary.savedCursor?.offset, 1);
  assert.equal(requests, 0);
  assert.equal(database.commits.length, 0);
  assert.deepEqual(database.releaseStatuses, ['partial']);
});

test('storage warning permits sync but pause threshold blocks all writes', async () => {
  const warningDatabase = new FakeDatabase();
  warningDatabase.usage.sizeBytes = 350_000_000;
  const warningSummary = await runKarnatakaMarketPilot(warningDatabase, {
    async getExactDatePage() {
      return page([], 0);
    },
  }, {
    write: false,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
  });
  assert.equal(warningSummary.storageWarning, true);
  assert.equal(warningSummary.finalRunStatus, 'dry-run');

  const pausedDatabase = new FakeDatabase();
  pausedDatabase.usage.sizeBytes = 400_000_000;
  let requests = 0;
  const pausedSummary = await runKarnatakaMarketPilot(pausedDatabase, {
    async getExactDatePage() {
      requests += 1;
      return page([], 0);
    },
  }, {
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
  });
  assert.equal(pausedSummary.finalRunStatus, 'paused-storage');
  assert.equal(requests, 0);
  assert.equal(pausedDatabase.claimCalls, 0);
});

test('retries transient upstream errors within the retry budget', async () => {
  const database = new FakeDatabase();
  let firstCall = true;
  const delays: number[] = [];
  const summary = await runKarnatakaMarketPilot(database, {
    async getExactDatePage() {
      if (firstCall) {
        firstCall = false;
        throw new GovernmentMarketDataError('rate_limit', 'temporary upstream error', { retryAfterMs: 2_500 });
      }
      return page([], 0);
    },
  }, {
    write: false,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
    sleep: async (milliseconds) => { delays.push(milliseconds); },
  });
  assert.equal(summary.retryCount, 1);
  assert.equal(summary.governmentRequestCount, 8);
  assert.equal(summary.emptyDates.length, 7);
  assert.deepEqual(delays, [2_500]);
});

test('target verification rejects production and mismatched project configuration', () => {
  verifyPilotTargetProject(
    'bnpmvhlbvvughfbpeeuj',
    'https://bnpmvhlbvvughfbpeeuj.supabase.co',
  );
  assert.throws(
    () => verifyPilotTargetProject('rheacskuxmrxcoxvycmf', 'https://rheacskuxmrxcoxvycmf.supabase.co'),
    /Production writes are disabled/,
  );
  assert.throws(
    () => verifyPilotTargetProject('bnpmvhlbvvughfbpeeuj', 'https://rheacskuxmrxcoxvycmf.supabase.co'),
    /does not match SUPABASE_URL/,
  );
});

test('validates explicit replay dates across the Asia/Kolkata rollover and keeps writes opt-in', () => {
  const afterIndiaMidnight = new Date('2026-11-25T18:31:00.000Z');
  const range = validateHistoricalReplayRange(
    '2026-11-19',
    '2026-11-25',
    afterIndiaMidnight,
  );
  assert.equal(range.dates.length, 7);
  assert.equal(range.dates[0], '2026-11-19');
  assert.equal(range.dates[6], '2026-11-25');

  const parsed = parseMarketSyncArguments([
    '--target-project', 'bnpmvhlbvvughfbpeeuj',
    '--historical-replay',
    '--replay-id', '11111111-1111-4111-8111-111111111111',
    '--start-date', '2026-11-18',
    '--through-date', '2026-11-24',
  ], fixedNow);
  assert.equal(parsed.write, false);
  assert.equal(parsed.historicalReplay?.replayId, '11111111-1111-4111-8111-111111111111');
  assert.throws(
    () => validateHistoricalReplayRange('2026-11-18', '2026-11-25', fixedNow),
    /limited to 7/,
  );
  assert.throws(
    () => validateHistoricalReplayRange('2026-11-25', '2026-11-24', fixedNow),
    /on or before/,
  );
  assert.throws(
    () => parseMarketSyncArguments(['--historical-replay', '--replay-id', 'bad'], fixedNow),
    /requires --replay-id, --start-date, and --through-date/,
  );
});

test('initializes a new isolated replay cursor once and refuses reuse with a different range', async () => {
  const database = new FakeDatabase();
  const replayId = '11111111-1111-4111-8111-111111111111';
  const window = await database.initializeHistoricalReplay(replayId, '2026-11-18', '2026-11-24');
  assert.equal(window.syncKey, historicalReplaySyncKey(replayId));
  assert.equal(database.state?.next_reporting_date, '2026-11-18');
  assert.equal(database.state?.next_offset, 0);

  database.state!.next_reporting_date = '2026-11-20';
  const repeated = await database.initializeHistoricalReplay(replayId, '2026-11-18', '2026-11-24');
  assert.equal(repeated.initialized, false);
  assert.equal(database.state?.next_reporting_date, '2026-11-20');
  await assert.rejects(
    database.initializeHistoricalReplay(replayId, '2026-11-19', '2026-11-24'),
    /already bound/,
  );

  const existingCursor = new FakeDatabase();
  existingCursor.syncKey = historicalReplaySyncKey(replayId);
  existingCursor.state = {
    status: 'partial',
    next_reporting_date: '2026-11-20',
    next_offset: 0,
    last_run_id: null,
    next_attempt_at: null,
    lease_generation: 1,
  };
  await assert.rejects(
    existingCursor.initializeHistoricalReplay(replayId, '2026-11-18', '2026-11-24'),
    /cannot be initialized or overwritten/,
  );
});

test('historical replay remains read-only by default and does not initialize its cursor in dry-run mode', async () => {
  const database = new FakeDatabase();
  let requests = 0;
  const result = await runKarnatakaHistoricalReplay(database, {
    async getExactDatePage(requestedDate) {
      requests += 1;
      return page([governmentRecord(requestedDate)], 1);
    },
  }, {
    replayId: '44444444-4444-4444-8444-444444444444',
    startDate: '2026-11-18',
    throughDate: '2026-11-18',
    write: false,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
  });

  assert.equal(result.summary.finalRunStatus, 'dry-run');
  assert.equal(requests, 1);
  assert.equal(database.replayInitializationCalls, 0);
  assert.equal(database.claimCalls, 0);
  assert.equal(database.commits.length, 0);
  assert.equal(database.state, undefined);
});

test('historical replay storage pause prevents cursor initialization and all API requests', async () => {
  const database = new FakeDatabase();
  database.usage.sizeBytes = 400_000_000;
  let requests = 0;
  const result = await runKarnatakaHistoricalReplay(database, {
    async getExactDatePage() {
      requests += 1;
      return page([], 0);
    },
  }, {
    replayId: '66666666-6666-4666-8666-666666666666',
    startDate: '2026-11-18',
    throughDate: '2026-11-18',
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
  });

  assert.equal(result.summary.finalRunStatus, 'paused-storage');
  assert.equal(database.replayInitializationCalls, 0);
  assert.equal(database.claimCalls, 0);
  assert.equal(requests, 0);
});

test('finalizes a fenced replay whose last atomic commit advanced the cursor before worker recovery', async () => {
  const database = new FakeDatabase();
  const replayId = '55555555-5555-4555-8555-555555555555';
  const replayWindow = await database.initializeHistoricalReplay(replayId, '2026-11-18', '2026-11-18');
  const abandonedRunId = 'abandoned-replay-run';
  database.runs.set(abandonedRunId, {
    id: abandonedRunId,
    status: 'running',
    required_from_date: replayWindow.startDate,
    required_through_date: replayWindow.throughDate,
    error_code: null,
    pages_succeeded: 1,
    records_upserted: 1,
  });
  database.state = {
    status: 'running',
    next_reporting_date: '2026-11-19',
    next_offset: 0,
    last_run_id: abandonedRunId,
    next_attempt_at: null,
    lease_owner: 'expired-worker',
    lease_expires_at: '2026-11-25T09:00:00.000Z',
    lease_generation: 1,
  };
  let requests = 0;
  const result = await runKarnatakaHistoricalReplay(database, {
    async getExactDatePage() {
      requests += 1;
      return page([], 0);
    },
  }, {
    replayId,
    startDate: replayWindow.startDate,
    throughDate: replayWindow.throughDate,
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
  });

  assert.equal(result.summary.finalRunStatus, 'succeeded');
  assert.equal(requests, 0);
  assert.equal(database.state.next_reporting_date, '2026-11-19');
  assert.equal(database.runs.get(abandonedRunId)?.status, 'partial');
});

test('replays identical normalized inputs idempotently and reports distinct price variants', async () => {
  const database = new FakeDatabase();
  const records = [
    governmentRecord(sourceDate('2026-11-18'), { Record_ID: 'variant-a', Modal_Price: '1250' }),
    governmentRecord(sourceDate('2026-11-18'), { Record_ID: 'variant-b', Modal_Price: '1300' }),
  ];
  const runReplay = (replayId: string) => runKarnatakaHistoricalReplay(database, {
    async getExactDatePage() {
      return page(records, records.length);
    },
  }, {
    replayId,
    startDate: '2026-11-18',
    throughDate: '2026-11-18',
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
  });

  const first = await runReplay('11111111-1111-4111-8111-111111111111');
  assert.equal(first.summary.finalRunStatus, 'succeeded');
  assert.equal(first.sourceReconciliation.newIdentitiesAbsentFromOriginalDatabase, 2);
  assert.equal(first.sourceReconciliation.distinctPriceVariantGroups, 1);
  assert.equal(first.sourceReconciliation.distinctPriceVariants, 2);
  assert.equal(first.summary.priceRecordsInserted, 2);
  assert.equal(first.summary.priceRecordsUpdated, 0);
  assert.equal(first.summary.priceRecordsUnchanged, 0);
  assert.equal(database.priceRowsByKey.size, 2);
  assert.equal(database.commodityIds.size, 1);
  assert.equal(database.locationIds.size, 1);

  const second = await runReplay('22222222-2222-4222-8222-222222222222');
  assert.equal(second.summary.finalRunStatus, 'succeeded');
  assert.equal(second.sourceReconciliation.identitiesPresentInBothDatasets, 2);
  assert.equal(second.sourceReconciliation.newIdentitiesAbsentFromOriginalDatabase, 0);
  assert.equal(second.summary.priceRecordsInserted, 0);
  assert.equal(second.summary.priceRecordsUpdated, 0);
  assert.equal(second.summary.priceRecordsUnchanged, 2);
  assert.equal(database.priceRowsByKey.size, 2);
  assert.equal(database.commodityIds.size, 1);
  assert.equal(database.locationIds.size, 1);
});

test('does not advance an unresolved replay date and safely resumes the same replay identifier', async () => {
  const database = new FakeDatabase();
  const replayId = '33333333-3333-4333-8333-333333333333';
  const invalid = await runKarnatakaHistoricalReplay(database, {
    async getExactDatePage() {
      return page([governmentRecord(sourceDate('2026-11-19'))], 1);
    },
  }, {
    replayId,
    startDate: '2026-11-18',
    throughDate: '2026-11-18',
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
  });
  assert.equal(invalid.summary.finalRunStatus, 'partial');
  assert.equal(invalid.summary.coverageUnresolvedDates[0]?.reason, 'unexpected_reporting_date');
  assert.equal(invalid.sourceReconciliation.unresolvedReportingDates[0]?.date, '2026-11-18');
  assert.equal(database.state?.next_reporting_date, '2026-11-18');
  assert.equal(database.commits.length, 0);

  const resumed = await runKarnatakaHistoricalReplay(database, {
    async getExactDatePage(requestedDate) {
      return page([governmentRecord(requestedDate)], 1);
    },
  }, {
    replayId,
    startDate: '2026-11-18',
    throughDate: '2026-11-18',
    write: true,
    resourceId: '35985678-0d79-46b4-9ed6-6f13308a1d24',
    now: () => new Date(fixedNow),
  });
  assert.equal(resumed.summary.resumed, true);
  assert.equal(resumed.summary.finalRunStatus, 'succeeded');
  assert.equal(database.state?.next_reporting_date, '2026-11-19');
  assert.equal(database.commits.length, 1);
});
