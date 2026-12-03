import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  normalizeGovernmentRecordForSync,
} from '../src/services/governmentMarketDataProvider';
import { rawGovernmentRecordFingerprint } from '../src/services/marketSourceReconciliation';

type SyntheticRecord = {
  expectedDate: string;
  raw: Record<string, unknown>;
};

function record(
  date: string,
  overrides: Record<string, unknown> = {},
): SyntheticRecord {
  const [year, month, day] = date.split('-');
  return {
    expectedDate: date,
    raw: {
      State: 'Karnataka',
      State_Code: 'KA',
      District: 'Kolar',
      District_Code: 'KOL',
      Market: 'Bangarpet APMC',
      Market_Code: 'BAPMC',
      Commodity: 'Tomato',
      Variety: 'Local',
      Grade: 'FAQ',
      Arrival_Date: `${day}/${month}/${year}`,
      Min_Price: '1000',
      Max_Price: '1500',
      Modal_Price: '1250',
      Unit: 'quintal',
      Record_ID: 'synthetic-tomato-a',
      ...overrides,
    },
  };
}

const initialRecords = [
  record('2025-11-18', { Record_ID: 'synthetic-tomato-a', Modal_Price: '1250' }),
  record('2025-11-18', { Record_ID: 'synthetic-tomato-b', Modal_Price: '1300' }),
  record('2025-11-19', {
    Commodity: 'Onion',
    Market: 'Kolar APMC',
    Market_Code: 'KAPMC',
    Record_ID: 'synthetic-onion-c',
    Min_Price: '700',
    Max_Price: '900',
    Modal_Price: '800',
  }),
  record('2025-11-20', {
    Market: 'Kolar APMC',
    Market_Code: 'KAPMC',
    Record_ID: 'synthetic-tomato-d',
    Min_Price: '1100',
    Max_Price: '1600',
    Modal_Price: '1400',
  }),
];

const fifthRecord = record('2025-11-20', {
  Commodity: 'Onion',
  Record_ID: 'synthetic-onion-e',
  Min_Price: '750',
  Max_Price: '950',
  Modal_Price: '850',
});

function normalized(records: SyntheticRecord[]) {
  return records.map((item) => normalizeGovernmentRecordForSync(
    item.raw,
    item.expectedDate,
  ));
}

test('fixed synthetic passes preserve four then five source identities and price variants', () => {
  const initial = normalized(initialRecords);
  const reorderedWithExactDuplicates = normalized([
    initialRecords[2],
    initialRecords[0],
    initialRecords[0],
    initialRecords[3],
    initialRecords[1],
    initialRecords[2],
    initialRecords[3],
  ]);
  const expanded = normalized([...initialRecords, fifthRecord]);
  const expandedReorderedWithDuplicates = normalized([
    fifthRecord,
    initialRecords[1],
    initialRecords[0],
    initialRecords[0],
    initialRecords[2],
    initialRecords[2],
    initialRecords[3],
    fifthRecord,
    initialRecords[3],
  ]);

  const uniqueKeys = (records: ReturnType<typeof normalized>) =>
    new Set(records.map((item) => item.sourceRecordKey));
  const exactRepeatedCount = (records: SyntheticRecord[]) =>
    records.length - new Set(records.map((item) => rawGovernmentRecordFingerprint(item.raw))).size;
  assert.equal(uniqueKeys(initial).size, 4);
  assert.equal(uniqueKeys(reorderedWithExactDuplicates).size, 4);
  assert.equal(uniqueKeys(expanded).size, 5);
  assert.equal(uniqueKeys(expandedReorderedWithDuplicates).size, 5);
  assert.equal(exactRepeatedCount(initialRecords), 0);
  assert.equal(exactRepeatedCount([
    initialRecords[2], initialRecords[0], initialRecords[0],
    initialRecords[3], initialRecords[1], initialRecords[2], initialRecords[3],
  ]), 3);
  assert.equal(exactRepeatedCount([
    fifthRecord, initialRecords[1], initialRecords[0], initialRecords[0],
    initialRecords[2], initialRecords[2], initialRecords[3], fifthRecord,
    initialRecords[3],
  ]), 4);

  const tomatoVariants = initial.slice(0, 2);
  assert.notEqual(tomatoVariants[0].sourceRecordKey, tomatoVariants[1].sourceRecordKey);
  assert.equal(tomatoVariants[0].observationKey, tomatoVariants[1].observationKey);
  assert.deepEqual(
    new Set(initial.map((item) => item.commodity)),
    new Set(['Tomato', 'Onion']),
  );
  assert.equal(new Set(initial.map((item) => item.market)).size, 2);

  const initialSet = uniqueKeys(initial);
  for (const key of uniqueKeys(reorderedWithExactDuplicates)) {
    assert.equal(initialSet.has(key), true);
  }
  assert.equal(
    [...uniqueKeys(expanded)].filter((key) => !initialSet.has(key)).length,
    1,
  );
});

test('rejects malformed synthetic records during normalization', () => {
  const valid = initialRecords[0];
  assert.throws(
    () => normalizeGovernmentRecordForSync(
      { ...valid.raw, Commodity: undefined },
      valid.expectedDate,
    ),
    /commodity/i,
  );
});

test('rejects normalization failures in synthetic price records', () => {
  const valid = initialRecords[0];
  assert.throws(
    () => normalizeGovernmentRecordForSync(
      { ...valid.raw, Modal_Price: '-1' },
      valid.expectedDate,
    ),
    /price/i,
  );
});

test('detects distinct raw records that collide on a canonical source identity', () => {
  const valid = initialRecords[0];
  const canonicalCollision = { ...valid.raw, Commodity: ' tomato ' };
  assert.equal(
    normalizeGovernmentRecordForSync(valid.raw, valid.expectedDate).sourceRecordKey,
    normalizeGovernmentRecordForSync(canonicalCollision, valid.expectedDate).sourceRecordKey,
  );
  assert.notEqual(
    rawGovernmentRecordFingerprint(valid.raw),
    rawGovernmentRecordFingerprint(canonicalCollision),
  );
});

test('rejects records whose reporting date does not match the requested date', () => {
  const valid = initialRecords[0];
  assert.throws(
    () => normalizeGovernmentRecordForSync(valid.raw, '2025-11-19'),
    /does not match the requested reporting date/i,
  );
});
