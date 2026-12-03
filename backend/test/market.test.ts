import assert from 'node:assert/strict';
import { afterEach, test } from 'node:test';
import { env } from '../src/config/env';
import {
  clearGovernmentMarketCache,
  GovernmentMarketDataError,
  GovernmentMarketDataProvider,
  buildGovernmentRequestUrl,
} from '../src/services/governmentMarketDataProvider';
import { parseArrivalDate } from '../src/services/marketDiversification';

const originalFetch = globalThis.fetch;
const originalApiKey = env.government.apiKey;
const originalPriceUnit = env.government.priceUnit;
const originalLimit = env.government.limit;
const originalDiscoveryPageSize = env.government.discoveryPageSize;
const provider = new GovernmentMarketDataProvider();

afterEach(() => {
  globalThis.fetch = originalFetch;
  env.government.apiKey = originalApiKey;
  env.government.priceUnit = originalPriceUnit;
  env.government.limit = originalLimit;
  env.government.discoveryPageSize = originalDiscoveryPageSize;
  clearGovernmentMarketCache();
});

function governmentRecord(overrides: Record<string, unknown> = {}) {
  return {
    State: 'Karnataka',
    District: 'Bangalore',
    Market: 'Bangalore APMC',
    Commodity: 'Tomato',
    Variety: 'Local',
    Grade: 'Local',
    Arrival_Date: '21/11/2026',
    Min_Price: '1000',
    Max_Price: 1500,
    Modal_Price: '1250',
    ...overrides,
  };
}

function response(records: unknown[], total = records.length, status = 200) {
  return new Response(JSON.stringify({ total, records }), { status, headers: { 'content-type': 'application/json' } });
}

function useApiKey() {
  env.government.apiKey = 'test-api-key';
}

test('builds encoded resource requests with capitalized filters and optional fields', () => {
  useApiKey();
  const url = new URL(buildGovernmentRequestUrl({
    state: 'Karnataka',
    district: 'Bengaluru Urban',
    commodity: 'Tomato & cherry',
    market: 'Bangalore APMC',
  }, 'district', 5, 25));
  assert.equal(url.pathname, `/resource/${env.government.resourceId}`);
  assert.equal(url.searchParams.get('filters[State]'), 'Karnataka');
  assert.equal(url.searchParams.get('filters[District]'), 'Bangalore');
  assert.equal(url.searchParams.get('filters[Commodity]'), 'Tomato & cherry');
  assert.equal(url.searchParams.get('filters[Market]'), 'Bangalore APMC');
  assert.equal(url.searchParams.get('limit'), '5');
  assert.equal(url.searchParams.get('offset'), '25');
  assert.equal(url.searchParams.get('format'), 'json');
  assert.equal(url.searchParams.get('api-key'), 'test-api-key');

  const stateUrl = new URL(buildGovernmentRequestUrl({ state: 'Karnataka' }, 'state'));
  assert.equal(stateUrl.searchParams.get('filters[District]'), null);
  assert.equal(stateUrl.searchParams.get('filters[Commodity]'), null);
  assert.throws(
    () => buildGovernmentRequestUrl({ state: 'Karnataka' }, 'state', 5, 10_000_001),
    /result window/,
  );
});

test('uses exact pilot date filters, supports 1000-row pages, and conservatively paces requests', async () => {
  useApiKey();
  const requestedUrls: string[] = [];
  globalThis.fetch = async (input) => {
    requestedUrls.push(String(input));
    return response([], 0);
  };

  const startedAt = Date.now();
  await provider.getExactDatePage('21/11/2026', 0, 1_000);
  await provider.getExactDatePage('22/11/2026', 0, 1_000);

  assert.ok(Date.now() - startedAt >= 900);
  assert.equal(requestedUrls.length, 2);
  for (const requestedUrl of requestedUrls) {
    const url = new URL(requestedUrl);
    assert.equal(url.searchParams.get('filters[State]'), 'Karnataka');
    assert.ok(['21/11/2026', '22/11/2026'].includes(url.searchParams.get('filters[Arrival_Date]') ?? ''));
    assert.equal(url.searchParams.get('sort[Arrival_Date]'), 'desc');
    assert.equal(url.searchParams.get('limit'), '1000');
    assert.equal(url.searchParams.get('offset'), '0');
  }
  await assert.rejects(provider.getExactDatePage('21/11/2026', 0, 1_001), /limit/i);
});

test('rejects missing and malformed government source totals', async () => {
  useApiKey();
  for (const payload of [
    { records: [] },
    { total: 'not-a-number', records: [] },
  ]) {
    clearGovernmentMarketCache();
    globalThis.fetch = async () => new Response(JSON.stringify(payload), {
      status: 200,
      headers: { 'content-type': 'application/json' },
    });
    await assert.rejects(
      provider.getExactDatePage('21/11/2026', 0, 1_000),
      (error: unknown) => error instanceof GovernmentMarketDataError
        && error.kind === 'invalid_response'
        && /invalid total/i.test(error.message),
    );
  }
});

test('parses numeric and HTTP-date Retry-After headers without an arbitrary cap', async () => {
  useApiKey();
  globalThis.fetch = async () => new Response('', {
    status: 429,
    headers: { 'retry-after': '120' },
  });
  await assert.rejects(
    provider.getExactDatePage('21/11/2026', 0, 500),
    (error: unknown) => error instanceof GovernmentMarketDataError
      && error.kind === 'rate_limit'
      && error.retryAfterMs === 120_000,
  );

  clearGovernmentMarketCache();
  const retryAt = new Date(Date.now() + 5_000).toUTCString();
  globalThis.fetch = async () => new Response('', {
    status: 429,
    headers: { 'retry-after': retryAt },
  });
  await assert.rejects(
    provider.getExactDatePage('21/11/2026', 0, 500),
    (error: unknown) => error instanceof GovernmentMarketDataError
      && error.kind === 'rate_limit'
      && error.retryAfterMs !== null
      && error.retryAfterMs > 0
      && error.retryAfterMs <= 5_000,
  );
});

test('fetches a recent-first page and sorts and deduplicates by reporting date', async () => {
  useApiKey();
  env.government.limit = 5;
  env.government.priceUnit = 'quintal';
  const requestedUrls: string[] = [];
  globalThis.fetch = async (input) => {
    requestedUrls.push(String(input));
    return response([
      governmentRecord({ Arrival_Date: '20/11/2026', Modal_Price: 1400 }),
      governmentRecord({ Arrival_Date: '21/11/2026', Modal_Price: '1250' }),
      governmentRecord({ Arrival_Date: '21/11/2026', Modal_Price: '1250' }),
      governmentRecord({ Arrival_Date: '07/11/2026', Modal_Price: 1340 }),
    ], 500);
  };

  const records = await provider.getPrices({ state: 'Karnataka', commodity: 'Tomato' }, { scope: 'state' });
  assert.equal(requestedUrls.length, 1);
  assert.equal(new URL(requestedUrls[0]).searchParams.get('limit'), '5');
  assert.equal(new URL(requestedUrls[0]).searchParams.get('offset'), '0');
  assert.equal(new URL(requestedUrls[0]).searchParams.get('sort[Arrival_Date]'), 'desc');
  assert.deepEqual(records.map((record) => record.date), ['21/11/2026', '20/11/2026', '07/11/2026']);
  assert.equal(records[0].normalizedPricePerKg, 12.5);
  assert.equal(records[0].minPricePerKg, 10);
  assert.equal(records[0].maxPricePerKg, 15);
  assert.equal(records[0].source, 'Agmarknet');
  assert.equal(records[0].sourceUnit, 'quintal');
});

test('preserves same-dimension price variants with stable record fingerprints', async () => {
  useApiKey();
  globalThis.fetch = async () => response([
    governmentRecord(),
    governmentRecord(),
    governmentRecord({ Modal_Price: '1300' }),
  ], 3);

  const records = await provider.getPrices({ state: 'Karnataka' }, { scope: 'state' });

  assert.equal(records.length, 2);
  assert.notEqual(records[0].id, records[1].id);
  assert.equal(records[0].observationKey, records[1].observationKey);
  assert.deepEqual(records.map((record) => record.modalPrice).sort((left, right) => left - right), [1250, 1300]);
});

test('retrieves recent prices without offsetting to an assumed chronological tail', async () => {
  useApiKey();
  let requestedUrl = '';
  globalThis.fetch = async (input) => {
    requestedUrl = String(input);
    return response([governmentRecord({ Arrival_Date: '24/11/2026' })], 700);
  };

  const [record] = await provider.getPrices({ state: 'Karnataka', commodity: 'Tomato' }, { scope: 'state' });
  const url = new URL(requestedUrl);
  assert.equal(url.searchParams.get('offset'), '0');
  assert.equal(url.searchParams.get('sort[Arrival_Date]'), 'desc');
  assert.equal(record.date, '24/11/2026');
});

test('does not convert prices to per-kilogram until the source unit is configured or returned', async () => {
  useApiKey();
  env.government.priceUnit = undefined;
  globalThis.fetch = async () => response([governmentRecord()], 1);
  const record = (await provider.getPrices({ state: 'Karnataka' }, { scope: 'state' }))[0];
  assert.equal(record.sourcePrice, 1250);
  assert.equal(record.sourceUnit, null);
  assert.equal(record.normalizedPricePerKg, null);
  assert.equal(record.minPricePerKg, null);

  clearGovernmentMarketCache();
  globalThis.fetch = async () => response([governmentRecord({ Unit: 'kg' })], 1);
  const explicitlyUnitTagged = (await provider.getPrices({ state: 'Tamil Nadu' }, { scope: 'state' }))[0];
  assert.equal(explicitlyUnitTagged.sourceUnit, 'kg');
  assert.equal(explicitlyUnitTagged.normalizedPricePerKg, 1250);
});

test('parses valid DD/MM/YYYY dates and rejects impossible dates', () => {
  assert.equal(parseArrivalDate('21/11/2026'), Date.UTC(2026, 10, 21));
  assert.equal(parseArrivalDate('2026-11-21'), Date.UTC(2026, 10, 21));
  assert.equal(parseArrivalDate('31/02/2026'), null);
  assert.equal(parseArrivalDate('not-a-date'), null);
});

test('marks older valid observations as historical', async () => {
  useApiKey();
  globalThis.fetch = async () => response([governmentRecord({ Arrival_Date: '01/09/2026' })], 1);
  const [record] = await provider.getPrices({ state: 'Rajasthan' }, { scope: 'state' });
  assert.equal(record.freshness, 'historical');
});

test('returns an empty result for a valid empty dataset', async () => {
  useApiKey();
  let callCount = 0;
  globalThis.fetch = async () => {
    callCount += 1;
    return response([], 0);
  };
  assert.deepEqual(await provider.getPrices({ state: 'Karnataka' }, { scope: 'state' }), []);
  assert.equal(callCount, 1);
});

test('rejects malformed JSON, malformed response shapes, and invalid prices', async () => {
  useApiKey();
  globalThis.fetch = async () => new Response('not json', { status: 200 });
  await assert.rejects(() => provider.getPrices({ state: 'Karnataka' }, { scope: 'state' }),
    (error: unknown) => error instanceof GovernmentMarketDataError && error.kind === 'invalid_response');

  clearGovernmentMarketCache();
  globalThis.fetch = async () => new Response('{"total":1,"records":{}}', { status: 200 });
  await assert.rejects(() => provider.getPrices({ state: 'Kerala' }, { scope: 'state' }),
    (error: unknown) => error instanceof GovernmentMarketDataError && error.kind === 'invalid_response');

  clearGovernmentMarketCache();
  globalThis.fetch = async () => response([governmentRecord({ Modal_Price: '-1' })]);
  await assert.rejects(() => provider.getPrices({ state: 'Gujarat' }, { scope: 'state' }),
    (error: unknown) => error instanceof GovernmentMarketDataError && error.kind === 'invalid_response');
});

test('classifies timeout, HTTP, and connection failures without exposing request credentials', async () => {
  useApiKey();
  globalThis.fetch = async () => { throw Object.assign(new Error('aborted'), { name: 'AbortError' }); };
  await assert.rejects(() => provider.getPrices({ state: 'Karnataka' }, { scope: 'state' }),
    (error: unknown) => error instanceof GovernmentMarketDataError && error.kind === 'timeout');

  clearGovernmentMarketCache();
  globalThis.fetch = async () => new Response('forbidden', { status: 403 });
  await assert.rejects(() => provider.getPrices({ state: 'Tamil Nadu' }, { scope: 'state' }),
    (error: unknown) => error instanceof GovernmentMarketDataError && error.kind === 'authentication');

  clearGovernmentMarketCache();
  globalThis.fetch = async () => { throw new Error('connection failed: https://example.invalid/?api-key=test-api-key'); };
  await assert.rejects(() => provider.getPrices({ state: 'Kerala' }, { scope: 'state' }),
    (error: unknown) => error instanceof GovernmentMarketDataError && error.kind === 'request' && !error.message.includes('test-api-key'));
});

test('logs sanitized upstream diagnostics for nested DNS failures', async () => {
  useApiKey();
  const entries: unknown[][] = [];
  const originalConsoleError = console.error;
  console.error = (...args: unknown[]) => { entries.push(args); };
  globalThis.fetch = async () => {
    throw Object.assign(new Error('request failed https://api.data.gov.in/resource?id=private&api-key=test-api-key', {
      cause: Object.assign(new Error('lookup failed'), { code: 'ENOTFOUND' }),
    }), { code: 'EAI_AGAIN' });
  };

  try {
    await assert.rejects(() => provider.getPrices({
      state: 'Karnataka',
      district: 'Bengaluru',
      commodity: 'Tomato',
    }, { scope: 'district' }), (error: unknown) => error instanceof GovernmentMarketDataError && error.kind === 'request');
  } finally {
    console.error = originalConsoleError;
  }

  const serialized = JSON.stringify(entries);
  assert.equal(serialized.includes('test-api-key'), false);
  assert.match(serialized, /"apiKeyConfigured":true/);
  assert.match(serialized, /"apiHostname":"api\.data\.gov\.in"/);
  assert.match(serialized, /"filters":\{"State":"Karnataka","District":"Bangalore","Commodity":"Tomato"\}/);
  assert.match(serialized, /"offset":0/);
  assert.match(serialized, /"limit":1/);
  assert.match(serialized, /"transportCategory":"dns"/);
  assert.match(serialized, /"errorCode":null/);
  assert.match(serialized, /"code":"EAI_AGAIN"/);
  assert.match(serialized, /"httpStatus":null/);
  assert.match(serialized, /"requestDurationMs":\d+/);
});

test('logs the number of records rejected during normalization', async () => {
  useApiKey();
  const entries: unknown[][] = [];
  const originalConsoleInfo = console.info;
  console.info = (...args: unknown[]) => { entries.push(args); };
  globalThis.fetch = async (_input, init) => {
    const url = new URL(String(_input));
    if (url.searchParams.get('limit') === '1') return response([], 2);
    return response([
      governmentRecord({ Modal_Price: '-1' }),
      governmentRecord({ Commodity: 'Onion' }),
    ], 2);
  };

  try {
    const prices = await provider.getPrices({ state: 'Karnataka' }, { scope: 'state' });
    assert.equal(prices.length, 1);
  } finally {
    console.info = originalConsoleInfo;
  }

  const resultLog = entries.find((entry) => entry[0] === '[market] government provider result');
  assert.ok(resultLog);
  const details = resultLog[1] as Record<string, unknown>;
  assert.equal(details.returnedRecordCount, 2);
  assert.equal(details.normalizedRecordCount, 1);
  assert.equal(details.rejectedDuringNormalization, 1);
});

test('discovers statewide commodities from one recent-sorted page and coalesces scans', async () => {
  useApiKey();
  env.government.discoveryPageSize = 2;
  const requestedUrls: string[] = [];
  globalThis.fetch = async (input) => {
    const url = new URL(String(input));
    requestedUrls.push(url.toString());
    assert.equal(url.searchParams.get('filters[State]'), 'Karnataka');
    assert.equal(url.searchParams.get('filters[District]'), null);
    assert.equal(url.searchParams.get('offset'), '0');
    assert.equal(url.searchParams.get('sort[Arrival_Date]'), 'desc');
    return response([governmentRecord(), governmentRecord({ Commodity: 'Onion' })], 3);
  };

  const query = { state: 'Karnataka', offset: 0, limit: 50 };
  const [first, concurrent] = await Promise.all([
    provider.discoverCommodities(query),
    provider.discoverCommodities(query),
  ]);
  assert.equal(requestedUrls.length, 1);
  assert.equal(first.discovery.complete, false);
  assert.equal(first.discovery.pagesFetched, 1);
  assert.equal(first.discovery.strategy, 'recent_date_sorted_page');
  assert.deepEqual(new Set(first.commodities.map((item) => item.commodity)), new Set(['Tomato', 'Onion']));
  assert.deepEqual(concurrent.commodities.map((item) => item.commodity), first.commodities.map((item) => item.commodity));
  assert.ok(first.discovery.cacheAgeMs >= 0);
});

test('never samples distributed or high offsets during commodity discovery', async () => {
  useApiKey();
  env.government.discoveryPageSize = 2;
  const requestedUrls: string[] = [];
  globalThis.fetch = async (input) => {
    const url = new URL(String(input));
    requestedUrls.push(url.toString());
    return response([
      governmentRecord({ Commodity: 'Tomato' }),
      governmentRecord({ Commodity: 'Onion' }),
    ], 20);
  };

  const result = await provider.discoverCommodities({ state: 'Karnataka', offset: 0, limit: 50 });
  assert.equal(requestedUrls.length, 1);
  assert.equal(new URL(requestedUrls[0]).searchParams.get('offset'), '0');
  assert.equal(new URL(requestedUrls[0]).searchParams.get('sort[Arrival_Date]'), 'desc');
  assert.equal(result.discovery.complete, false);
  assert.equal(result.discovery.strategy, 'recent_date_sorted_page');
  assert.equal(result.discovery.partialReason, 'recent_page_budget_reached');
});

test('does not cache failed discovery requests so a retry can recover', async () => {
  useApiKey();
  let calls = 0;
  let failOnce = true;
  globalThis.fetch = async () => {
    calls += 1;
    if (failOnce) {
      failOnce = false;
      throw Object.assign(new Error('temporary connection failure'), { code: 'ECONNRESET' });
    }
    return response([governmentRecord(), governmentRecord({ Commodity: 'Onion' })], 4);
  };

  await assert.rejects(() => provider.discoverCommodities({ state: 'Andhra Pradesh', offset: 0, limit: 50 }));
  const retry = await provider.discoverCommodities({ state: 'Andhra Pradesh', offset: 0, limit: 50 });

  assert.equal(retry.discovery.complete, false);
  assert.equal(retry.discovery.pageErrors, 0);
  assert.equal(calls, 2);
});

test('marks short upstream pages as incomplete discovery', async () => {
  useApiKey();
  env.government.discoveryPageSize = 2;
  globalThis.fetch = async () => response([governmentRecord()], 3);

  const result = await provider.discoverCommodities({ state: 'Kerala', offset: 0, limit: 50 });

  assert.equal(result.discovery.complete, false);
  assert.equal(result.discovery.partialReason, 'upstream_incomplete_page');
});

test('keeps Potato distinct from Sweet Potato during commodity search', async () => {
  useApiKey();
  globalThis.fetch = async () => response([
    governmentRecord({ Commodity: 'Sweet Potato' }),
    governmentRecord({ Commodity: 'Potato' }),
  ], 2);

  const result = await provider.discoverCommodities({
    state: 'Karnataka',
    search: 'potato',
    offset: 0,
    limit: 50,
  });

  assert.deepEqual(result.commodities.map((item) => item.commodity), ['Potato']);
});

test('supports explicit exact commodity lookup beyond the cached state page', async () => {
  useApiKey();
  let requestedUrl = '';
  globalThis.fetch = async (input) => {
    requestedUrl = String(input);
    return response([governmentRecord({ Commodity: 'Potato' })], 10_000);
  };

  const result = await provider.discoverCommodities({
    state: 'Karnataka',
    search: 'potato',
    exactLookup: true,
    offset: 0,
    limit: 50,
  });

  const url = new URL(requestedUrl);
  assert.equal(url.searchParams.get('filters[Commodity]'), 'Potato');
  assert.equal(url.searchParams.get('filters[State]'), 'Karnataka');
  assert.equal(url.searchParams.get('offset'), '0');
  assert.equal(url.searchParams.get('sort[Arrival_Date]'), 'desc');
  assert.deepEqual(result.commodities.map((item) => item.commodity), ['Potato']);
  assert.equal(result.discovery.strategy, 'exact_commodity_lookup');
  assert.equal(result.discovery.complete, false);
});

test('rejects discovery when every scanned government record fails normalization', async () => {
  useApiKey();
  globalThis.fetch = async () => response([governmentRecord({ Modal_Price: '-1' })], 1);

  await assert.rejects(
    () => provider.discoverCommodities({ state: 'Goa', offset: 0, limit: 50 }),
    (error: unknown) => error instanceof GovernmentMarketDataError && error.kind === 'invalid_response',
  );
});

test('shares concurrent upstream requests and maps historical Bangalore districts for matching', async () => {
  useApiKey();
  let callCount = 0;
  globalThis.fetch = async () => {
    callCount += 1;
    await new Promise((resolve) => setTimeout(resolve, 5));
    return response([governmentRecord()], 1);
  };
  const [left, right] = await Promise.all([
    provider.getPrices({ state: 'Karnataka', district: 'Bengaluru Urban' }, { scope: 'district' }),
    provider.getPrices({ state: 'Karnataka', district: 'Bengaluru Urban' }, { scope: 'district' }),
  ]);
  assert.equal(callCount, 1);
  assert.equal(left[0].district, 'Bangalore');
  assert.equal(left[0].district, right[0].district);
});
