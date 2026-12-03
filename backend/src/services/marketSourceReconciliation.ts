import { createHash } from 'node:crypto';
import {
  normalizeGovernmentRecordForSync,
  type GovernmentRecord,
  type GovernmentSyncRecord,
} from './governmentMarketDataProvider';

export type MarketSourceDiagnosticPage = {
  scan: number;
  date: string;
  offset: number;
  total: number;
  returnedRecordCount: number;
  rejectedRecordShapeCount: number;
  records: GovernmentRecord[];
};

const FIELD_ALIASES = {
  state: ['state'],
  commodity: ['commodity'],
  variety: ['variety'],
  grade: ['grade'],
  market: ['market'],
  district: ['district'],
  reportingDate: ['arrivaldate', 'date'],
  unit: ['unit', 'priceunit', 'unitofmeasurement'],
  minimumPrice: ['minimumprice', 'minprice'],
  maximumPrice: ['maximumprice', 'maxprice'],
  modalPrice: ['modalprice'],
  sourceRecordId: ['recordid', 'id'],
  stateCode: ['statecode'],
  districtCode: ['districtcode'],
  marketCode: ['marketcode'],
} as const;

type DiagnosticField = keyof typeof FIELD_ALIASES;
type NormalizedOccurrence = {
  sourceRecordKey: string;
  observationKey: string;
  rawFingerprint: string;
  rawRecord: GovernmentRecord;
  normalized: GovernmentSyncRecord;
};
type PageAnalysis = {
  scan: number;
  date: string;
  offset: number;
  total: number;
  returnedRecordCount: number;
  rejectedRecordShapeCount: number;
  recordObjectsAnalyzed: number;
  normalizationRejectedCount: number;
  normalizedRecordCount: number;
  uniqueSourceRecordKeyCount: number;
  duplicateSourceRecordKeyOccurrences: number;
  exactRawDuplicateOccurrences: number;
  sourceRecordKeys: string[];
  rawFingerprints: string[];
  occurrences: NormalizedOccurrence[];
};
type DuplicateStats = {
  duplicateOccurrences: number;
  duplicateKeys: number;
  withinPageDuplicateOccurrences: number;
  crossPageDuplicateOccurrences: number;
  keysRepeatedAcrossPages: number;
};
type FieldDifferenceCounts = Record<DiagnosticField, number>;

function stableValue(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(stableValue);
  if (value !== null && typeof value === 'object') {
    return Object.entries(value as Record<string, unknown>)
      .sort(([left], [right]) => left < right ? -1 : left > right ? 1 : 0)
      .map(([key, nestedValue]) => [key, stableValue(nestedValue)]);
  }
  return value;
}

export function rawGovernmentRecordFingerprint(record: GovernmentRecord): string {
  return createHash('sha256').update(JSON.stringify(stableValue(record))).digest('hex');
}

function normalizedFieldKey(value: string): string {
  return value.toLowerCase().replace(/[^a-z0-9]/g, '');
}

function rawField(record: GovernmentRecord, field: DiagnosticField): unknown {
  const entries = Object.entries(record);
  for (const alias of FIELD_ALIASES[field]) {
    const found = entries.find(([key]) => normalizedFieldKey(key) === alias);
    if (found) return found[1];
  }
  return undefined;
}

function serializeField(value: unknown): string {
  return JSON.stringify(stableValue(value)) ?? '[undefined]';
}

function emptyFieldDifferenceCounts(): FieldDifferenceCounts {
  return Object.fromEntries(
    Object.keys(FIELD_ALIASES).map((field) => [field, 0]),
  ) as FieldDifferenceCounts;
}

function duplicateStats(
  pages: PageAnalysis[],
  getKeys: (page: PageAnalysis) => string[],
): DuplicateStats {
  const occurrencesByKey = new Map<string, Map<string, number>>();
  let withinPageDuplicateOccurrences = 0;
  for (const page of pages) {
    const pageCounts = new Map<string, number>();
    for (const key of getKeys(page)) {
      pageCounts.set(key, (pageCounts.get(key) ?? 0) + 1);
    }
    for (const [key, count] of pageCounts) {
      withinPageDuplicateOccurrences += Math.max(0, count - 1);
      const byPage = occurrencesByKey.get(key) ?? new Map<string, number>();
      byPage.set(page.date + ':' + page.offset, count);
      occurrencesByKey.set(key, byPage);
    }
  }

  let duplicateOccurrences = 0;
  let crossPageDuplicateOccurrences = 0;
  let duplicateKeys = 0;
  let keysRepeatedAcrossPages = 0;
  for (const byPage of occurrencesByKey.values()) {
    const count = [...byPage.values()].reduce((sum, pageCount) => sum + pageCount, 0);
    duplicateOccurrences += Math.max(0, count - 1);
    if (byPage.size > 1) {
      keysRepeatedAcrossPages += 1;
      crossPageDuplicateOccurrences += [...byPage.values()]
        .slice(1)
        .reduce((sum, pageCount) => sum + pageCount, 0);
    }
    if (count > 1) duplicateKeys += 1;
  }
  return {
    duplicateOccurrences,
    duplicateKeys,
    withinPageDuplicateOccurrences,
    crossPageDuplicateOccurrences,
    keysRepeatedAcrossPages,
  };
}

function collisionSummary(occurrences: NormalizedOccurrence[]) {
  const groups = new Map<string, NormalizedOccurrence[]>();
  for (const occurrence of occurrences) {
    const group = groups.get(occurrence.sourceRecordKey) ?? [];
    group.push(occurrence);
    groups.set(occurrence.sourceRecordKey, group);
  }

  const collisionGroups = [...groups.entries()]
    .map(([sourceRecordKey, group]) => ({
      sourceRecordKey,
      variants: [...new Map(group.map((item) => [item.rawFingerprint, item])).values()],
      occurrences: group,
    }))
    .filter((group) => group.variants.length > 1);
  const rawFieldDifferenceGroups = emptyFieldDifferenceCounts();
  const normalizedPriceDifferenceGroups = {
    minimumPrice: 0,
    maximumPrice: 0,
    modalPrice: 0,
  };
  const examples: Array<{ sourceKeyPrefix: string; differentFields: DiagnosticField[] }> = [];

  for (const group of collisionGroups) {
    const differentFields: DiagnosticField[] = [];
    for (const field of Object.keys(FIELD_ALIASES) as DiagnosticField[]) {
      const values = new Set(group.variants.map((item) => serializeField(rawField(item.rawRecord, field))));
      if (values.size > 1) {
        rawFieldDifferenceGroups[field] += 1;
        differentFields.push(field);
      }
    }
    for (const field of ['minimumPrice', 'maximumPrice', 'modalPrice'] as const) {
      if (new Set(group.variants.map((item) => item.normalized[field])).size > 1) {
        normalizedPriceDifferenceGroups[field] += 1;
      }
    }
    if (examples.length < 10) {
      examples.push({ sourceKeyPrefix: group.sourceRecordKey.slice(0, 12), differentFields });
    }
  }

  return {
    differentRawRecordsSharingSourceKeys: collisionGroups.length,
    distinctRawVariantsInCollisionGroups: collisionGroups
      .reduce((sum, group) => sum + group.variants.length, 0),
    rawFieldDifferenceGroups,
    normalizedPriceDifferenceGroups,
    sourceKeyCollisionExamples: examples,
  };
}

function observationSummary(occurrences: NormalizedOccurrence[]) {
  const groups = new Map<string, Map<string, GovernmentSyncRecord>>();
  for (const occurrence of occurrences) {
    const group = groups.get(occurrence.observationKey) ?? new Map<string, GovernmentSyncRecord>();
    group.set(occurrence.sourceRecordKey, occurrence.normalized);
    groups.set(occurrence.observationKey, group);
  }
  const multipleSourceKeyGroups = [...groups.values()].filter((group) => group.size > 1);
  const priceDifferenceGroups = { minimumPrice: 0, maximumPrice: 0, modalPrice: 0, unit: 0 };
  for (const group of multipleSourceKeyGroups) {
    const records = [...group.values()];
    for (const field of ['minimumPrice', 'maximumPrice', 'modalPrice'] as const) {
      if (new Set(records.map((record) => record[field])).size > 1) priceDifferenceGroups[field] += 1;
    }
    if (new Set(records.map((record) => record.originalUnit)).size > 1) priceDifferenceGroups.unit += 1;
  }
  return {
    observationGroupsWithMultipleSourceKeys: multipleSourceKeyGroups.length,
    sourceKeysInThoseGroups: multipleSourceKeyGroups
      .reduce((sum, group) => sum + group.size, 0),
    priceDifferenceGroups,
  };
}

function analyzePages(pages: PageAnalysis[]) {
  const occurrences = pages.flatMap((page) => page.occurrences);
  const exactRaw = duplicateStats(pages, (page) => page.rawFingerprints);
  const sourceKeys = duplicateStats(pages, (page) => page.sourceRecordKeys);
  const pagesByDate = new Map<string, PageAnalysis[]>();
  for (const page of pages) {
    const datePages = pagesByDate.get(page.date) ?? [];
    datePages.push(page);
    pagesByDate.set(page.date, datePages);
  }
  const sourceTotalsByDate = Object.fromEntries(
    [...pagesByDate].map(([date, datePages]) => [date, [...new Set(datePages.map((page) => page.total))]]),
  );
  const sourceTotalStable = [...pagesByDate.values()]
    .every((datePages) => new Set(datePages.map((page) => page.total)).size <= 1);
  const eachDateComplete = [...pagesByDate.values()].every((datePages) => {
    const orderedPages = [...datePages].sort((left, right) => left.offset - right.offset);
    const lastPage = orderedPages[orderedPages.length - 1];
    return Boolean(lastPage && lastPage.offset + lastPage.returnedRecordCount >= lastPage.total);
  });
  const rawRecordCount = pages.reduce((sum, page) => sum + page.returnedRecordCount, 0);
  const normalizedRecordCount = pages.reduce((sum, page) => sum + page.normalizedRecordCount, 0);
  const rejectedShapeRecordCount = pages.reduce((sum, page) => sum + page.rejectedRecordShapeCount, 0);
  const normalizationRejectedCount = pages.reduce((sum, page) => sum + page.normalizationRejectedCount, 0);

  return {
    scan: pages[0]?.scan ?? 0,
    complete: pages.length > 0 && eachDateComplete && sourceTotalStable,
    sourceTotalsByDate,
    sourceTotalStable,
    pageCount: pages.length,
    rawRecordCount,
    recordObjectsAnalyzed: pages.reduce((sum, page) => sum + page.recordObjectsAnalyzed, 0),
    rejectedShapeRecordCount,
    normalizationRejectedCount,
    normalizedRecordCount,
    uniqueSourceRecordKeyCount: new Set(occurrences.map((item) => item.sourceRecordKey)).size,
    duplicateSourceRecordKeyOccurrences: sourceKeys.duplicateOccurrences,
    sourceRecordKeysRepeatedWithinPages: sourceKeys.withinPageDuplicateOccurrences,
    sourceRecordKeysRepeatedAcrossPages: sourceKeys.crossPageDuplicateOccurrences,
    distinctSourceKeysRepeatedAcrossPages: sourceKeys.keysRepeatedAcrossPages,
    exactRawDuplicateOccurrences: exactRaw.duplicateOccurrences,
    exactRawDuplicatesWithinPages: exactRaw.withinPageDuplicateOccurrences,
    exactRawDuplicatesAcrossPages: exactRaw.crossPageDuplicateOccurrences,
    distinctRawRecordsRepeatedAcrossPages: exactRaw.keysRepeatedAcrossPages,
    ...collisionSummary(occurrences),
    ...observationSummary(occurrences),
    pages: pages.map((page) => ({
      scan: page.scan,
      date: page.date,
      offset: page.offset,
      sourceTotal: page.total,
      rawRecordCount: page.returnedRecordCount,
      recordObjectsAnalyzed: page.recordObjectsAnalyzed,
      rejectedShapeRecordCount: page.rejectedRecordShapeCount,
      normalizationRejectedCount: page.normalizationRejectedCount,
      normalizedRecordCount: page.normalizedRecordCount,
      uniqueSourceRecordKeyCount: page.uniqueSourceRecordKeyCount,
      duplicateSourceRecordKeyOccurrences: page.duplicateSourceRecordKeyOccurrences,
      exactRawDuplicateOccurrences: page.exactRawDuplicateOccurrences,
    })),
  };
}

function pageMembershipComparison(left: PageAnalysis | undefined, right: PageAnalysis | undefined) {
  if (!left || !right) {
    return {
      offset: left?.offset ?? right?.offset ?? null,
      comparable: false,
      sourceTotalMatches: false,
      orderedKeysMatch: false,
      pageMembershipMatches: false,
      uniqueKeyMembershipMatches: false,
      sharedUniqueKeyCount: 0,
      firstOnlyUniqueKeyCount: left?.uniqueSourceRecordKeyCount ?? 0,
      secondOnlyUniqueKeyCount: right?.uniqueSourceRecordKeyCount ?? 0,
    };
  }
  const leftKeys = left.sourceRecordKeys;
  const rightKeys = right.sourceRecordKeys;
  const leftUnique = new Set(leftKeys);
  const rightUnique = new Set(rightKeys);
  const membershipMatches = leftUnique.size === rightUnique.size
    && [...leftUnique].every((key) => rightUnique.has(key));
  const leftCounts = new Map<string, number>();
  const rightCounts = new Map<string, number>();
  for (const key of leftKeys) leftCounts.set(key, (leftCounts.get(key) ?? 0) + 1);
  for (const key of rightKeys) rightCounts.set(key, (rightCounts.get(key) ?? 0) + 1);
  const pageMembershipMatches = leftCounts.size === rightCounts.size
    && [...leftCounts].every(([key, count]) => rightCounts.get(key) === count);
  const sharedUniqueKeyCount = [...leftUnique].filter((key) => rightUnique.has(key)).length;
  return {
    offset: left.offset,
    comparable: true,
    sourceTotalMatches: left.total === right.total,
    orderedKeysMatch: leftKeys.length === rightKeys.length && leftKeys.every((key, index) => key === rightKeys[index]),
    pageMembershipMatches,
    uniqueKeyMembershipMatches: membershipMatches,
    sharedUniqueKeyCount,
    firstOnlyUniqueKeyCount: leftUnique.size - sharedUniqueKeyCount,
    secondOnlyUniqueKeyCount: rightUnique.size - sharedUniqueKeyCount,
  };
}

export function analyzeMarketSourcePages(
  inputPages: MarketSourceDiagnosticPage[],
  expectedStoredCounts: Record<string, number> = {},
) {
  const pages: PageAnalysis[] = inputPages.map((page) => {
    const occurrences: NormalizedOccurrence[] = [];
    let normalizationRejectedCount = 0;
    const fingerprints = page.records.map(rawGovernmentRecordFingerprint);
    for (const record of page.records) {
      try {
        const normalized = normalizeGovernmentRecordForSync(record, page.date);
        occurrences.push({
          sourceRecordKey: normalized.sourceRecordKey,
          observationKey: normalized.observationKey,
          rawFingerprint: rawGovernmentRecordFingerprint(record),
          rawRecord: record,
          normalized,
        });
      } catch {
        normalizationRejectedCount += 1;
      }
    }
    const sourceRecordKeys = occurrences.map((item) => item.sourceRecordKey);
    return {
      scan: page.scan,
      date: page.date,
      offset: page.offset,
      total: page.total,
      returnedRecordCount: page.returnedRecordCount,
      rejectedRecordShapeCount: page.rejectedRecordShapeCount,
      recordObjectsAnalyzed: page.records.length,
      normalizationRejectedCount,
      normalizedRecordCount: occurrences.length,
      uniqueSourceRecordKeyCount: new Set(sourceRecordKeys).size,
      duplicateSourceRecordKeyOccurrences: sourceKeysDuplicateCount(sourceRecordKeys),
      exactRawDuplicateOccurrences: rawDuplicateCount(fingerprints),
      sourceRecordKeys,
      rawFingerprints: fingerprints,
      occurrences,
    };
  }).sort((left, right) => left.scan - right.scan
    || left.date.localeCompare(right.date)
    || left.offset - right.offset);

  const scans = [...new Set(pages.map((page) => page.scan))].map((scan) =>
    analyzePages(pages.filter((page) => page.scan === scan)));
  const dates = [...new Set(pages.map((page) => page.date))].sort();
  const dateResults = dates.map((date) => {
    const datePages = pages.filter((page) => page.date === date);
    const dateScans = [...new Set(datePages.map((page) => page.scan))].map((scan) =>
      analyzePages(datePages.filter((page) => page.scan === scan)));
    const firstScanPages = datePages.filter((page) => page.scan === 1);
    const secondScanPages = datePages.filter((page) => page.scan === 2);
    const secondByOffset = new Map(secondScanPages.map((page) => [page.offset, page]));
    const firstByOffset = new Map(firstScanPages.map((page) => [page.offset, page]));
    const offsets = [...new Set([...firstByOffset.keys(), ...secondByOffset.keys()])].sort((a, b) => a - b);
    const pageComparisons = offsets.map((offset) =>
      pageMembershipComparison(firstByOffset.get(offset), secondByOffset.get(offset)));
    const firstUniqueKeys = new Set(firstScanPages.flatMap((page) => page.sourceRecordKeys));
    const secondUniqueKeys = new Set(secondScanPages.flatMap((page) => page.sourceRecordKeys));
    const sharedUniqueKeys = [...firstUniqueKeys].filter((key) => secondUniqueKeys.has(key)).length;
    const firstScan = dateScans.find((scan) => scan.scan === 1);
    return {
      date,
      expectedPreviouslyStoredUniqueCount: expectedStoredCounts[date] ?? null,
      firstScanUniqueSourceRecordKeyCount: firstScan?.uniqueSourceRecordKeyCount ?? null,
      differenceFromPreviouslyStoredCount: firstScan && expectedStoredCounts[date] !== undefined
        ? firstScan.uniqueSourceRecordKeyCount - expectedStoredCounts[date]
        : null,
      scans: dateScans,
      paginationComparison: {
        comparablePageCount: pageComparisons.filter((page) => page.comparable).length,
        pagesWithChangedMembership: pageComparisons
          .filter((page) => page.comparable && !page.pageMembershipMatches).length,
        pagesWithChangedOrderOnly: pageComparisons
          .filter((page) => page.comparable && page.pageMembershipMatches && !page.orderedKeysMatch).length,
        pageComparisons,
        uniqueKeyUnionMatches: firstUniqueKeys.size === secondUniqueKeys.size
          && sharedUniqueKeys === firstUniqueKeys.size,
        firstScanUniqueKeyCount: firstUniqueKeys.size,
        secondScanUniqueKeyCount: secondUniqueKeys.size,
        sharedUniqueKeyCount: sharedUniqueKeys,
        firstOnlyUniqueKeyCount: firstUniqueKeys.size - sharedUniqueKeys,
        secondOnlyUniqueKeyCount: secondUniqueKeys.size - sharedUniqueKeys,
      },
    };
  });

  return {
    dates: dateResults,
    scans,
    identityInterpretation: {
      repeatedSourceRecordKeyRowsAreUpserted: true,
      observationKeyIncludesPricesOrUnit: false,
      sourceRecordKeyUniqueConstraintProtectsPriceVariants: true,
      note: 'Source keys use the production normalizer; observation keys represent dimensions and are not the database unique key.',
    },
  };
}

function sourceKeysDuplicateCount(keys: string[]): number {
  return keys.length - new Set(keys).size;
}

function rawDuplicateCount(fingerprints: string[]): number {
  return fingerprints.length - new Set(fingerprints).size;
}
