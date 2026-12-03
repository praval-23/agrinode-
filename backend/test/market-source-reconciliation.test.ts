import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  analyzeMarketSourcePages,
  type MarketSourceDiagnosticPage,
} from '../src/services/marketSourceReconciliation';
import { normalizeGovernmentRecordForSync } from '../src/services/governmentMarketDataProvider';

const date = '2026-11-18';

function record(overrides: Record<string, unknown> = {}) {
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
    Arrival_Date: '18/11/2026',
    Min_Price: '1000',
    Max_Price: '1500',
    Modal_Price: '1250',
    Unit: 'quintal',
    Record_ID: 'record-1',
    ...overrides,
  };
}

function diagnosticPage(
  scan: number,
  offset: number,
  records: Array<Record<string, unknown>>,
  total: number,
): MarketSourceDiagnosticPage {
  return {
    scan,
    date,
    offset,
    total,
    returnedRecordCount: records.length,
    rejectedRecordShapeCount: 0,
    records,
  };
}

test('counts exact and source-key duplicates within and across pages', () => {
  const repeated = record();
  const analysis = analyzeMarketSourcePages([
    diagnosticPage(1, 0, [repeated, repeated], 3),
    diagnosticPage(1, 2, [repeated], 3),
  ]);
  const scan = analysis.scans[0];

  assert.equal(scan.rawRecordCount, 3);
  assert.equal(scan.uniqueSourceRecordKeyCount, 1);
  assert.equal(scan.exactRawDuplicateOccurrences, 2);
  assert.equal(scan.exactRawDuplicatesWithinPages, 1);
  assert.equal(scan.exactRawDuplicatesAcrossPages, 1);
  assert.equal(scan.duplicateSourceRecordKeyOccurrences, 2);
  assert.equal(scan.sourceRecordKeysRepeatedWithinPages, 1);
  assert.equal(scan.sourceRecordKeysRepeatedAcrossPages, 1);
});

test('uses production normalization to identify raw variants sharing a source key', () => {
  const original = record();
  const normalizedVariant = record({
    Commodity: ' tomato ',
    Min_Price: 1000,
    Max_Price: '1,500',
    Modal_Price: 1250,
    Unit: 'Quintal',
  });
  assert.equal(
    normalizeGovernmentRecordForSync(original, date).sourceRecordKey,
    normalizeGovernmentRecordForSync(normalizedVariant, date).sourceRecordKey,
  );

  const analysis = analyzeMarketSourcePages([
    diagnosticPage(1, 0, [original, normalizedVariant], 2),
  ]);
  const scan = analysis.scans[0];

  assert.equal(scan.differentRawRecordsSharingSourceKeys, 1);
  assert.equal(scan.distinctRawVariantsInCollisionGroups, 2);
  assert.equal(scan.rawFieldDifferenceGroups.commodity, 1);
  assert.equal(scan.rawFieldDifferenceGroups.unit, 1);
  assert.equal(scan.rawFieldDifferenceGroups.modalPrice, 1);
  assert.equal(scan.normalizedPriceDifferenceGroups.modalPrice, 0);
});

test('recognizes price variants sharing observation dimensions without sharing source keys', () => {
  const first = record({ Record_ID: 'price-1' });
  const second = record({ Record_ID: 'price-2', Modal_Price: '1300' });
  const firstNormalized = normalizeGovernmentRecordForSync(first, date);
  const secondNormalized = normalizeGovernmentRecordForSync(second, date);
  assert.notEqual(firstNormalized.sourceRecordKey, secondNormalized.sourceRecordKey);
  assert.equal(firstNormalized.observationKey, secondNormalized.observationKey);

  const scan = analyzeMarketSourcePages([
    diagnosticPage(1, 0, [first, second], 2),
  ]).scans[0];

  assert.equal(scan.differentRawRecordsSharingSourceKeys, 0);
  assert.equal(scan.observationGroupsWithMultipleSourceKeys, 1);
  assert.equal(scan.priceDifferenceGroups.modalPrice, 1);
});

test('compares page membership separately from page order across repeat scans', () => {
  const a = record({ Record_ID: 'a' });
  const b = record({ Record_ID: 'b' });
  const c = record({ Record_ID: 'c' });
  const d = record({ Record_ID: 'd' });
  const analysis = analyzeMarketSourcePages([
    diagnosticPage(1, 0, [a, b], 4),
    diagnosticPage(1, 2, [c, d], 4),
    diagnosticPage(2, 0, [b, a], 4),
    diagnosticPage(2, 2, [c, d], 4),
  ]);
  const comparison = analysis.dates[0].paginationComparison;

  assert.equal(comparison.uniqueKeyUnionMatches, true);
  assert.equal(comparison.pagesWithChangedMembership, 0);
  assert.equal(comparison.pagesWithChangedOrderOnly, 1);
  assert.equal(comparison.pageComparisons[0].pageMembershipMatches, true);
  assert.equal(comparison.pageComparisons[0].orderedKeysMatch, false);
});

test('detects unstable membership between repeated single-page scans', () => {
  const first = record({ Record_ID: 'first' });
  const second = record({ Record_ID: 'second' });
  const alternate = record({ Record_ID: 'alternate' });
  const analysis = analyzeMarketSourcePages([
    diagnosticPage(1, 0, [first, second], 2),
    diagnosticPage(2, 0, [first, alternate], 2),
  ]);
  const comparison = analysis.dates[0].paginationComparison;

  assert.equal(analysis.scans[0].sourceTotalStable, true);
  assert.equal(comparison.pagesWithChangedMembership, 1);
  assert.equal(comparison.uniqueKeyUnionMatches, false);
  assert.equal(comparison.firstOnlyUniqueKeyCount, 1);
  assert.equal(comparison.secondOnlyUniqueKeyCount, 1);
});

test('detects records moving between offset pages while union membership stays equal', () => {
  const a = record({ Record_ID: 'a' });
  const b = record({ Record_ID: 'b' });
  const c = record({ Record_ID: 'c' });
  const d = record({ Record_ID: 'd' });
  const analysis = analyzeMarketSourcePages([
    diagnosticPage(1, 0, [a, b], 4),
    diagnosticPage(1, 2, [c, d], 4),
    diagnosticPage(2, 0, [a, c], 4),
    diagnosticPage(2, 2, [b, d], 4),
  ]);
  const comparison = analysis.dates[0].paginationComparison;

  assert.equal(comparison.uniqueKeyUnionMatches, true);
  assert.equal(comparison.pagesWithChangedMembership, 2);
  assert.equal(comparison.firstOnlyUniqueKeyCount, 0);
  assert.equal(comparison.secondOnlyUniqueKeyCount, 0);
});

test('evaluates source totals independently for each reporting date', () => {
  const secondDate = '2026-11-24';
  const secondDateRecord = record({
    Arrival_Date: '24/11/2026',
    Record_ID: 'later-date',
  });
  const analysis = analyzeMarketSourcePages([
    diagnosticPage(1, 0, [record()], 1),
    {
      ...diagnosticPage(1, 0, [secondDateRecord], 1),
      date: secondDate,
    },
  ]);

  assert.equal(analysis.scans[0].sourceTotalStable, true);
  assert.equal(analysis.scans[0].complete, true);
  assert.deepEqual(analysis.scans[0].sourceTotalsByDate, {
    '2026-11-18': [1],
    '2026-11-24': [1],
  });
});
