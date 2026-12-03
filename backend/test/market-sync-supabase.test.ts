import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  createMarketSyncDatabase,
  createMarketSyncSupabaseClient,
  mapReturnedIds,
  parseMarketSyncPageCommitResult,
} from '../src/repositories/marketSyncSupabase';

test('maps conditional dimension RPC IDs by unique key rather than response order', async () => {
  const requests: Array<{ url: string; body: unknown }> = [];
  const client = createMarketSyncSupabaseClient(
    'https://unit-test.supabase.co',
    'local-test-key',
    {
      fetch: async (input, init) => {
        const url = new URL(String(input));
        const body = JSON.parse(String(init?.body)) as { p_rows: Array<Record<string, unknown>> };
        requests.push({ url: url.toString(), body });
        return new Response(JSON.stringify([
          { id: 'commodity-b', normalized_name: 'tomato' },
          { id: 'commodity-a', normalized_name: 'onion' },
        ]), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        });
      },
    },
  );
  const database = createMarketSyncDatabase(client);

  const ids = await database.upsertCommodities([
    { canonical_name: 'Onion', normalized_name: 'onion', last_seen_at: '2026-11-25T00:00:00Z' },
    { canonical_name: 'Tomato', normalized_name: 'tomato', last_seen_at: '2026-11-25T00:00:00Z' },
  ]);

  assert.equal(requests.length, 1);
  assert.equal(new URL(requests[0].url).pathname, '/rest/v1/rpc/market_upsert_commodities_v2');
  assert.deepEqual((requests[0].body as { p_rows: unknown }).p_rows, [
    { canonical_name: 'Onion', normalized_name: 'onion', last_seen_at: '2026-11-25T00:00:00Z' },
    { canonical_name: 'Tomato', normalized_name: 'tomato', last_seen_at: '2026-11-25T00:00:00Z' },
  ]);
  assert.deepEqual(ids, new Map([
    ['tomato', 'commodity-b'],
    ['onion', 'commodity-a'],
  ]));
});

test('parses structured page mutation counts and rejects inconsistent results', () => {
  assert.deepEqual(parseMarketSyncPageCommitResult([{
    processed_candidates: 4,
    price_records_inserted: 1,
    price_records_updated: 0,
    price_records_unchanged: 3,
  }]), {
    processedCandidates: 4,
    priceRecordsInserted: 1,
    priceRecordsUpdated: 0,
    priceRecordsUnchanged: 3,
  });
  assert.throws(
    () => parseMarketSyncPageCommitResult([{
      processed_candidates: 4,
      price_records_inserted: 1,
      price_records_updated: 0,
      price_records_unchanged: 2,
    }]),
    /inconsistent market page mutation counters/,
  );
  assert.throws(
    () => parseMarketSyncPageCommitResult([]),
    /invalid market page mutation result/,
  );
});

test('calls the V2 page RPC while preserving the committed-candidate count result', async () => {
  const requests: Array<{ url: URL; body: unknown }> = [];
  const client = createMarketSyncSupabaseClient(
    'https://unit-test.supabase.co',
    'local-test-key',
    {
      fetch: async (input, init) => {
        requests.push({
          url: new URL(String(input)),
          body: JSON.parse(String(init?.body)),
        });
        return new Response(JSON.stringify([{
          processed_candidates: 2,
          price_records_inserted: 1,
          price_records_updated: 0,
          price_records_unchanged: 1,
        }]), { status: 200, headers: { 'content-type': 'application/json' } });
      },
    },
  );
  const database = createMarketSyncDatabase(client);
  const result = await database.commitPage({
    syncKey: 'test:sync',
    leaseOwner: 'worker',
    leaseGeneration: 3,
    runId: 'run',
    expectedDate: '2026-11-18',
    expectedOffset: 0,
    sourceTotal: 2,
    returnedRecordCount: 2,
    rejectedRecordCount: 0,
    deduplicatedRecordCount: 0,
    records: [{ source_record_key: 'a' }, { source_record_key: 'b' }],
    nextDate: '2026-11-19',
    nextOffset: 0,
  });

  assert.deepEqual(result, {
    processedCandidates: 2,
    priceRecordsInserted: 1,
    priceRecordsUpdated: 0,
    priceRecordsUnchanged: 1,
  });
  assert.equal(requests[0].url.pathname, '/rest/v1/rpc/market_commit_sync_page_v2');
  assert.deepEqual(requests[0].body, {
    p_sync_key: 'test:sync',
    p_lease_owner: 'worker',
    p_lease_generation: 3,
    p_run_id: 'run',
    p_expected_reporting_date: '2026-11-18',
    p_expected_offset: 0,
    p_source_total: 2,
    p_returned_record_count: 2,
    p_rejected_record_count: 0,
    p_deduplicated_record_count: 0,
    p_records: [{ source_record_key: 'a' }, { source_record_key: 'b' }],
    p_next_reporting_date: '2026-11-19',
    p_next_offset: 0,
  });
});

test('rejects missing and duplicate unique keys in returned dimension rows', () => {
  assert.throws(
    () => mapReturnedIds([{ id: 'one', location_key: 'one' }], 'location_key', new Set(['one', 'two'])),
    /did not return every requested/,
  );
  assert.throws(
    () => mapReturnedIds([
      { id: 'one', normalized_name: 'tomato' },
      { id: 'two', normalized_name: 'tomato' },
    ], 'normalized_name', new Set(['tomato'])),
    /duplicate normalized_name/,
  );
});

test('aborts a market database request at its configured timeout without remote access', async () => {
  const client = createMarketSyncSupabaseClient(
    'https://unit-test.supabase.co',
    'local-test-key',
    {
      timeoutMs: 10,
      fetch: async (_input, init) => new Promise<Response>((_resolve, reject) => {
        const signal = init?.signal;
        if (signal?.aborted) {
          reject(new DOMException('aborted', 'AbortError'));
          return;
        }
        signal?.addEventListener('abort', () => reject(new DOMException('aborted', 'AbortError')), { once: true });
      }),
    },
  );
  const database = createMarketSyncDatabase(client);

  await assert.rejects(
    database.upsertLocations([{
      location_key: 'location-one',
      market_name: 'One',
      normalized_market_name: 'one',
      district: 'District',
      normalized_district: 'district',
      state: 'Karnataka',
      normalized_state: 'karnataka',
      source: 'data.gov.in',
      last_seen_at: '2026-11-25T00:00:00Z',
    }]),
    /aborted|timed out/i,
  );
});

test('propagates a caller cancellation signal to the PostgREST request', async () => {
  let fetchSignal: AbortSignal | undefined;
  const client = createMarketSyncSupabaseClient(
    'https://unit-test.supabase.co',
    'local-test-key',
    {
      timeoutMs: 1_000,
      fetch: async (_input, init) => new Promise<Response>((_resolve, reject) => {
        fetchSignal = init?.signal ?? undefined;
        if (fetchSignal?.aborted) {
          reject(new DOMException('aborted', 'AbortError'));
          return;
        }
        fetchSignal?.addEventListener('abort', () => reject(new DOMException('aborted', 'AbortError')), { once: true });
      }),
    },
  );
  const database = createMarketSyncDatabase(client);
  const controller = new AbortController();
  const pending = database.upsertCommodities([
    { canonical_name: 'Onion', normalized_name: 'onion', last_seen_at: '2026-11-25T00:00:00Z' },
  ], controller.signal);
  controller.abort();

  await assert.rejects(pending, /aborted/i);
  assert.equal(fetchSignal?.aborted, true);
});

test('uses the dedicated replay RPC contracts and reads bounded stored identities', async () => {
  const requests: Array<{ url: URL; method: string; body: unknown }> = [];
  const client = createMarketSyncSupabaseClient(
    'https://unit-test.supabase.co',
    'local-test-key',
    {
      fetch: async (input, init) => {
        const url = new URL(String(input));
        const method = init?.method ?? 'GET';
        const body = init?.body ? JSON.parse(String(init.body)) : null;
        requests.push({ url, method, body });
        if (url.pathname.endsWith('/rpc/market_initialize_historical_replay')) {
          return new Response(JSON.stringify([{
            replay_id: '11111111-1111-4111-8111-111111111111',
            sync_key: 'test:market-replay:11111111-1111-4111-8111-111111111111',
            start_date: '2026-11-18',
            through_date: '2026-11-24',
            initialized: true,
          }]), { status: 200, headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname.endsWith('/rpc/market_claim_historical_replay_lease')) {
          return new Response('7', { status: 200, headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname.endsWith('/rpc/market_begin_historical_replay_run')) {
          return new Response('true', { status: 200, headers: { 'content-type': 'application/json' } });
        }
        if (url.pathname.endsWith('/market_price_records')) {
          return new Response(JSON.stringify([{
            reporting_date: '2026-11-18',
            source_record_key: 'source-key',
            observation_key: 'observation-key',
            minimum_price: '1000.00',
            maximum_price: '1500.00',
            modal_price: '1250.00',
            original_unit: 'quintal',
          }]), { status: 200, headers: { 'content-type': 'application/json' } });
        }
        throw new Error(`Unexpected mocked Supabase path: ${url.pathname}`);
      },
    },
  );
  const database = createMarketSyncDatabase(client);
  const replayId = '11111111-1111-4111-8111-111111111111';
  const syncKey = `test:market-replay:${replayId}`;
  const initialized = await database.initializeHistoricalReplay(replayId, '2026-11-18', '2026-11-24');
  assert.equal(initialized.initialized, true);
  assert.equal(await database.claimHistoricalReplayLease(syncKey, 'worker-id', 120), 7);
  assert.equal(await database.beginHistoricalReplayRun({
    syncKey,
    leaseOwner: 'worker-id',
    leaseGeneration: 7,
    runId: 'run-id',
    requiredFromDate: '2026-11-18',
    requiredThroughDate: '2026-11-24',
  }), true);
  assert.deepEqual(await database.listStoredPriceIdentities(
    '2026-11-18',
    '2026-11-24',
    '35985678-0d79-46b4-9ed6-6f13308a1d24',
  ), [{
    reportingDate: '2026-11-18',
    sourceRecordKey: 'source-key',
    observationKey: 'observation-key',
    minimumPrice: 1_000,
    maximumPrice: 1_500,
    modalPrice: 1_250,
    originalUnit: 'quintal',
  }]);

  assert.equal(requests.length, 4);
  assert.deepEqual(requests[0].body, {
    p_replay_id: replayId,
    p_start_date: '2026-11-18',
    p_through_date: '2026-11-24',
  });
  assert.equal(requests[1].url.pathname, '/rest/v1/rpc/market_claim_historical_replay_lease');
  assert.equal(requests[2].url.pathname, '/rest/v1/rpc/market_begin_historical_replay_run');
  assert.equal(requests[3].url.searchParams.get('source_resource_id'), 'eq.35985678-0d79-46b4-9ed6-6f13308a1d24');
});
