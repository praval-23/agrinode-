import { addCalendarDays, runKarnatakaMarketPilot, type MarketSyncDatabase, type MarketSyncProvider, type MarketSyncSummary } from './marketSyncEngine';
import {
  normalizeGovernmentRecordForSync,
  type GovernmentPage,
} from './governmentMarketDataProvider';
import { rawGovernmentRecordFingerprint } from './marketSourceReconciliation';

export const HISTORICAL_REPLAY_SYNC_KEY_PREFIX = 'test:market-replay:';
export const MAX_HISTORICAL_REPLAY_DAYS = 7;

export type HistoricalReplayRange = {
  startDate: string;
  throughDate: string;
  dates: string[];
};

export type HistoricalReplayWindow = {
  replayId: string;
  syncKey: string;
  startDate: string;
  throughDate: string;
  initialized: boolean;
};

export type StoredMarketSourceIdentity = {
  reportingDate: string;
  sourceRecordKey: string;
  observationKey: string;
  minimumPrice: number | null;
  maximumPrice: number | null;
  modalPrice: number | null;
  originalUnit: string | null;
};

export interface HistoricalReplayDatabase extends MarketSyncDatabase {
  claimHistoricalReplayLease(
    syncKey: string,
    leaseOwner: string,
    leaseSeconds: number,
    signal?: AbortSignal,
  ): Promise<number | null>;
  beginHistoricalReplayRun(input: {
    syncKey: string;
    leaseOwner: string;
    leaseGeneration: number;
    runId: string;
    requiredFromDate: string;
    requiredThroughDate: string;
  }, signal?: AbortSignal): Promise<boolean>;
  initializeHistoricalReplay(
    replayId: string,
    startDate: string,
    throughDate: string,
    signal?: AbortSignal,
  ): Promise<HistoricalReplayWindow>;
  getHistoricalReplayWindow(replayId: string, signal?: AbortSignal): Promise<HistoricalReplayWindow | undefined>;
  listStoredPriceIdentities(
    startDate: string,
    throughDate: string,
    resourceId: string,
    signal?: AbortSignal,
  ): Promise<StoredMarketSourceIdentity[]>;
}

export type MarketSyncCliArguments = {
  targetProject?: string;
  write: boolean;
  help: boolean;
  historicalReplay?: {
    replayId: string;
    startDate: string;
    throughDate: string;
  };
};

export type HistoricalReplayReconciliation = {
  replayId: string;
  syncKey: string;
  requestedStartDate: string;
  requestedThroughDate: string;
  comparedReportingDates: string[];
  previouslyStoredSourceIdentities: number;
  newlyObservedSourceIdentities: number;
  identitiesPresentInBothDatasets: number;
  newIdentitiesAbsentFromOriginalDatabase: number;
  previouslyStoredIdentitiesAbsentFromCurrentResponse: number;
  exactRepeatedObservations: number;
  distinctPriceVariantGroups: number;
  distinctPriceVariants: number;
  rejectedRecords: number;
  unresolvedReportingDates: Array<{ date: string; reason: string }>;
  observedIdentitiesOnUnresolvedDates: number;
  reconciliationNormalizationRejections: number;
};

export function historicalReplaySyncKey(replayId: string): string {
  const normalizedReplayId = replayId.toLowerCase();
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(normalizedReplayId)) {
    throw new Error('Replay identifier must be a UUID.');
  }
  return `${HISTORICAL_REPLAY_SYNC_KEY_PREFIX}${normalizedReplayId}`;
}

function isoDateEpoch(value: string): number {
  const match = value.match(/^(\d{4})-(\d{2})-(\d{2})$/);
  if (!match) throw new Error(`Invalid replay date: ${value}. Dates must use YYYY-MM-DD.`);
  const epoch = Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3]));
  if (new Date(epoch).toISOString().slice(0, 10) !== value) {
    throw new Error(`Invalid replay date: ${value}.`);
  }
  return epoch;
}

function indiaYesterday(now: Date): string {
  const values = Object.fromEntries(new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Kolkata',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(now).map((part) => [part.type, part.value]));
  const today = `${values.year}-${values.month}-${values.day}`;
  const epoch = isoDateEpoch(today) - 86_400_000;
  return new Date(epoch).toISOString().slice(0, 10);
}

export function validateHistoricalReplayRange(
  startDate: string,
  throughDate: string,
  now = new Date(),
): HistoricalReplayRange {
  const startEpoch = isoDateEpoch(startDate);
  const throughEpoch = isoDateEpoch(throughDate);
  if (startEpoch > throughEpoch) throw new Error('Replay start date must be on or before the through date.');
  const days = (throughEpoch - startEpoch) / 86_400_000 + 1;
  if (days > MAX_HISTORICAL_REPLAY_DAYS) {
    throw new Error(`Historical replay is limited to ${MAX_HISTORICAL_REPLAY_DAYS} inclusive reporting days.`);
  }
  if (throughDate > indiaYesterday(now)) {
    throw new Error('Historical replay through date must be no later than yesterday in Asia/Kolkata.');
  }
  return {
    startDate,
    throughDate,
    dates: Array.from({ length: days }, (_value, index) => addCalendarDays(startDate, index)),
  };
}

export function parseMarketSyncArguments(args: string[], now = new Date()): MarketSyncCliArguments {
  let targetProject: string | undefined;
  let write = false;
  let help = false;
  let historicalReplayMode = false;
  let replayId: string | undefined;
  let startDate: string | undefined;
  let throughDate: string | undefined;
  const seen = new Set<string>();

  for (let index = 0; index < args.length; index += 1) {
    const arg = args[index];
    if (arg === '--write') {
      write = true;
    } else if (arg === '--historical-replay') {
      if (historicalReplayMode) throw new Error('--historical-replay may only be specified once.');
      historicalReplayMode = true;
    } else if (['--target-project', '--replay-id', '--start-date', '--through-date'].includes(arg)) {
      if (seen.has(arg)) throw new Error(`${arg} may only be specified once.`);
      seen.add(arg);
      const value = args[index + 1];
      if (!value || value.startsWith('--')) throw new Error(`${arg} requires a value.`);
      index += 1;
      if (arg === '--target-project') targetProject = value;
      else if (arg === '--replay-id') replayId = value;
      else if (arg === '--start-date') startDate = value;
      else throughDate = value;
    } else if (arg === '--help' || arg === '-h') {
      help = true;
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  const hasReplayArguments = replayId !== undefined || startDate !== undefined || throughDate !== undefined;
  if (!historicalReplayMode && hasReplayArguments) {
    throw new Error('--replay-id, --start-date, and --through-date require --historical-replay.');
  }
  if (!historicalReplayMode) return { targetProject, write, help };
  if (!replayId || !startDate || !throughDate) {
    throw new Error('--historical-replay requires --replay-id, --start-date, and --through-date.');
  }
  historicalReplaySyncKey(replayId);
  validateHistoricalReplayRange(startDate, throughDate, now);
  return {
    targetProject,
    write,
    help,
    historicalReplay: { replayId: replayId.toLowerCase(), startDate, throughDate },
  };
}

function governmentDateToIso(value: string): string {
  const match = value.match(/^(\d{2})\/(\d{2})\/(\d{4})$/);
  if (!match) throw new Error('Government provider returned a reporting date with an invalid format.');
  return `${match[3]}-${match[2]}-${match[1]}`;
}

function sourceReconciliation(
  replayId: string,
  syncKey: string,
  range: HistoricalReplayRange,
  stored: StoredMarketSourceIdentity[],
  pages: Array<{ reportingDate: string; page: GovernmentPage }>,
  summary: MarketSyncSummary,
): HistoricalReplayReconciliation {
  const completeDates = new Set(summary.dateResults
    .filter((result) => result.status === 'completed' || result.status === 'empty')
    .map((result) => result.date)
    .filter((date) => pages.some((page) => page.reportingDate === date)));
  const completeStored = stored.filter((identity) => completeDates.has(identity.reportingDate));
  const storedByKey = new Map(completeStored.map((identity) => [identity.sourceRecordKey, identity]));
  const observedByKey = new Map<string, {
    observationKey: string;
    minimumPrice: number;
    maximumPrice: number;
    modalPrice: number;
    originalUnit: string | null;
  }>();
  const unresolvedObservedKeys = new Set<string>();
  let exactRepeatedObservations = 0;
  let reconciliationNormalizationRejections = 0;

  for (const { reportingDate, page } of pages) {
    const fingerprints = page.records.map(rawGovernmentRecordFingerprint);
    exactRepeatedObservations += fingerprints.length - new Set(fingerprints).size;
    const isComplete = completeDates.has(reportingDate);
    for (const rawRecord of page.records) {
      try {
        const normalized = normalizeGovernmentRecordForSync(rawRecord, reportingDate);
        if (isComplete) {
          observedByKey.set(normalized.sourceRecordKey, {
            observationKey: normalized.observationKey,
            minimumPrice: normalized.minimumPrice,
            maximumPrice: normalized.maximumPrice,
            modalPrice: normalized.modalPrice,
            originalUnit: normalized.originalUnit,
          });
        }
        else unresolvedObservedKeys.add(normalized.sourceRecordKey);
      } catch {
        reconciliationNormalizationRejections += 1;
      }
    }
  }

  const comparedVariants = new Map<string, Set<string>>();
  const priceVariantKey = (record: {
    minimumPrice: number | null;
    maximumPrice: number | null;
    modalPrice: number | null;
    originalUnit: string | null;
  }) => JSON.stringify([
    record.minimumPrice,
    record.maximumPrice,
    record.modalPrice,
    record.originalUnit,
  ]);
  for (const identity of completeStored) {
    const variants = comparedVariants.get(identity.observationKey) ?? new Set<string>();
    variants.add(priceVariantKey(identity));
    comparedVariants.set(identity.observationKey, variants);
  }
  for (const observed of observedByKey.values()) {
    const variants = comparedVariants.get(observed.observationKey) ?? new Set<string>();
    variants.add(priceVariantKey(observed));
    comparedVariants.set(observed.observationKey, variants);
  }
  const variantGroups = [...comparedVariants.values()].filter((variants) => variants.size > 1);
  const observedKeys = new Set(observedByKey.keys());
  const storedKeys = new Set(storedByKey.keys());
  const unresolvedReasons = new Map(summary.coverageUnresolvedDates.map((issue) => [issue.reportingDate, issue.reason]));
  const unresolvedReportingDates = range.dates
    .filter((date) => !completeDates.has(date))
    .map((date) => ({
      date,
      reason: unresolvedReasons.get(date)
        ?? (pages.some((page) => page.reportingDate === date) ? 'coverage_not_complete' : 'not_fetched_for_reconciliation'),
    }));

  return {
    replayId,
    syncKey,
    requestedStartDate: range.startDate,
    requestedThroughDate: range.throughDate,
    comparedReportingDates: [...completeDates].sort(),
    previouslyStoredSourceIdentities: stored.length,
    newlyObservedSourceIdentities: observedKeys.size,
    identitiesPresentInBothDatasets: [...observedKeys].filter((key) => storedKeys.has(key)).length,
    newIdentitiesAbsentFromOriginalDatabase: [...observedKeys].filter((key) => !storedKeys.has(key)).length,
    previouslyStoredIdentitiesAbsentFromCurrentResponse: [...storedKeys].filter((key) => !observedKeys.has(key)).length,
    exactRepeatedObservations,
    distinctPriceVariantGroups: variantGroups.length,
    distinctPriceVariants: variantGroups.reduce((sum, variants) => sum + variants.size, 0),
    rejectedRecords: summary.rejectedRecords,
    unresolvedReportingDates,
    observedIdentitiesOnUnresolvedDates: unresolvedObservedKeys.size,
    reconciliationNormalizationRejections,
  };
}

export async function runKarnatakaHistoricalReplay(
  database: HistoricalReplayDatabase,
  provider: MarketSyncProvider,
  options: {
    replayId: string;
    startDate: string;
    throughDate: string;
    write: boolean;
    resourceId: string;
    now?: () => Date;
    signal?: AbortSignal;
    log?: (event: Record<string, unknown>) => void;
    getShutdownSignal?: () => 'SIGINT' | 'SIGTERM' | null;
  },
) {
  const now = options.now ?? (() => new Date());
  const range = validateHistoricalReplayRange(options.startDate, options.throughDate, now());
  const syncKey = historicalReplaySyncKey(options.replayId);
  let replayWindow = options.write
    ? undefined
    : await database.getHistoricalReplayWindow(options.replayId, options.signal);
  const validateWindow = (window: HistoricalReplayWindow | undefined) => {
    if (window
      && (window.syncKey !== syncKey
        || window.startDate !== range.startDate
        || window.throughDate !== range.throughDate)) {
      throw new Error('Replay identifier is already bound to a different historical range; no cursor was changed.');
    }
  };
  validateWindow(replayWindow);

  const stored = await database.listStoredPriceIdentities(
    range.startDate,
    range.throughDate,
    options.resourceId,
    options.signal,
  );
  const pages: Array<{ reportingDate: string; page: GovernmentPage }> = [];
  const capturingProvider: MarketSyncProvider = {
    async getExactDatePage(reportingDate, offset, limit, signal) {
      const page = await provider.getExactDatePage(reportingDate, offset, limit, signal);
      pages.push({ reportingDate: governmentDateToIso(reportingDate), page });
      return page;
    },
  };
  const summary = await runKarnatakaMarketPilot(database, capturingProvider, {
    write: options.write,
    resourceId: options.resourceId,
    now,
    signal: options.signal,
    log: options.log,
    getShutdownSignal: options.getShutdownSignal,
    historicalReplay: {
      syncKey,
      startDate: range.startDate,
      throughDate: range.throughDate,
      ...(options.write ? {
        initialize: async (signal: AbortSignal) => {
          replayWindow = await database.initializeHistoricalReplay(
            options.replayId,
            range.startDate,
            range.throughDate,
            signal,
          );
          validateWindow(replayWindow);
        },
      } : {}),
    },
  });
  return {
    replay: {
      replayId: options.replayId.toLowerCase(),
      syncKey,
      initialized: replayWindow?.initialized ?? false,
    },
    summary,
    sourceReconciliation: sourceReconciliation(
      options.replayId.toLowerCase(),
      syncKey,
      range,
      stored,
      pages,
      summary,
    ),
  };
}
