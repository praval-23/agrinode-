import { createHash } from 'node:crypto';
import { env } from '../src/config/env';
import {
  buildGovernmentRequestUrl,
  sanitizeGovernmentDiagnosticText,
  type GovernmentRecord,
} from '../src/services/governmentMarketDataProvider';
import {
  analyzeMarketSourcePages,
  type MarketSourceDiagnosticPage,
} from '../src/services/marketSourceReconciliation';
import type { MarketQuery } from '../src/types/market';

const RESOURCE_ID = '35985678-0d79-46b4-9ed6-6f13308a1d24';
const PAGE_SIZE = 1000;
const MAX_REQUEST_ATTEMPTS = 16;
const MAX_RETRIES_PER_QUERY = 2;
const MAX_RETRY_WAIT_MS = 180_000;
const MAX_TOTAL_RETRY_WAIT_MS = 360_000;
const MAX_EXECUTION_MS = 12 * 60_000;
const REQUEST_SPACING_MS = 1_500;
const DATE = { iso: '2026-11-24', government: '24/11/2026' };
const KARNATAKA_DATES = [
  { iso: '2026-11-18', government: '18/11/2026' },
  DATE,
];
const STATE_CANDIDATES = ['Maharashtra', 'Uttar Pradesh', 'Tamil Nadu'];

type SortField = { field: string; direction: 'asc' | 'desc' };
type QuerySpec = {
  label: string;
  state: string;
  date: string;
  limit: number;
  offset: number;
  district?: string;
  commodity?: string;
  extraSorts?: SortField[];
};
type PageResult = {
  spec: QuerySpec;
  total: number;
  records: GovernmentRecord[];
  returnedRecordCount: number;
  rejectedRecordShapeCount: number;
  httpStatus: number;
  durationMs: number;
};
type AttemptResult = {
  number: number;
  label: string;
  state: string;
  date: string;
  limit: number;
  offset: number;
  sorts: SortField[];
  httpStatus: number | null;
  durationMs: number;
  returnedRecordCount: number | null;
  reportedTotal: number | null;
  retryAfterMs: number | null;
  outcome: string;
};

class DiagnosticRequestError extends Error {
  constructor(
    public readonly status: number | null,
    public readonly retryAfterMs: number | null,
    message: string,
  ) {
    super(message);
  }
}

function delay(milliseconds: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, milliseconds));
}

function retryAfterMilliseconds(value: string | null, now = Date.now()): number | null {
  if (!value) return null;
  const trimmed = value.trim();
  if (/^\d+(?:\.\d+)?$/.test(trimmed)) {
    const milliseconds = Number(trimmed) * 1000;
    return Number.isFinite(milliseconds) ? Math.max(0, Math.ceil(milliseconds)) : null;
  }
  const timestamp = Date.parse(trimmed);
  return Number.isFinite(timestamp) ? Math.max(0, timestamp - now) : null;
}

function keyForField(key: string): string {
  return key.toLowerCase().replace(/[^a-z0-9]/g, '');
}

function rawField(record: GovernmentRecord, ...aliases: string[]): unknown {
  const wanted = new Set(aliases.map(keyForField));
  const entry = Object.entries(record).find(([key]) => wanted.has(keyForField(key)));
  return entry?.[1];
}

function textField(record: GovernmentRecord, ...aliases: string[]): string | null {
  const value = rawField(record, ...aliases);
  return typeof value === 'string' || typeof value === 'number'
    ? String(value).trim() || null
    : null;
}

function canonicalText(value: string): string {
  return value.trim().toLocaleLowerCase('en-IN').replace(/\s+/g, ' ');
}

function buildUrl(spec: QuerySpec): URL {
  const query: MarketQuery = {
    state: spec.state,
    ...(spec.district ? { district: spec.district } : {}),
    ...(spec.commodity ? { commodity: spec.commodity } : {}),
  };
  const url = new URL(buildGovernmentRequestUrl(
    query,
    spec.district ? 'district' : 'state',
    spec.limit,
    spec.offset,
    true,
    spec.date,
  ));
  for (const sort of spec.extraSorts ?? []) {
    url.searchParams.append(`sort[${sort.field}]`, sort.direction);
  }
  return url;
}

function asGovernmentRecords(value: unknown[]): {
  records: GovernmentRecord[];
  rejectedRecordShapeCount: number;
} {
  const records = value.filter((item): item is GovernmentRecord =>
    Boolean(item) && typeof item === 'object' && !Array.isArray(item));
  return { records, rejectedRecordShapeCount: value.length - records.length };
}

async function main(): Promise<void> {
  const startedAt = Date.now();
  let requestAttempts = 0;
  let retryCount = 0;
  let totalRetryWaitMs = 0;
  let lastRequestAt = 0;
  const attempts: AttemptResult[] = [];
  const pages: PageResult[] = [];
  const phaseResults: Record<string, unknown> = {};
  let failure: string | null = null;

  const requestPage = async (spec: QuerySpec): Promise<PageResult> => {
    for (let retry = 0; ; retry += 1) {
      if (requestAttempts >= MAX_REQUEST_ATTEMPTS) {
        throw new DiagnosticRequestError(null, null, 'The 30-attempt diagnostic request budget was exhausted.');
      }
      const pacingWait = Math.max(0, REQUEST_SPACING_MS - (Date.now() - lastRequestAt));
      if (Date.now() - startedAt + pacingWait >= MAX_EXECUTION_MS) {
        throw new DiagnosticRequestError(null, null, 'Diagnostic execution-time budget reached before the next request.');
      }
      if (pacingWait > 0) await delay(pacingWait);

      requestAttempts += 1;
      lastRequestAt = Date.now();
      const attempt: AttemptResult = {
        number: requestAttempts,
        label: spec.label,
        state: spec.state,
        date: spec.date,
        limit: spec.limit,
        offset: spec.offset,
        sorts: [{ field: 'Arrival_Date', direction: 'desc' }, ...(spec.extraSorts ?? [])],
        httpStatus: null,
        durationMs: 0,
        returnedRecordCount: null,
        reportedTotal: null,
        retryAfterMs: null,
        outcome: 'started',
      };
      attempts.push(attempt);
      const requestStartedAt = Date.now();
      const controller = new AbortController();
      const timeout = setTimeout(() => controller.abort(), env.government.timeoutMs);
      let response: Response;
      let payload: unknown;
      let invalidJson = false;
      try {
        response = await fetch(buildUrl(spec), { signal: controller.signal });
        if (response.ok && response.status !== 429) {
          try {
            payload = await response.json();
          } catch {
            invalidJson = true;
          }
        }
      } catch {
        attempt.durationMs = Date.now() - requestStartedAt;
        attempt.outcome = controller.signal.aborted ? 'timeout' : 'network_error';
        const retryWaitMs = 2_000;
        if (retry >= MAX_RETRIES_PER_QUERY
          || retryWaitMs > MAX_TOTAL_RETRY_WAIT_MS - totalRetryWaitMs
          || Date.now() - startedAt + retryWaitMs >= MAX_EXECUTION_MS) {
          clearTimeout(timeout);
          throw new DiagnosticRequestError(null, null, `Request failed for ${spec.label}; retry budget is exhausted.`);
        }
        clearTimeout(timeout);
        retryCount += 1;
        totalRetryWaitMs += retryWaitMs;
        await delay(retryWaitMs);
        continue;
      } finally {
        clearTimeout(timeout);
      }

      attempt.httpStatus = response.status;
      attempt.durationMs = Date.now() - requestStartedAt;
      if (response.status === 429) {
        const waitMs = retryAfterMilliseconds(response.headers.get('retry-after')) ?? 30_000;
        attempt.retryAfterMs = waitMs;
        attempt.outcome = 'rate_limited';
        if (retry >= MAX_RETRIES_PER_QUERY
          || waitMs > MAX_RETRY_WAIT_MS
          || waitMs > MAX_TOTAL_RETRY_WAIT_MS - totalRetryWaitMs
          || Date.now() - startedAt + waitMs >= MAX_EXECUTION_MS) {
          throw new DiagnosticRequestError(429, waitMs, `Rate limited during ${spec.label}; Retry-After cannot fit within the remaining diagnostic budget.`);
        }
        retryCount += 1;
        totalRetryWaitMs += waitMs;
        await delay(waitMs);
        continue;
      }
      if (!response.ok) {
        attempt.outcome = `http_${response.status}`;
        throw new DiagnosticRequestError(response.status, null, `Government API returned HTTP ${response.status} for ${spec.label}.`);
      }

      if (invalidJson) {
        attempt.outcome = 'invalid_json';
        throw new DiagnosticRequestError(response.status, null, `Government API returned invalid JSON for ${spec.label}.`);
      }
      if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
        attempt.outcome = 'invalid_payload';
        throw new DiagnosticRequestError(response.status, null, `Government API returned an invalid payload for ${spec.label}.`);
      }
      const candidate = payload as { total?: unknown; records?: unknown };
      const total = typeof candidate.total === 'number' ? candidate.total : Number(candidate.total);
      if (!Number.isSafeInteger(total) || total < 0 || !Array.isArray(candidate.records)) {
        attempt.outcome = 'invalid_page_shape';
        throw new DiagnosticRequestError(response.status, null, `Government API returned an invalid page shape for ${spec.label}.`);
      }
      const { records, rejectedRecordShapeCount } = asGovernmentRecords(candidate.records);
      attempt.reportedTotal = total;
      attempt.returnedRecordCount = candidate.records.length;
      attempt.outcome = 'success';
      const result: PageResult = {
        spec,
        total,
        records,
        returnedRecordCount: candidate.records.length,
        rejectedRecordShapeCount,
        httpStatus: response.status,
        durationMs: attempt.durationMs,
      };
      pages.push(result);
      return result;
    }
  };

  const run = async () => {
    if (!env.government.apiKey) throw new Error('GOVERNMENT_API_KEY is not configured; no request was made.');
    if (env.government.resourceId !== RESOURCE_ID) {
      throw new Error('Configured government resource does not match the reviewed resource; no request was made.');
    }

    const singlePageScans: Record<string, unknown> = {};
    for (const [index, date] of KARNATAKA_DATES.entries()) {
      const first = await requestPage({
        label: `Karnataka ${date.iso} limit-1000 repeat-1`,
        state: 'Karnataka',
        date: date.government,
        limit: PAGE_SIZE,
        offset: 0,
      });
      const second = await requestPage({
        label: `Karnataka ${date.iso} limit-1000 repeat-2`,
        state: 'Karnataka',
        date: date.government,
        limit: PAGE_SIZE,
        offset: 0,
      });
      const analysisPages: MarketSourceDiagnosticPage[] = [first, second].map((page, scan) => ({
        scan: scan + 1,
        date: date.iso,
        offset: 0,
        total: page.total,
        returnedRecordCount: page.returnedRecordCount,
        rejectedRecordShapeCount: page.rejectedRecordShapeCount,
        records: page.records,
      }));
      const analysis = analyzeMarketSourcePages(analysisPages).dates[0];
      singlePageScans[date.iso] = {
        requestedLimit: PAGE_SIZE,
        responses: [first, second].map((page) => ({
          httpStatus: page.httpStatus,
          reportedTotal: page.total,
          returnedRecordCount: page.returnedRecordCount,
          rejectedRecordShapeCount: page.rejectedRecordShapeCount,
          limitHonored: page.returnedRecordCount <= PAGE_SIZE,
          completeSinglePage: page.total <= PAGE_SIZE
            && page.returnedRecordCount === page.total
            && page.rejectedRecordShapeCount === 0,
        })),
        analysis,
      };
      if (index === 0) phaseResults.karnatakaSampleRecords = first.records;
    }
    phaseResults.karnatakaSinglePageTests = singlePageScans;

    const candidateProbes: Array<{ state: string; total: number; status: number }> = [];
    let largeState: string | null = null;
    let largeStateProbeTotal: number | null = null;
    for (const state of STATE_CANDIDATES) {
      const probe = await requestPage({
        label: `${state} ${DATE.iso} size-probe`,
        state,
        date: DATE.government,
        limit: 1,
        offset: 0,
      });
      candidateProbes.push({ state, total: probe.total, status: probe.httpStatus });
      if (probe.total > PAGE_SIZE) {
        largeState = state;
        largeStateProbeTotal = probe.total;
        break;
      }
    }
    phaseResults.largeStateProbes = candidateProbes;

    let largeStatePage0: PageResult | null = null;
    if (largeState) {
      largeStatePage0 = await requestPage({
        label: `${largeState} ${DATE.iso} limit-1000 offset-0`,
        state: largeState,
        date: DATE.government,
        limit: PAGE_SIZE,
        offset: 0,
      });
      const largeStatePage1000 = await requestPage({
        label: `${largeState} ${DATE.iso} limit-1000 offset-1000`,
        state: largeState,
        date: DATE.government,
        limit: PAGE_SIZE,
        offset: PAGE_SIZE,
      });
      let oversizeLimitResult: Record<string, unknown>;
      try {
        const oversizePage = await requestPage({
          label: `${largeState} ${DATE.iso} limit-2000 offset-0`,
          state: largeState,
          date: DATE.government,
          limit: 2000,
          offset: 0,
        });
        oversizeLimitResult = {
          requestedLimit: 2000,
          httpStatus: oversizePage.httpStatus,
          reportedTotal: oversizePage.total,
          returnedRecordCount: oversizePage.returnedRecordCount,
          requestedLimitHonored: oversizePage.returnedRecordCount === Math.min(oversizePage.total, 2000),
        };
      } catch (error) {
        oversizeLimitResult = {
          requestedLimit: 2000,
          result: safeFailure(error),
        };
      }
      const largeStatePage0Repeat = await requestPage({
        label: `${largeState} ${DATE.iso} limit-1000 offset-0 repeat`,
        state: largeState,
        date: DATE.government,
        limit: PAGE_SIZE,
        offset: 0,
      });
      phaseResults.largeStateSample = {
        state: largeState,
        probeReportedTotal: largeStateProbeTotal,
        requestedLimit: PAGE_SIZE,
        pages: [largeStatePage0, largeStatePage1000, largeStatePage0Repeat].map((page) => ({
          offset: page.spec.offset,
          httpStatus: page.httpStatus,
          reportedTotal: page.total,
          returnedRecordCount: page.returnedRecordCount,
          rejectedRecordShapeCount: page.rejectedRecordShapeCount,
          limitHonored: page.returnedRecordCount <= PAGE_SIZE,
        })),
        requestedLimit2000Test: oversizeLimitResult,
        rawPayloadAnalysis: analyzeRawPages([
          largeStatePage0,
          largeStatePage1000,
          largeStatePage0Repeat,
        ]),
        sourceIdentityAnalysis: 'Not computed: the production V4 normalizer explicitly rejects non-Karnataka records.',
        coverageComplete: false,
      };

      const sortFieldPage = largeStatePage0.records;
      const distinctDistrict = [...new Set(sortFieldPage
        .map((record) => textField(record, 'District'))
        .filter((value): value is string => value !== null))];
      const distinctCommodity = [...new Set(sortFieldPage
        .map((record) => textField(record, 'Commodity'))
        .filter((value): value is string => value !== null))];
      try {
        const commoditySort = await requestPage({
          label: `${largeState} multi-sort Arrival_Date+Commodity`,
          state: largeState,
          date: DATE.government,
          limit: PAGE_SIZE,
          offset: 0,
          extraSorts: [{ field: 'Commodity', direction: 'asc' }],
        });
        const commoditySortRepeat = await requestPage({
          label: `${largeState} multi-sort Arrival_Date+Commodity repeat`,
          state: largeState,
          date: DATE.government,
          limit: PAGE_SIZE,
          offset: 0,
          extraSorts: [{ field: 'Commodity', direction: 'asc' }],
        });
        const commoditySortDescending = await requestPage({
          label: `${largeState} multi-sort Arrival_Date+Commodity-desc`,
          state: largeState,
          date: DATE.government,
          limit: PAGE_SIZE,
          offset: 0,
          extraSorts: [{ field: 'Commodity', direction: 'desc' }],
        });
        phaseResults.sortingTests = {
          multiFieldSyntax: {
            fieldsRequested: ['Arrival_Date desc', 'Commodity asc'],
            responses: [commoditySort, commoditySortRepeat, commoditySortDescending].map((page) => ({
              httpStatus: page.httpStatus,
              total: page.total,
              returnedRecordCount: page.returnedRecordCount,
            })),
            commodityValuesMonotonicAscending: [commoditySort, commoditySortRepeat]
              .map((page) => isMonotonic(page.records.map((record) => textField(record, 'Commodity')))),
            commodityValuesMonotonicDescending: isMonotonic(
              commoditySortDescending.records.map((record) => textField(record, 'Commodity')).reverse(),
            ),
            ascAndDescOrderedPayloadsDiffer: !compareRawPages(
              commoditySort,
              commoditySortDescending,
            ).orderedPayloadsMatch,
            repeatedPageMembership: compareRawPages(commoditySort, commoditySortRepeat),
          },
          sampledDistinctDistrictCount: distinctDistrict.length,
          sampledDistinctCommodityCount: distinctCommodity.length,
        };
      } catch (error) {
        phaseResults.sortingTests = {
          multiFieldSyntax: { result: safeFailure(error) },
          sampledDistinctDistrictCount: distinctDistrict.length,
          sampledDistinctCommodityCount: distinctCommodity.length,
        };
      }

      const idField = findUniqueIdentifierField(sortFieldPage);
      if (idField) {
        try {
          const first = await requestPage({
            label: `${largeState} candidate-id-sort ${idField}`,
            state: largeState,
            date: DATE.government,
            limit: PAGE_SIZE,
            offset: 0,
            extraSorts: [{ field: idField, direction: 'asc' }],
          });
          const second = await requestPage({
            label: `${largeState} candidate-id-sort ${idField} repeat`,
            state: largeState,
            date: DATE.government,
            limit: PAGE_SIZE,
            offset: 0,
            extraSorts: [{ field: idField, direction: 'asc' }],
          });
          phaseResults.stableIdentifierSort = {
            candidateField: idField,
            fieldValuesUniqueInBaselinePage: true,
            httpStatuses: [first.httpStatus, second.httpStatus],
            valuesMonotonicAscending: [first, second].map((page) =>
              isMonotonic(page.records.map((record) => textField(record, idField)))),
            repeatedPageMembership: compareRawPages(first, second),
          };
        } catch (error) {
          phaseResults.stableIdentifierSort = {
            candidateField: idField,
            result: safeFailure(error),
          };
        }
      } else {
        phaseResults.stableIdentifierSort = {
          result: 'No field that resembles a record identifier was unique and populated across the sampled first page.',
        };
      }
    } else {
      phaseResults.largeStateSample = {
        result: 'No candidate state exceeded 1,000 records for the sampled date.',
        probes: candidateProbes,
      };
      phaseResults.sortingTests = {
        result: 'Skipped because no >1,000-record state/date sample was found.',
      };
    }

    const karnatakaFirstPage = phaseResults.karnatakaSampleRecords as GovernmentRecord[] | undefined;
    if (karnatakaFirstPage?.length) {
      const district = karnatakaFirstPage
        .map((record) => textField(record, 'District'))
        .find((value): value is string => value !== null);
      const commodity = karnatakaFirstPage
        .map((record) => textField(record, 'Commodity'))
        .find((value): value is string => value !== null);
      const partitions: Record<string, unknown> = {};
      if (district) {
        const page = await requestPage({
          label: `Karnataka ${KARNATAKA_DATES[0].iso} district-filter`,
          state: 'Karnataka',
          date: KARNATAKA_DATES[0].government,
          district,
          limit: PAGE_SIZE,
          offset: 0,
        });
        const mismatches = page.records.filter((record) =>
          canonicalText(textField(record, 'District') ?? '') !== canonicalText(district)).length;
        partitions.district = {
          exactFilterValue: district,
          httpStatus: page.httpStatus,
          reportedTotal: page.total,
          returnedRecordCount: page.returnedRecordCount,
          partitionValueMismatches: mismatches,
          completeSinglePage: page.total <= PAGE_SIZE
            && page.returnedRecordCount === page.total
            && page.rejectedRecordShapeCount === 0,
        };
      } else {
        partitions.district = { result: 'No district value was present in the sampled Karnataka page.' };
      }
      if (commodity) {
        const page = await requestPage({
          label: `Karnataka ${KARNATAKA_DATES[0].iso} commodity-filter`,
          state: 'Karnataka',
          date: KARNATAKA_DATES[0].government,
          commodity,
          limit: PAGE_SIZE,
          offset: 0,
        });
        const mismatches = page.records.filter((record) =>
          canonicalText(textField(record, 'Commodity') ?? '') !== canonicalText(commodity)).length;
        partitions.commodity = {
          exactFilterValue: commodity,
          httpStatus: page.httpStatus,
          reportedTotal: page.total,
          returnedRecordCount: page.returnedRecordCount,
          partitionValueMismatches: mismatches,
          completeSinglePage: page.total <= PAGE_SIZE
            && page.returnedRecordCount === page.total
            && page.rejectedRecordShapeCount === 0,
        };
      } else {
        partitions.commodity = { result: 'No commodity value was present in the sampled Karnataka page.' };
      }
      phaseResults.partitionFilterTests = partitions;
    }
  };

  try {
    await run();
  } catch (error) {
    failure = safeFailure(error);
  } finally {
    delete phaseResults.karnatakaSampleRecords;
    console.log(JSON.stringify({
      status: failure ? 'partial_or_failed' : 'completed',
      failure,
      resourceId: env.government.resourceId,
      maxRequestAttempts: MAX_REQUEST_ATTEMPTS,
      requestAttempts,
      retryCount,
      totalRetryWaitMs,
      executionDurationMs: Date.now() - startedAt,
      maxExecutionMs: MAX_EXECUTION_MS,
      requestAttemptsLog: attempts,
      databaseConnected: false,
      databaseWritesAttempted: false,
      phaseResults,
    }, null, 2));
  }
}

function isMonotonic(values: Array<string | null>): boolean | null {
  const present = values.filter((value): value is string => value !== null);
  if (present.length !== values.length || present.length < 2) return null;
  return present.every((value, index) => index === 0
    || present[index - 1].localeCompare(value, 'en-IN', { numeric: true }) <= 0);
}

function stableRawValue(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(stableRawValue);
  if (value !== null && typeof value === 'object') {
    return Object.entries(value as Record<string, unknown>)
      .sort(([left], [right]) => left.localeCompare(right))
      .map(([key, nestedValue]) => [key, stableRawValue(nestedValue)]);
  }
  return value;
}

function rawPayloadFingerprint(record: GovernmentRecord): string {
  return createHash('sha256').update(JSON.stringify(stableRawValue(record))).digest('hex');
}

function compareRawPages(first: PageResult, second: PageResult) {
  const firstFingerprints = first.records.map(rawPayloadFingerprint);
  const secondFingerprints = second.records.map(rawPayloadFingerprint);
  const firstUnique = new Set(firstFingerprints);
  const secondUnique = new Set(secondFingerprints);
  const sharedUnique = [...firstUnique].filter((fingerprint) => secondUnique.has(fingerprint)).length;
  return {
    reportedTotalMatches: first.total === second.total,
    firstRawRecordCount: first.returnedRecordCount,
    secondRawRecordCount: second.returnedRecordCount,
    firstUniqueRawPayloadCount: firstUnique.size,
    secondUniqueRawPayloadCount: secondUnique.size,
    intraPageExactDuplicateOccurrences: firstFingerprints.length - firstUnique.size
      + secondFingerprints.length - secondUnique.size,
    pageMembershipMatches: firstUnique.size === secondUnique.size && sharedUnique === firstUnique.size,
    orderedPayloadsMatch: firstFingerprints.length === secondFingerprints.length
      && firstFingerprints.every((fingerprint, index) => fingerprint === secondFingerprints[index]),
    sharedUniqueRawPayloadCount: sharedUnique,
    firstOnlyUniqueRawPayloadCount: firstUnique.size - sharedUnique,
    secondOnlyUniqueRawPayloadCount: secondUnique.size - sharedUnique,
  };
}

function analyzeRawPages(input: PageResult[]) {
  const totalValues = [...new Set(input.map((page) => page.total))];
  const firstPage = input.find((page) => page.spec.offset === 0);
  const repeatedFirstPage = [...input].reverse().find((page) => page.spec.offset === 0);
  const secondPage = input.find((page) => page.spec.offset === PAGE_SIZE);
  const firstScanPages = [firstPage, secondPage]
    .filter((page): page is PageResult => page !== undefined);
  const firstScanFingerprints = firstScanPages.flatMap((page) => page.records.map(rawPayloadFingerprint));
  const firstScanUnique = new Set(firstScanFingerprints);
  const firstPageFingerprints = firstPage?.records.map(rawPayloadFingerprint) ?? [];
  const secondPageFingerprints = secondPage?.records.map(rawPayloadFingerprint) ?? [];
  const firstPageUnique = new Set(firstPageFingerprints);
  const secondPageUnique = new Set(secondPageFingerprints);
  const sharedAcrossOffsetPages = [...firstPageUnique]
    .filter((fingerprint) => secondPageUnique.has(fingerprint)).length;
  const withinPageDuplicates = firstPageFingerprints.length - firstPageUnique.size
    + secondPageFingerprints.length - secondPageUnique.size;
  return {
    sourceTotalsStable: totalValues.length === 1,
    reportedTotals: totalValues,
    firstScanRawRecordCount: firstScanPages
      .reduce((count, page) => count + page.returnedRecordCount, 0),
    firstScanUniqueRawPayloadCount: firstScanUnique.size,
    exactRawDuplicateOccurrencesWithinFirstScan: firstScanFingerprints.length - firstScanUnique.size,
    exactRawDuplicateOccurrencesWithinPages: firstScanPages.reduce((count, page) =>
      count + page.records.length - new Set(page.records.map(rawPayloadFingerprint)).size, 0),
    distinctRawPayloadsRepeatedAcrossOffsetPages: sharedAcrossOffsetPages,
    duplicateOccurrencesAcrossOffsetPages: firstPageFingerprints.length + secondPageFingerprints.length
      - new Set([...firstPageUnique, ...secondPageUnique]).size
      - withinPageDuplicates,
    pageSizes: input.map((page) => ({
      offset: page.spec.offset,
      rawRecordCount: page.returnedRecordCount,
      uniqueRawPayloadCount: new Set(page.records.map(rawPayloadFingerprint)).size,
    })),
    repeatedOffsetZeroMembership: firstPage && repeatedFirstPage && firstPage !== repeatedFirstPage
      ? compareRawPages(firstPage, repeatedFirstPage)
      : null,
    offsetZeroToOffset1000Overlap: firstPage && secondPage
      ? compareRawPages(firstPage, secondPage)
      : null,
  };
}

function findUniqueIdentifierField(records: GovernmentRecord[]): string | null {
  if (records.length === 0) return null;
  const candidates = Object.keys(records[0]).filter((key) =>
    ['recordid', 'id'].includes(keyForField(key)));
  for (const candidate of candidates) {
    const values = records.map((record) => textField(record, candidate));
    if (values.every((value): value is string => value !== null)
      && new Set(values).size === values.length) return candidate;
  }
  return null;
}

function safeFailure(error: unknown): string {
  if (error instanceof DiagnosticRequestError) {
    return sanitizeGovernmentDiagnosticText(`HTTP ${error.status ?? 'unavailable'}: ${error.message}`);
  }
  return sanitizeGovernmentDiagnosticText(
    error instanceof Error ? error.message : 'Diagnostic failed.',
  );
}

void main();
