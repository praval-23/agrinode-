import { env } from '../src/config/env';
import {
  GovernmentMarketDataError,
  GovernmentMarketDataProvider,
  sanitizeGovernmentDiagnosticText,
} from '../src/services/governmentMarketDataProvider';
import {
  analyzeMarketSourcePages,
  type MarketSourceDiagnosticPage,
} from '../src/services/marketSourceReconciliation';

const RESOURCE_ID = '35985678-0d79-46b4-9ed6-6f13308a1d24';
const PAGE_SIZE = 500;
const MAX_PAGES_PER_DATE = 4;
const MAX_REQUESTS = 24;
const MAX_RETRIES_PER_PAGE = 2;
const MAX_RETRY_WAIT_MS = 180_000;
const MAX_EXECUTION_MS = 8 * 60_000;
const MIN_REQUEST_SPACING_MS = 1_500;
const DATES = [
  { iso: '2026-11-18', government: '18/11/2026', expectedStoredUniqueCount: 668 },
  { iso: '2026-11-24', government: '24/11/2026', expectedStoredUniqueCount: 556 },
];

type ScanResult = {
  scan: number;
  date: string;
  status: 'complete' | 'partial';
  pageCount: number;
  sourceTotal: number | null;
  sourceTotalStable: boolean;
  errors: string[];
};

function delay(milliseconds: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, milliseconds));
}

function isRetryable(error: unknown): error is GovernmentMarketDataError {
  return error instanceof GovernmentMarketDataError
    && ['rate_limit', 'timeout', 'request'].includes(error.kind);
}

async function main(): Promise<void> {
  if (!env.government.apiKey) {
    throw new Error('GOVERNMENT_API_KEY is not configured; no request was made.');
  }
  if (env.government.resourceId !== RESOURCE_ID) {
    throw new Error('Configured government resource does not match the verified V4 resource; no request was made.');
  }

  const provider = new GovernmentMarketDataProvider();
  const startedAt = Date.now();
  let requestCount = 0;
  let retryCount = 0;
  let retryWaitMs = 0;
  let lastRequestAt = 0;
  const pages: MarketSourceDiagnosticPage[] = [];
  const scans: ScanResult[] = [];

  const getPage = async (date: string, offset: number) => {
    for (let attempt = 0; attempt <= MAX_RETRIES_PER_PAGE; attempt += 1) {
      if (requestCount >= MAX_REQUESTS) {
        throw new Error(`Diagnostic request budget of ${MAX_REQUESTS} was exhausted.`);
      }
      const pacingWait = Math.max(0, MIN_REQUEST_SPACING_MS - (Date.now() - lastRequestAt));
      if (Date.now() - startedAt + pacingWait >= MAX_EXECUTION_MS) {
        throw new Error('Diagnostic execution-time budget was reached before the next request.');
      }
      if (pacingWait > 0) await delay(pacingWait);

      requestCount += 1;
      lastRequestAt = Date.now();
      try {
        return await provider.getExactDatePage(date, offset, PAGE_SIZE);
      } catch (error) {
        if (!isRetryable(error) || attempt >= MAX_RETRIES_PER_PAGE) throw error;
        const waitMs = error.retryAfterMs ?? 2_000;
        const executionRemaining = MAX_EXECUTION_MS - (Date.now() - startedAt);
        if (waitMs > MAX_RETRY_WAIT_MS - retryWaitMs || waitMs >= executionRemaining) {
          throw new Error('Upstream Retry-After exceeds the diagnostic retry or execution-time budget.');
        }
        retryCount += 1;
        retryWaitMs += waitMs;
        await delay(waitMs);
      }
    }
    throw new Error('Diagnostic request retry loop ended unexpectedly.');
  };

  for (let scan = 1; scan <= 2; scan += 1) {
    for (const requested of DATES) {
      const scanPages: MarketSourceDiagnosticPage[] = [];
      const errors: string[] = [];
      let sourceTotal: number | null = null;
      let sourceTotalStable = true;

      for (let pageIndex = 0; pageIndex < MAX_PAGES_PER_DATE; pageIndex += 1) {
        const offset = pageIndex * PAGE_SIZE;
        if (sourceTotal !== null && offset >= sourceTotal) break;
        try {
          const page = await getPage(requested.government, offset);
          if (sourceTotal === null) sourceTotal = page.total;
          else if (page.total !== sourceTotal) {
            sourceTotalStable = false;
            errors.push(`Upstream total changed from ${sourceTotal} to ${page.total} at offset ${offset}.`);
          }
          const diagnosticPage: MarketSourceDiagnosticPage = {
            scan,
            date: requested.iso,
            offset,
            total: page.total,
            returnedRecordCount: page.returnedRecordCount,
            rejectedRecordShapeCount: page.rejectedRecordShapeCount,
            records: page.records,
          };
          scanPages.push(diagnosticPage);
          pages.push(diagnosticPage);

          if (page.returnedRecordCount > PAGE_SIZE
            || page.returnedRecordCount !== page.records.length + page.rejectedRecordShapeCount
            || offset + page.returnedRecordCount > page.total
            || (page.returnedRecordCount === 0 && offset < page.total)) {
            errors.push(`Page at offset ${offset} was inconsistent with its returned count or total.`);
            break;
          }
          if (!sourceTotalStable) break;
          if (offset + page.returnedRecordCount >= page.total) break;
          if (pageIndex === MAX_PAGES_PER_DATE - 1) {
            errors.push(`Date exceeded the ${MAX_PAGES_PER_DATE}-page diagnostic bound.`);
          }
        } catch (error) {
          errors.push(sanitizeGovernmentDiagnosticText(
            error instanceof Error ? error.message : String(error),
          ));
          break;
        }
      }

      const complete = sourceTotal !== null
        && sourceTotalStable
        && errors.length === 0
        && scanPages.length > 0
        && scanPages[scanPages.length - 1].offset
          + scanPages[scanPages.length - 1].returnedRecordCount >= sourceTotal;
      scans.push({
        scan,
        date: requested.iso,
        status: complete ? 'complete' : 'partial',
        pageCount: scanPages.length,
        sourceTotal,
        sourceTotalStable,
        errors,
      });
    }
  }

  const analysis = analyzeMarketSourcePages(
    pages,
    Object.fromEntries(DATES.map((date) => [date.iso, date.expectedStoredUniqueCount])),
  );
  const incompleteScans = scans.filter((scan) => scan.status !== 'complete').length;
  console.log(JSON.stringify({
    status: incompleteScans === 0 ? 'complete' : 'partial',
    resourceId: env.government.resourceId,
    requestedState: 'Karnataka',
    pageSize: PAGE_SIZE,
    sort: 'Arrival_Date desc (no secondary sort)',
    requestedDates: DATES.map(({ iso, government, expectedStoredUniqueCount }) => ({
      iso,
      exactApiFilter: government,
      expectedPreviouslyStoredUniqueCount: expectedStoredUniqueCount,
    })),
    scanRuns: scans,
    requestCount,
    retryCount,
    retryWaitMs,
    executionDurationMs: Date.now() - startedAt,
    maxRequests: MAX_REQUESTS,
    maxPagesPerDatePerScan: MAX_PAGES_PER_DATE,
    maxExecutionMs: MAX_EXECUTION_MS,
    databaseConnected: false,
    databaseWritesAttempted: false,
    analysis,
  }, null, 2));
  if (incompleteScans > 0) process.exitCode = 1;
}

void main().catch((error: unknown) => {
  console.error(JSON.stringify({
    status: 'failed',
    failureMessage: sanitizeGovernmentDiagnosticText(
      error instanceof Error ? error.message : String(error),
    ),
    databaseConnected: false,
    databaseWritesAttempted: false,
  }, null, 2));
  process.exitCode = 1;
});
