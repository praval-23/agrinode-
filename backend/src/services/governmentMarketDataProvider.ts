import { createHash } from 'node:crypto';
import { env } from '../config/env';
import type { MarketDataProvider, MarketPrice, MarketQuery, PriceUnit } from '../types/market';
import { parseArrivalDate } from './marketDiversification';

export type GovernmentRecord = Record<string, unknown>;
type GovernmentResponse = { total?: unknown; records?: unknown };
export type GovernmentPage = {
  total: number;
  records: GovernmentRecord[];
  returnedRecordCount: number;
  rejectedRecordShapeCount: number;
};

export type GovernmentSyncRecord = {
  commodity: string;
  market: string;
  district: string;
  state: string;
  variety: string;
  grade: string | null;
  reportingDate: string;
  minimumPrice: number;
  maximumPrice: number;
  modalPrice: number;
  originalUnit: string | null;
  sourceRecordId: string | null;
  sourceRecordKey: string;
  observationKey: string;
  marketCode: string | null;
  districtCode: string | null;
  stateCode: string | null;
  latitude: number | null;
  longitude: number | null;
};

export type MarketRecordSort = 'nearest' | 'latest' | 'highest' | 'lowest';
export type MarketDiscoveryMetadata = {
  complete: boolean;
  sourceTotalRecords: number;
  rawRecordsScanned: number;
  normalizedRecordsScanned: number;
  rejectedRecords: number;
  pagesFetched: number;
  pageErrors: number;
  pageSize: number;
  maxPages: number;
  strategy: 'complete_paginated_scan' | 'recent_date_sorted_page' | 'statewise_recent_sample' | 'exact_commodity_lookup';
  partialReason: string | null;
  discoveredAt: string;
  cacheAgeMs: number;
  stateCoverage: {
    queriedStates: string[];
    statesWithRecords: string[];
    failedStates: string[];
    totalStates: number;
    syncInProgress: boolean;
  };
};
type DatasetSnapshot = Omit<MarketDiscoveryMetadata, 'cacheAgeMs'> & {
  records: MarketPrice[];
  cachedAt: number;
};
type DatasetQuery = { state?: string; commodity?: string };
type MarketLocationHint = { city?: string; district?: string; latitude?: number; longitude?: number };

const cache = new Map<string, { expiresAt: number; promise: Promise<MarketPrice[]> }>();
const CACHE_TTL_MS = 5 * 60 * 1000;
const MAX_CACHE_ENTRIES = 100;
const datasetCache = new Map<string, { expiresAt: number; promise: Promise<DatasetSnapshot> }>();
const DISCOVERY_CACHE_TTL_MS = 15 * 60 * 1000;
const MAX_DISCOVERY_CACHE_ENTRIES = 48;
const DISCOVERY_CONCURRENCY = 2;
const DISCOVERY_MIN_INTERVAL_MS = 250;
const PILOT_MIN_INTERVAL_MS = 1_000;
const INDIA_BOOTSTRAP_STATES = ['Karnataka', 'Telangana'];
const INDIA_STATE_RETRY_DELAY_MS = 60_000;
const INDIAN_MARKET_STATES = [
  'Andhra Pradesh', 'Arunachal Pradesh', 'Assam', 'Bihar', 'Chhattisgarh', 'Goa',
  'Gujarat', 'Haryana', 'Himachal Pradesh', 'Jharkhand', 'Karnataka', 'Kerala',
  'Madhya Pradesh', 'Maharashtra', 'Manipur', 'Meghalaya', 'Mizoram', 'Nagaland',
  'Odisha', 'Punjab', 'Rajasthan', 'Sikkim', 'Tamil Nadu', 'Telangana', 'Tripura',
  'Uttar Pradesh', 'Uttarakhand', 'West Bengal', 'Andaman and Nicobar Islands',
  'Chandigarh', 'Dadra and Nagar Haveli and Daman and Diu', 'Delhi',
  'Jammu and Kashmir', 'Ladakh', 'Lakshadweep', 'Puducherry',
];
const stateSnapshots = new Map<string, DatasetSnapshot>();
const failedStateRetryAt = new Map<string, number>();
let indiaSyncPromise: Promise<void> | undefined;
let indiaSyncInProgress = false;
let indiaFailedStates: string[] = [];
let activeDiscoveryRequests = 0;
let nextDiscoveryRequestAt = 0;
let upstreamRateLimitUntil = 0;
let marketCacheGeneration = 0;
const discoveryRequestQueue: Array<() => void> = [];

function abortError(): DOMException {
  return new DOMException('The operation was aborted', 'AbortError');
}

function waitWithAbort(milliseconds: number, signal?: AbortSignal): Promise<void> {
  if (signal?.aborted) return Promise.reject(abortError());
  return new Promise<void>((resolve, reject) => {
    const timer = setTimeout(() => {
      signal?.removeEventListener('abort', onAbort);
      resolve();
    }, milliseconds);
    const onAbort = () => {
      clearTimeout(timer);
      signal?.removeEventListener('abort', onAbort);
      reject(abortError());
    };
    signal?.addEventListener('abort', onAbort, { once: true });
  });
}

async function withDiscoveryRequestSlot<T>(
  request: () => Promise<T>,
  signal?: AbortSignal,
  minIntervalMs = DISCOVERY_MIN_INTERVAL_MS,
): Promise<T> {
  if (signal?.aborted) throw abortError();
  if (activeDiscoveryRequests >= DISCOVERY_CONCURRENCY) {
    await new Promise<void>((resolve, reject) => {
      const release = () => {
        signal?.removeEventListener('abort', onAbort);
        resolve();
      };
      const onAbort = () => {
        const index = discoveryRequestQueue.indexOf(release);
        if (index >= 0) discoveryRequestQueue.splice(index, 1);
        signal?.removeEventListener('abort', onAbort);
        reject(abortError());
      };
      discoveryRequestQueue.push(release);
      signal?.addEventListener('abort', onAbort, { once: true });
    });
  }
  if (signal?.aborted) throw abortError();
  activeDiscoveryRequests += 1;
  try {
    while (true) {
      const availableAt = Math.max(nextDiscoveryRequestAt, upstreamRateLimitUntil);
      const waitMs = availableAt - Date.now();
      if (waitMs > 0) {
        await waitWithAbort(waitMs, signal);
        continue;
      }
      nextDiscoveryRequestAt = Date.now() + minIntervalMs;
      break;
    }
    return await request();
  } finally {
    activeDiscoveryRequests -= 1;
    discoveryRequestQueue.shift()?.();
  }
}

function normalizedCommodity(value: string): string {
  return value.trim().toLocaleLowerCase().replace(/[^a-z0-9]/g, '');
}

function exactCommodityFilter(value: string): string | undefined {
  const key = normalizedCommodity(value);
  const knownNames: Record<string, string> = {
    potato: 'Potato',
    sweetpotato: 'Sweet Potato',
    soybean: 'Soyabean',
    soyabean: 'Soyabean',
    peasdry: 'Peas(Dry)',
    drypeas: 'Peas(Dry)',
    tomato: 'Tomato',
    apple: 'Apple',
    carrot: 'Carrot',
    onion: 'Onion',
    rice: 'Rice',
  };
  return knownNames[key];
}

function commodityIdentity(value: string): string {
  return normalizedCommodity(exactCommodityFilter(value) ?? value);
}

function matchesSearch(record: MarketPrice, search?: string): boolean {
  const term = search?.trim().toLocaleLowerCase();
  if (!term) return true;
  return [record.commodity, record.market, record.district, record.state, record.variety]
    .some((value) => value.toLocaleLowerCase().includes(term));
}

function recordDistance(record: MarketPrice, location: MarketLocationHint): number | undefined {
  if (location.latitude === undefined || location.longitude === undefined
    || record.latitude === null || record.longitude === null) return undefined;
  const radians = Math.PI / 180;
  const latitudeDelta = (record.latitude - location.latitude) * radians;
  const longitudeDelta = (record.longitude - location.longitude) * radians;
  const a = Math.sin(latitudeDelta / 2) ** 2
    + Math.cos(location.latitude * radians) * Math.cos(record.latitude * radians) * Math.sin(longitudeDelta / 2) ** 2;
  return 6371 * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
}

function compareNearby(left: MarketPrice, right: MarketPrice, location: MarketLocationHint): number {
  const leftDistance = recordDistance(left, location) ?? Number.POSITIVE_INFINITY;
  const rightDistance = recordDistance(right, location) ?? Number.POSITIVE_INFINITY;
  if (leftDistance !== rightDistance) return leftDistance - rightDistance;
  const district = location.district?.trim().toLocaleLowerCase();
  if (district) {
    const leftLocal = left.district.toLocaleLowerCase() === district ? 0 : 1;
    const rightLocal = right.district.toLocaleLowerCase() === district ? 0 : 1;
    if (leftLocal !== rightLocal) return leftLocal - rightLocal;
  }
  const city = location.city?.trim().toLocaleLowerCase();
  if (city) {
    const leftLocal = left.market.toLocaleLowerCase().includes(city) ? 0 : 1;
    const rightLocal = right.market.toLocaleLowerCase().includes(city) ? 0 : 1;
    if (leftLocal !== rightLocal) return leftLocal - rightLocal;
  }
  return left.market.localeCompare(right.market);
}

function compareRecordSort(left: MarketPrice, right: MarketPrice, sort: MarketRecordSort, location: MarketLocationHint): number {
  if (sort === 'nearest') return compareNearby(left, right, location);
  if (sort === 'highest' || sort === 'lowest') {
    const leftUnit = left.sourceUnit ?? 'unit-unverified';
    const rightUnit = right.sourceUnit ?? 'unit-unverified';
    if (leftUnit !== rightUnit) return leftUnit.localeCompare(rightUnit);
    if (left.sourceUnit && right.sourceUnit && left.sourcePrice !== right.sourcePrice) {
      return sort === 'highest' ? right.sourcePrice - left.sourcePrice : left.sourcePrice - right.sourcePrice;
    }
  }
  return (parseArrivalDate(right.date) ?? 0) - (parseArrivalDate(left.date) ?? 0)
    || left.market.localeCompare(right.market);
}

export class GovernmentMarketDataError extends Error {
  public readonly retryAfterMs: number | null;

  constructor(
    public readonly kind: 'configuration' | 'timeout' | 'authentication' | 'rate_limit' | 'invalid_response' | 'request',
    message: string,
    options?: { cause?: unknown; retryAfterMs?: number | null },
  ) {
    super(message, options);
    this.name = 'GovernmentMarketDataError';
    this.retryAfterMs = options?.retryAfterMs ?? null;
  }
}

function parseRetryAfterMs(value: string | null, now = Date.now()): number | null {
  if (!value) return null;
  const trimmed = value.trim();
  if (/^\d+(?:\.\d+)?$/.test(trimmed)) {
    const milliseconds = Number(trimmed) * 1_000;
    if (!Number.isFinite(milliseconds)) return null;
    return Math.max(0, Math.min(Math.ceil(milliseconds), Number.MAX_SAFE_INTEGER - now));
  }
  const retryAt = Date.parse(trimmed);
  return Number.isFinite(retryAt) ? Math.max(0, retryAt - now) : null;
}

function retryDelayFromResponse(value: string | null): number {
  return parseRetryAfterMs(value) ?? 30_000;
}

export function sanitizeGovernmentDiagnosticText(value: string): string {
  let sanitized = value.replace(/[\r\n\t]+/g, ' ').trim();
  const apiKey = env.government.apiKey;
  if (apiKey) sanitized = sanitized.replace(new RegExp(apiKey.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'gi'), '[REDACTED]');
  sanitized = sanitized
    .replace(/\bBearer\s+\S+/gi, 'Bearer [REDACTED]')
    .replace(/((?:api[-_]?key|authorization|access[-_]?token|token|password)=)[^&\s]+/gi, '$1[REDACTED]')
    .replace(/https?:\/\/[^\s"'<>]+/gi, (candidate) => {
      try {
        const url = new URL(candidate);
        return `${url.protocol}//${url.hostname}${url.port ? `:${url.port}` : ''}${url.pathname}`;
      } catch {
        return '[REDACTED_URL]';
      }
    });
  return sanitized.slice(0, 500);
}

export function governmentDiagnosticError(error: unknown) {
  const causes: Array<{ name: string; code: string | null; message: string }> = [];
  let current: unknown = error;
  let depth = 0;
  while (current && typeof current === 'object' && depth < 5) {
    const item = current as { name?: unknown; code?: unknown; message?: unknown; cause?: unknown };
    const cause = item.cause;
    if (depth > 0) {
      causes.push({
        name: typeof item.name === 'string' ? sanitizeGovernmentDiagnosticText(item.name) : 'Error',
        code: typeof item.code === 'string' || typeof item.code === 'number' ? sanitizeGovernmentDiagnosticText(String(item.code)) : null,
        message: typeof item.message === 'string' ? sanitizeGovernmentDiagnosticText(item.message) : 'No error message',
      });
    }
    current = cause;
    depth += 1;
  }
  const root = error && typeof error === 'object'
    ? error as { name?: unknown; code?: unknown; message?: unknown }
    : undefined;
  const codes = [root?.code, ...causes.map((cause) => cause.code)].filter((code): code is string | number => typeof code === 'string' || typeof code === 'number');
  const messages = [root?.message, ...causes.map((cause) => cause.message)].filter((message): message is string => typeof message === 'string');
  const codeText = codes.map(String).join(' ').toUpperCase();
  const messageText = messages.join(' ').toLowerCase();
  let transportCategory: 'timeout' | 'dns' | 'tls' | 'connection' | null = null;
  if (codeText.includes('TIMEOUT') || error instanceof Error && (error.name === 'AbortError' || error.name === 'TimeoutError')
    || messageText.includes('timed out') || messageText.includes('timeout')) {
    transportCategory = 'timeout';
  } else if (/\b(ENOTFOUND|EAI_AGAIN|EAI_FAIL)\b/.test(codeText) || messageText.includes('getaddrinfo')) {
    transportCategory = 'dns';
  } else if (/TLS|CERT|SSL|UNABLE_TO_VERIFY/.test(codeText) || /tls|certificate|ssl handshake/.test(messageText)) {
    transportCategory = 'tls';
  } else if (/ECONN|SOCKET|UND_ERR_CONNECT/.test(codeText) || /connection|socket|network/.test(messageText)) {
    transportCategory = 'connection';
  }

  return {
    errorName: root && typeof root.name === 'string' ? sanitizeGovernmentDiagnosticText(root.name) : 'Error',
    errorCode: root && (typeof root.code === 'string' || typeof root.code === 'number')
      ? sanitizeGovernmentDiagnosticText(String(root.code))
      : null,
    errorMessage: root && typeof root.message === 'string' ? sanitizeGovernmentDiagnosticText(root.message) : sanitizeGovernmentDiagnosticText(String(error)),
    nestedErrorCause: causes,
    transportCategory,
  };
}

function requestDiagnostics(
  query: MarketQuery | undefined,
  scope: 'district' | 'state',
  arrivalDate?: string,
) {
  let apiHostname: string | null = null;
  let endpointPath: string | null = null;
  try {
    const baseUrl = new URL(env.government.apiBaseUrl);
    apiHostname = baseUrl.hostname;
    endpointPath = `${baseUrl.pathname.replace(/\/+$/, '')}/${encodeURIComponent(env.government.resourceId)}`;
  } catch {
    // The failed URL construction is logged by the request handler with the remaining safe context.
  }
  const filters: Record<string, string> = {};
  if (query?.state) filters.State = query.state;
  if (scope === 'district' && query?.district) filters.District = governmentDistrictName(query.district);
  if (query?.commodity) filters.Commodity = query.commodity;
  if (query?.market) filters.Market = query.market;
  if (arrivalDate) filters.Arrival_Date = arrivalDate;
  return {
    resourceId: sanitizeGovernmentDiagnosticText(env.government.resourceId),
    apiHostname: apiHostname ? sanitizeGovernmentDiagnosticText(apiHostname) : null,
    endpointPath: endpointPath ? sanitizeGovernmentDiagnosticText(endpointPath) : null,
    apiKeyConfigured: Boolean(env.government.apiKey),
    filters: Object.fromEntries(Object.entries(filters).map(([field, value]) => [field, sanitizeGovernmentDiagnosticText(value)])),
  };
}

function apiResponseDiagnostics(payload: unknown): { apiStatus: string | number | null; apiMessage: string | null } {
  if (!payload || typeof payload !== 'object' || Array.isArray(payload)) return { apiStatus: null, apiMessage: null };
  const response = payload as Record<string, unknown>;
  const status = response.status;
  const message = response.message;
  return {
    apiStatus: typeof status === 'string' || typeof status === 'number' ? sanitizeGovernmentDiagnosticText(String(status)) : null,
    apiMessage: typeof message === 'string' || typeof message === 'number' ? sanitizeGovernmentDiagnosticText(String(message)) : null,
  };
}

function normalizedKey(value: string): string {
  return value.toLowerCase().replace(/[^a-z0-9]/g, '');
}

function normalizedDistrict(value: string): string {
  const district = value.trim().toLowerCase().replace(/\s+urban$/, '');
  if (district === 'bangalore' || district === 'bengaluru') return 'bengaluru';
  return district;
}

export function governmentDistrictName(value: string): string {
  return normalizedDistrict(value) === 'bengaluru' ? 'Bangalore' : value.trim();
}

export function governmentDistrictMatches(left: string, right: string): boolean {
  return normalizedDistrict(left) === normalizedDistrict(right);
}

function requiredApiKey(): string {
  if (!env.government.apiKey) {
    throw new GovernmentMarketDataError('configuration', 'GOVERNMENT_API_KEY is required for the official OGD Data API');
  }
  return env.government.apiKey;
}

export function buildGovernmentRequestUrl(
  query: MarketQuery | undefined,
  scope: 'district' | 'state',
  limit = env.government.limit,
  offset = 0,
  sortByArrivalDate = false,
  arrivalDate?: string,
): string {
  if (!Number.isInteger(offset) || offset < 0 || offset > 10_000_000) {
    throw new GovernmentMarketDataError('request', 'Government API offset exceeds the supported result window');
  }
  if (arrivalDate !== undefined
    && (!/^\d{2}\/\d{2}\/\d{4}$/.test(arrivalDate) || parseArrivalDate(arrivalDate) === null)) {
    throw new GovernmentMarketDataError('request', 'Arrival_Date must be a valid DD/MM/YYYY date');
  }
  const url = new URL(`${env.government.apiBaseUrl}/${encodeURIComponent(env.government.resourceId)}`);
  const params = new URLSearchParams();
  params.set('api-key', requiredApiKey());
  params.set('format', 'json');
  params.set('limit', String(limit));
  params.set('offset', String(offset));
  if (query?.state) params.set('filters[State]', query.state);
  if (scope === 'district' && query?.district) {
    params.set('filters[District]', governmentDistrictName(query.district));
  }
  if (query?.commodity) params.set('filters[Commodity]', query.commodity);
  if (query?.market) params.set('filters[Market]', query.market);
  if (sortByArrivalDate) params.set('sort[Arrival_Date]', 'desc');
  if (arrivalDate) params.set('filters[Arrival_Date]', arrivalDate);
  url.search = params.toString();
  return url.toString();
}

function valueFor(record: GovernmentRecord, ...keys: string[]): unknown {
  for (const key of keys) {
    const wanted = normalizedKey(key);
    const found = Object.entries(record).find(([recordKey]) => normalizedKey(recordKey) === wanted)?.[1];
    if (found !== undefined) return found;
  }
  return undefined;
}

function readText(record: GovernmentRecord, ...keys: string[]): string | undefined {
  const value = valueFor(record, ...keys);
  return typeof value === 'string' && value.trim() ? value.trim() : undefined;
}

function readRequiredText(record: GovernmentRecord, field: string, ...keys: string[]): string {
  const value = readText(record, ...keys);
  if (!value) throw new GovernmentMarketDataError('invalid_response', `Government record is missing ${field}`);
  return value;
}

function readOptionalText(record: GovernmentRecord, ...keys: string[]): string | null {
  const value = valueFor(record, ...keys);
  if (typeof value === 'string' && value.trim()) return value.trim();
  if (typeof value === 'number' && Number.isFinite(value)) return String(value);
  return null;
}

function readPrice(record: GovernmentRecord, field: string, ...keys: string[]): number {
  const value = valueFor(record, ...keys);
  const price = typeof value === 'number'
    ? value
    : typeof value === 'string' && value.trim()
      ? Number(value.replace(/,/g, '').trim())
      : Number.NaN;
  if (!Number.isFinite(price) || price < 0) {
    throw new GovernmentMarketDataError('invalid_response', `Government record has an invalid ${field}`);
  }
  return price;
}

function readOptionalCoordinate(record: GovernmentRecord, field: string, ...keys: string[]): number | null {
  const value = valueFor(record, ...keys);
  if (value === undefined || value === null || value === '') return null;
  const coordinate = typeof value === 'number' ? value : Number(value);
  if (!Number.isFinite(coordinate)) return null;
  if (field === 'latitude' && (coordinate < -90 || coordinate > 90)) return null;
  if (field === 'longitude' && (coordinate < -180 || coordinate > 180)) return null;
  return coordinate;
}

function resolveSourceUnit(record: GovernmentRecord): PriceUnit | null {
  const rawUnit = readText(record, 'Unit', 'Price_Unit', 'Unit_of_Measurement') ?? env.government.priceUnit;
  if (!rawUnit) return null;
  const unit = rawUnit.toLowerCase().replace(/\s+/g, '');
  if (unit === 'kg' || unit === 'rs/kg' || unit === '₹/kg') return 'kg';
  if (unit === 'quintal' || unit === 'qtl' || unit === 'rs/quintal' || unit === '₹/quintal') return 'quintal';
  if (unit === 'tonne' || unit === 'ton' || unit === 'rs/tonne' || unit === '₹/tonne') return 'tonne';
  if (unit === '100kg' || unit === 'rs/100kg' || unit === '₹/100kg') return '100kg';
  throw new GovernmentMarketDataError('invalid_response', 'Government feed reported an unsupported price unit');
}

export function normalizeGovernmentPriceToKg(price: number, unit: PriceUnit): number {
  if (unit === 'kg') return price;
  if (unit === 'quintal' || unit === '100kg') return price / 100;
  if (unit === 'tonne') return price / 1000;
  throw new GovernmentMarketDataError('invalid_response', 'Cannot normalize unsupported price unit');
}

function isFreshDate(date: string): boolean {
  const arrival = parseArrivalDate(date);
  if (arrival === null) return false;
  const now = new Date();
  const today = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate());
  const ageDays = Math.floor((today - arrival) / 86_400_000);
  return ageDays >= 0 && ageDays <= env.government.freshnessDays;
}

function canonicalIdentityValue(field: string, value: unknown): unknown {
  if (value === null || value === undefined || typeof value === 'boolean' || typeof value === 'number') return value ?? null;
  if (typeof value === 'string') {
    const text = value.trim().replace(/\s+/g, ' ');
    const normalizedField = field.toLowerCase().replace(/[^a-z0-9]/g, '');
    if (normalizedField === 'minprice' || normalizedField === 'maxprice' || normalizedField === 'modalprice') {
      const numericValue = Number(text.replace(/,/g, ''));
      return Number.isFinite(numericValue) ? numericValue : text.toLowerCase();
    }
    if (normalizedField === 'arrivaldate' || normalizedField === 'date') {
      const date = parseArrivalDate(text);
      if (date !== null) return new Date(date).toISOString().slice(0, 10);
    }
    return text.normalize('NFC').toLowerCase();
  }
  if (Array.isArray(value)) return value.map((item) => canonicalIdentityValue(field, item));
  if (typeof value === 'object') {
    return Object.entries(value as Record<string, unknown>)
      .map(([key, nestedValue]) => [key.toLowerCase(), canonicalIdentityValue(key, nestedValue)] as const)
      .sort(([left], [right]) => left < right ? -1 : left > right ? 1 : 0);
  }
  return String(value);
}

function governmentRecordFingerprint(record: GovernmentRecord, dimensionsOnly = false): string {
  const observationDimensions = new Set([
    'state', 'statecode', 'district', 'districtcode', 'market', 'marketcode',
    'commodity', 'commoditycode', 'variety', 'grade', 'arrivaldate', 'date',
  ]);
  const fields = Object.entries(record)
    .map(([key, value]) => ({
      key: key.trim().toLowerCase().replace(/[^a-z0-9]/g, ''),
      value: canonicalIdentityValue(key, value),
    }))
    .filter(({ key }) => !dimensionsOnly || observationDimensions.has(key))
    .sort((left, right) => left.key < right.key ? -1 : left.key > right.key ? 1 : 0);
  return createHash('sha256')
    .update(`${env.government.resourceId}\n${JSON.stringify(fields)}`)
    .digest('hex');
}

function toMarketPrice(record: GovernmentRecord): MarketPrice {
  const date = readRequiredText(record, 'arrival date', 'Arrival_Date', 'Date');
  const arrivalDate = parseArrivalDate(date);
  if (arrivalDate === null) throw new GovernmentMarketDataError('invalid_response', 'Government record has an invalid arrival date');
  const today = new Date();
  if (arrivalDate > Date.UTC(today.getUTCFullYear(), today.getUTCMonth(), today.getUTCDate())) {
    throw new GovernmentMarketDataError('invalid_response', 'Government record has a future arrival date');
  }

  const sourcePrice = readPrice(record, 'modal price', 'Modal_Price');
  const minPrice = readPrice(record, 'minimum price', 'Min_Price');
  const maxPrice = readPrice(record, 'maximum price', 'Max_Price');
  if (minPrice > maxPrice) throw new GovernmentMarketDataError('invalid_response', 'Government record has an inverted price range');
  const sourceUnit = resolveSourceUnit(record);
  const normalizedPricePerKg = sourceUnit ? normalizeGovernmentPriceToKg(sourcePrice, sourceUnit) : null;
  const commodity = readRequiredText(record, 'commodity', 'Commodity');
  const market = readRequiredText(record, 'market', 'Market');
  const district = readRequiredText(record, 'district', 'District');
  const state = readRequiredText(record, 'state', 'State');
  const variety = readText(record, 'Variety') ?? 'Unknown';
  const grade = readText(record, 'Grade');
  const id = governmentRecordFingerprint(record);
  const observationKey = governmentRecordFingerprint(record, true);

  return {
    id,
    observationKey,
    name: commodity,
    category: 'Government market data',
    commodity,
    variety,
    grade,
    market,
    district,
    state,
    date,
    sourcePrice,
    sourceUnit,
    minPrice,
    maxPrice,
    minPricePerKg: sourceUnit ? normalizeGovernmentPriceToKg(minPrice, sourceUnit) : null,
    maxPricePerKg: sourceUnit ? normalizeGovernmentPriceToKg(maxPrice, sourceUnit) : null,
    modalPrice: sourcePrice,
    normalizedPricePerKg,
    previousPricePerKg: null,
    changePercent: null,
    trend: [],
    demand: null,
    source: 'Agmarknet',
    lastUpdated: new Date().toISOString(),
    freshness: isFreshDate(date) ? 'fresh' : 'historical',
    icon: commodity.slice(0, 2).toUpperCase(),
    latitude: readOptionalCoordinate(record, 'latitude', 'Latitude', 'Lat'),
    longitude: readOptionalCoordinate(record, 'longitude', 'Longitude', 'Lon', 'Lng'),
  };
}

function parseTotal(value: unknown): number {
  const total = typeof value === 'number' ? value : typeof value === 'string' ? Number(value.trim()) : Number.NaN;
  if (!Number.isSafeInteger(total) || total < 0) {
    throw new GovernmentMarketDataError('invalid_response', 'Government API response contained an invalid total');
  }
  return total;
}

export function clearGovernmentMarketCache(): void {
  cache.clear();
  datasetCache.clear();
  stateSnapshots.clear();
  failedStateRetryAt.clear();
  indiaFailedStates = [];
  marketCacheGeneration += 1;
  indiaSyncInProgress = false;
  indiaSyncPromise = undefined;
  upstreamRateLimitUntil = 0;
  nextDiscoveryRequestAt = 0;
}

export function normalizeGovernmentRecordForSync(
  record: GovernmentRecord,
  expectedReportingDate: string,
): GovernmentSyncRecord {
  const expectedDateEpoch = parseArrivalDate(expectedReportingDate);
  if (expectedDateEpoch === null
    || !/^\d{4}-\d{2}-\d{2}$/.test(expectedReportingDate)) {
    throw new GovernmentMarketDataError('request', 'Expected reporting date must be a valid ISO calendar date');
  }

  const sourceDate = readRequiredText(record, 'arrival date', 'Arrival_Date', 'Date');
  const sourceDateEpoch = parseArrivalDate(sourceDate);
  if (sourceDateEpoch === null
    || sourceDateEpoch !== expectedDateEpoch) {
    throw new GovernmentMarketDataError('invalid_response', 'Government record does not match the requested reporting date');
  }

  const state = readRequiredText(record, 'state', 'State');
  if (state.toLocaleLowerCase() !== 'karnataka') {
    throw new GovernmentMarketDataError('invalid_response', 'Government record is outside the Karnataka pilot scope');
  }

  const minimumPrice = readPrice(record, 'minimum price', 'Min_Price');
  const maximumPrice = readPrice(record, 'maximum price', 'Max_Price');
  const modalPrice = readPrice(record, 'modal price', 'Modal_Price');
  if (minimumPrice > maximumPrice) {
    throw new GovernmentMarketDataError('invalid_response', 'Government record has an inverted price range');
  }

  return {
    commodity: readRequiredText(record, 'commodity', 'Commodity'),
    market: readRequiredText(record, 'market', 'Market'),
    district: readRequiredText(record, 'district', 'District'),
    state,
    variety: readText(record, 'Variety') ?? 'Unknown',
    grade: readText(record, 'Grade') ?? null,
    reportingDate: new Date(sourceDateEpoch).toISOString().slice(0, 10),
    minimumPrice,
    maximumPrice,
    modalPrice,
    originalUnit: readOptionalText(record, 'Unit', 'Price_Unit', 'Unit_of_Measurement'),
    sourceRecordId: readOptionalText(record, 'Record_ID', 'Record_Id', 'RecordId', 'id'),
    sourceRecordKey: governmentRecordFingerprint(record),
    observationKey: governmentRecordFingerprint(record, true),
    marketCode: readOptionalText(record, 'Market_Code'),
    districtCode: readOptionalText(record, 'District_Code'),
    stateCode: readOptionalText(record, 'State_Code'),
    latitude: readOptionalCoordinate(record, 'latitude', 'Latitude', 'Lat'),
    longitude: readOptionalCoordinate(record, 'longitude', 'Longitude', 'Lon', 'Lng'),
  };
}

export class GovernmentMarketDataProvider implements MarketDataProvider {
  async getExactDatePage(
    reportingDate: string,
    offset: number,
    limit: number,
    signal?: AbortSignal,
  ): Promise<GovernmentPage> {
    if (!Number.isInteger(limit) || limit < 1 || limit > 1000) {
      throw new GovernmentMarketDataError('request', 'Government page limit must be between 1 and 1000');
    }
    return withDiscoveryRequestSlot(
      () => this.requestPage(
        { state: 'Karnataka' },
        'state',
        limit,
        offset,
        true,
        reportingDate,
        signal,
      ),
      signal,
      PILOT_MIN_INTERVAL_MS,
    );
  }

  async getHistoryRecords(query: MarketQuery, scope: 'district' | 'state'): Promise<MarketPrice[]> {
    return this.getPrices(query, { scope });
  }

  async discoverCommodities(input: {
    state?: string;
    search?: string;
    exactLookup?: boolean;
    offset: number;
    limit: number;
    location?: MarketLocationHint;
  }) {
    const search = input.search?.trim();
    const exactName = search
      ? input.exactLookup ? exactCommodityFilter(search) ?? search : exactCommodityFilter(search)
      : undefined;
    const snapshot = input.exactLookup && search
      ? await this.getDatasetSnapshot({ state: input.state, commodity: exactName ?? search })
      : input.state
        ? await this.getDatasetSnapshot({ state: input.state })
        : await this.getIndiaDatasetSnapshot();
    const groups = new Map<string, { commodity: string; sampleCount: number; latestRecord: MarketPrice }>();
    for (const record of snapshot.records) {
      if (exactName
        ? commodityIdentity(record.commodity) !== commodityIdentity(exactName)
        : !matchesSearch(record, search)) continue;
      const key = commodityIdentity(record.commodity);
      const current = groups.get(key);
      if (!current) {
        groups.set(key, { commodity: record.commodity, sampleCount: 1, latestRecord: record });
        continue;
      }
      current.sampleCount += 1;
      const currentDate = parseArrivalDate(current.latestRecord.date) ?? 0;
      const recordDate = parseArrivalDate(record.date) ?? 0;
      if (recordDate > currentDate
        || recordDate === currentDate && input.location
          && compareNearby(record, current.latestRecord, input.location) < 0) {
        current.latestRecord = record;
      }
    }

    const commodities = [...groups.values()].sort((left, right) => {
      if (input.location) {
        const nearbyOrder = compareNearby(left.latestRecord, right.latestRecord, input.location);
        if (nearbyOrder !== 0) return nearbyOrder;
      }
      return (parseArrivalDate(right.latestRecord.date) ?? 0) - (parseArrivalDate(left.latestRecord.date) ?? 0)
        || left.commodity.localeCompare(right.commodity);
    });
    const records = commodities.slice(input.offset, input.offset + input.limit);
    return {
      commodities: records,
      pagination: {
        offset: input.offset,
        limit: input.limit,
        total: commodities.length,
        hasMore: input.offset + records.length < commodities.length,
      },
      discovery: this.discoveryMetadata(snapshot),
    };
  }

  async getCommodityRecords(input: {
    state?: string;
    commodity: string;
    search?: string;
    market?: string;
    district?: string;
    variety?: string;
    sort: MarketRecordSort;
    offset: number;
    limit: number;
    location?: MarketLocationHint;
  }) {
    const snapshot = await this.getDatasetSnapshot({ state: input.state, commodity: input.commodity });
    const includes = (value: string, filter?: string) =>
      !filter || value.toLocaleLowerCase().includes(filter.trim().toLocaleLowerCase());
    const records = snapshot.records.filter((record) =>
      matchesSearch(record, input.search)
      && includes(record.market, input.market)
      && includes(record.district, input.district)
      && includes(record.variety, input.variety));
    records.sort((left, right) => compareRecordSort(left, right, input.sort, input.location ?? {}));
    const page = records.slice(input.offset, input.offset + input.limit).map((record) => {
      const distance = recordDistance(record, input.location ?? {});
      return distance === undefined ? record : { ...record, distanceKm: Math.round(distance) };
    });
    return {
      records: page,
      pagination: {
        offset: input.offset,
        limit: input.limit,
        total: records.length,
        hasMore: input.offset + page.length < records.length,
      },
      discovery: this.discoveryMetadata(snapshot),
    };
  }

  async getPrices(query?: MarketQuery, options?: { scope: 'district' | 'state' }): Promise<MarketPrice[]> {
    const scope = options?.scope ?? 'state';
    try {
      requiredApiKey();
    } catch (error) {
      const diagnostics = requestDiagnostics(query, scope);
      console.error('[market] government API request failed', {
        ...diagnostics,
        limit: env.government.limit,
        offset: 0,
        httpStatus: null,
        requestDurationMs: 0,
        apiStatus: null,
        apiMessage: null,
        totalRecords: null,
        returnedRecordCount: null,
        rejectedDuringNormalization: 0,
        reason: 'api_key_not_configured',
        ...governmentDiagnosticError(error),
      });
      throw error;
    }
    const cacheKey = JSON.stringify({
      resource: env.government.resourceId,
      scope,
      state: query?.state ?? '',
      district: query?.district ?? '',
      commodity: query?.commodity ?? '',
      market: query?.market ?? '',
      limit: env.government.limit,
      priceUnit: env.government.priceUnit ?? '',
    });
    const cached = cache.get(cacheKey);
    if (cached && cached.expiresAt > Date.now()) return cached.promise;

    const promise = this.fetchRecentRecords(query, scope);
    cache.delete(cacheKey);
    cache.set(cacheKey, { expiresAt: Date.now() + CACHE_TTL_MS, promise });
    while (cache.size > MAX_CACHE_ENTRIES) cache.delete(cache.keys().next().value!);
    try {
      return await promise;
    } catch (error) {
      if (cache.get(cacheKey)?.promise === promise) cache.delete(cacheKey);
      throw error;
    }
  }

  private async requestPage(
    query: MarketQuery | undefined,
    scope: 'district' | 'state',
    limit: number,
    offset: number,
    sortByArrivalDate = false,
    arrivalDate?: string,
    signal?: AbortSignal,
  ): Promise<GovernmentPage> {
    const startedAt = Date.now();
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), env.government.timeoutMs);
    const abortFromCaller = () => controller.abort();
    if (signal?.aborted) controller.abort();
    else signal?.addEventListener('abort', abortFromCaller, { once: true });
    const diagnostics = requestDiagnostics(query, scope, arrivalDate);
    let responseStatus: number | null = null;
    let apiStatus: string | number | null = null;
    let apiMessage: string | null = null;
    let totalRecords: number | null = null;
    let returnedRecordCount: number | null = null;
    let rejectedRecordShapeCount = 0;
    const logRequest = (result: 'success' | 'failure', reason?: string, error?: unknown) => {
      const log = result === 'success' ? console.info : console.error;
      log('[market] government API request', {
        ...diagnostics,
        limit,
        offset,
        httpStatus: responseStatus,
        requestDurationMs: Date.now() - startedAt,
        apiStatus,
        apiMessage,
        totalRecords,
        returnedRecordCount,
        rejectedRecordShapeCount,
        rejectedDuringNormalization: 0,
        result,
        reason: reason ?? null,
        ...(error === undefined ? {} : governmentDiagnosticError(error)),
      });
    };
    try {
      const requestUrl = buildGovernmentRequestUrl(query, scope, limit, offset, sortByArrivalDate, arrivalDate);
      const response = await fetch(requestUrl, { signal: controller.signal });
      responseStatus = response.status;
      if (!response.ok) {
        try {
          const errorPayload: unknown = await response.clone().json();
          ({ apiStatus, apiMessage } = apiResponseDiagnostics(errorPayload));
          if (errorPayload && typeof errorPayload === 'object' && !Array.isArray(errorPayload)) {
            const total = (errorPayload as GovernmentResponse).total;
            if (total !== undefined) totalRecords = parseTotal(total);
          }
        } catch {
          // Non-JSON HTTP error bodies are represented by their HTTP status and sanitized error below.
        }
      }
      if (response.status === 401 || response.status === 403) {
        throw new GovernmentMarketDataError('authentication', `Government API authentication failed (${response.status})`);
      }
      if (response.status === 429) {
        const retryAfterMs = retryDelayFromResponse(response.headers.get('retry-after'));
        upstreamRateLimitUntil = Math.max(
          upstreamRateLimitUntil,
          Date.now() + retryAfterMs,
        );
        throw new GovernmentMarketDataError(
          'rate_limit',
          `Government API rate limit exceeded; retry requested after ${retryAfterMs}ms`,
          { retryAfterMs },
        );
      }
      if (!response.ok) throw new GovernmentMarketDataError('request', `Government API request failed (${response.status})`);

      let payload: GovernmentResponse;
      try {
        const parsed: unknown = await response.json();
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw new Error('not an object');
        payload = parsed as GovernmentResponse;
        ({ apiStatus, apiMessage } = apiResponseDiagnostics(parsed));
      } catch (error) {
        throw new GovernmentMarketDataError('invalid_response', 'Government API returned invalid JSON', { cause: error });
      }
      if (!Array.isArray(payload.records)) {
        throw new GovernmentMarketDataError('invalid_response', 'Government API response did not contain a records array');
      }
      const total = parseTotal(payload.total);
      totalRecords = total;
      returnedRecordCount = payload.records.length;
      const records = payload.records.filter((record): record is GovernmentRecord =>
        Boolean(record) && typeof record === 'object' && !Array.isArray(record));
      rejectedRecordShapeCount = payload.records.length - records.length;
      logRequest('success');
      return { total, records, returnedRecordCount: payload.records.length, rejectedRecordShapeCount };
    } catch (error) {
      let reportedError = error;
      if (!(error instanceof GovernmentMarketDataError)) {
        if ((error instanceof Error && (error.name === 'AbortError' || error.name === 'TimeoutError'))
          || (error instanceof DOMException && error.name === 'AbortError')) {
          reportedError = new GovernmentMarketDataError('timeout', `Government API timed out after ${env.government.timeoutMs}ms`, { cause: error });
        } else {
          reportedError = new GovernmentMarketDataError('request', 'Government API connection failed', { cause: error });
        }
      }
      logRequest('failure', reportedError instanceof GovernmentMarketDataError ? reportedError.kind : 'request_failed', reportedError);
      throw reportedError;
    } finally {
      clearTimeout(timeout);
      signal?.removeEventListener('abort', abortFromCaller);
    }
  }

  private async fetchRecentRecords(query: MarketQuery | undefined, scope: 'district' | 'state'): Promise<MarketPrice[]> {
    const candidateLimit = env.government.limit;
    const page = await this.requestPage(query, scope, candidateLimit, 0, true);
    if (page.total === 0) {
      console.warn('[market] government provider returned no records', {
        ...requestDiagnostics(query, scope),
        reason: 'upstream_total_is_zero',
        totalRecords: page.total,
        returnedRecordCount: page.returnedRecordCount,
        rejectedDuringNormalization: page.rejectedRecordShapeCount,
      });
      return [];
    }

    const prices: MarketPrice[] = [];
    let skippedMalformed = page.rejectedRecordShapeCount;
    const normalizationRejections: Record<string, number> = {};
    for (const record of page.records) {
      try {
        prices.push(toMarketPrice(record));
      } catch (error) {
        skippedMalformed += 1;
        const reason = error instanceof GovernmentMarketDataError ? error.message : 'Unexpected normalization error';
        normalizationRejections[sanitizeGovernmentDiagnosticText(reason)] = (normalizationRejections[sanitizeGovernmentDiagnosticText(reason)] ?? 0) + 1;
      }
    }
    if (page.records.length > 0 && prices.length === 0) {
      const error = new GovernmentMarketDataError('invalid_response', 'Government API returned no valid market records');
      console.error('[market] government provider returned no records', {
        ...requestDiagnostics(query, scope),
        reason: 'all_candidate_records_rejected_during_normalization',
        candidateCount: page.records.length,
        totalRecords: page.total,
        returnedRecordCount: page.returnedRecordCount,
        rejectedDuringNormalization: skippedMalformed,
        normalizationRejections,
        ...governmentDiagnosticError(error),
      });
      throw error;
    }

    const unique = new Map<string, MarketPrice>();
    for (const price of prices) {
      const key = price.id;
      if (!unique.has(key)) unique.set(key, price);
    }
    const sorted = [...unique.values()].sort((left, right) =>
      (parseArrivalDate(right.date) ?? 0) - (parseArrivalDate(left.date) ?? 0));
    console.info('[market] government provider result', {
      ...requestDiagnostics(query, scope),
      reason: sorted.length > 0
        ? 'records_normalized'
        : page.returnedRecordCount === 0 && page.total > 0
          ? 'upstream_page_returned_no_records_with_nonzero_total'
          : 'no_records_after_normalization',
      offset: 0,
      limit: candidateLimit,
      totalRecords: page.total,
      returnedRecordCount: page.returnedRecordCount,
      candidateRecordCount: page.records.length,
      normalizedRecordCount: sorted.length,
      rejectedDuringNormalization: skippedMalformed,
      normalizationRejections,
      latestArrivalDate: sorted[0]?.date ?? null,
      latestGuaranteed: false,
      retrieval: 'arrival_date_descending_first_page',
      unitVerified: sorted.every((record) => record.sourceUnit !== null),
    });
    return sorted;
  }

  private discoveryMetadata(snapshot: DatasetSnapshot): MarketDiscoveryMetadata {
    return {
      complete: snapshot.complete,
      sourceTotalRecords: snapshot.sourceTotalRecords,
      rawRecordsScanned: snapshot.rawRecordsScanned,
      normalizedRecordsScanned: snapshot.normalizedRecordsScanned,
      rejectedRecords: snapshot.rejectedRecords,
      pagesFetched: snapshot.pagesFetched,
      pageErrors: snapshot.pageErrors,
      pageSize: snapshot.pageSize,
      maxPages: snapshot.maxPages,
      strategy: snapshot.strategy,
      partialReason: snapshot.partialReason,
      discoveredAt: snapshot.discoveredAt,
      cacheAgeMs: Math.max(0, Date.now() - snapshot.cachedAt),
      stateCoverage: snapshot.stateCoverage,
    };
  }

  private async getDatasetSnapshot(query: DatasetQuery): Promise<DatasetSnapshot> {
    const normalizedQuery = {
      state: query.state?.trim() || undefined,
      commodity: query.commodity?.trim() || undefined,
    };
    const cacheKey = JSON.stringify(normalizedQuery);
    const cached = datasetCache.get(cacheKey);
    if (cached && cached.expiresAt > Date.now()) return cached.promise;
    const stateSnapshot = normalizedQuery.state && !normalizedQuery.commodity
      ? stateSnapshots.get(normalizedQuery.state)
      : undefined;
    if (stateSnapshot && Date.now() - stateSnapshot.cachedAt < DISCOVERY_CACHE_TTL_MS) {
      return stateSnapshot;
    }

    const entry: { expiresAt: number; promise: Promise<DatasetSnapshot> } = {
      expiresAt: Date.now() + DISCOVERY_CACHE_TTL_MS,
      promise: this.scanDataset(normalizedQuery),
    };
    const generation = marketCacheGeneration;
    datasetCache.delete(cacheKey);
    datasetCache.set(cacheKey, entry);
    while (datasetCache.size > MAX_DISCOVERY_CACHE_ENTRIES) {
      datasetCache.delete(datasetCache.keys().next().value!);
    }
    try {
      const snapshot = await entry.promise;
      if (generation === marketCacheGeneration && normalizedQuery.state && !normalizedQuery.commodity) {
        stateSnapshots.set(normalizedQuery.state, snapshot);
      }
      if (snapshot.pageErrors > 0 && datasetCache.get(cacheKey) === entry) {
        datasetCache.delete(cacheKey);
      }
      return snapshot;
    } catch (error) {
      if (datasetCache.get(cacheKey) === entry) datasetCache.delete(cacheKey);
      throw error;
    }
  }

  private async getIndiaDatasetSnapshot(): Promise<DatasetSnapshot> {
    const missingBootstrapStates = INDIA_BOOTSTRAP_STATES.filter((state) => !stateSnapshots.has(state));
    if (missingBootstrapStates.length > 0) {
      const generation = marketCacheGeneration;
      await Promise.all(missingBootstrapStates.map((state) => this.loadIndiaState(state, generation)));
    }
    this.startIndiaSync();
    return this.aggregateIndiaSnapshots();
  }

  private async loadIndiaState(state: string, generation = marketCacheGeneration): Promise<void> {
    try {
      await this.getDatasetSnapshot({ state });
      if (generation !== marketCacheGeneration) return;
      failedStateRetryAt.delete(state);
      indiaFailedStates = indiaFailedStates.filter((failedState) => failedState !== state);
    } catch (error) {
      if (generation !== marketCacheGeneration) return;
      failedStateRetryAt.set(state, Date.now() + INDIA_STATE_RETRY_DELAY_MS);
      indiaFailedStates = [...new Set([...indiaFailedStates, state])];
      console.error('[market] state discovery failed', {
        state,
        ...governmentDiagnosticError(error),
      });
    }
  }

  private startIndiaSync(): void {
    if (indiaSyncPromise) return;
    const generation = marketCacheGeneration;
    const statesToRefresh = INDIAN_MARKET_STATES.filter((state) => {
      const snapshot = stateSnapshots.get(state);
      const retryAt = failedStateRetryAt.get(state) ?? 0;
      return (!snapshot || Date.now() - snapshot.cachedAt >= DISCOVERY_CACHE_TTL_MS)
        && retryAt <= Date.now();
    });
    if (statesToRefresh.length === 0) return;

    indiaSyncInProgress = true;
    const sync = async () => {
      let nextIndex = 0;
      const worker = async () => {
        while (generation === marketCacheGeneration && nextIndex < statesToRefresh.length) {
          const state = statesToRefresh[nextIndex];
          nextIndex += 1;
          await this.loadIndiaState(state, generation);
        }
      };
      await Promise.all(Array.from(
        { length: Math.min(DISCOVERY_CONCURRENCY, statesToRefresh.length) },
        worker,
      ));
      console.info('[market] nationwide state sync completed', {
        queriedStateCount: stateSnapshots.size,
        failedStates: [...indiaFailedStates],
        requestBudget: statesToRefresh.length,
      });
    };

    const promise = sync()
      .catch((error: unknown) => {
        console.error('[market] nationwide state sync failed', governmentDiagnosticError(error));
      })
      .finally(() => {
        if (generation === marketCacheGeneration) {
          indiaSyncInProgress = false;
          indiaSyncPromise = undefined;
        }
      });
    indiaSyncPromise = promise;
  }

  private aggregateIndiaSnapshots(): DatasetSnapshot {
    const snapshots = [...stateSnapshots.entries()];
    const recordsById = new Map<string, MarketPrice>();
    for (const [, snapshot] of snapshots) {
      for (const record of snapshot.records) {
        if (!recordsById.has(record.id)) recordsById.set(record.id, record);
      }
    }
    const records = [...recordsById.values()].sort((left, right) =>
      (parseArrivalDate(right.date) ?? 0) - (parseArrivalDate(left.date) ?? 0)
      || left.commodity.localeCompare(right.commodity));
    const queriedStates = snapshots.map(([state]) => state).sort((left, right) => left.localeCompare(right));
    const statesWithRecords = [...new Set(records.map((record) => record.state))]
      .sort((left, right) => left.localeCompare(right));
    const oldestSnapshot = snapshots.reduce<DatasetSnapshot | undefined>(
      (oldest, [, snapshot]) => !oldest || snapshot.cachedAt < oldest.cachedAt ? snapshot : oldest,
      undefined,
    );
    const newestDiscovery = snapshots.reduce<string | undefined>(
      (newest, [, snapshot]) => !newest || snapshot.discoveredAt > newest ? snapshot.discoveredAt : newest,
      undefined,
    );
    const rawRecordsScanned = snapshots.reduce((total, [, snapshot]) => total + snapshot.rawRecordsScanned, 0);
    const sourceTotalRecords = snapshots.reduce((total, [, snapshot]) => total + snapshot.sourceTotalRecords, 0);
    const rejectedRecords = snapshots.reduce((total, [, snapshot]) => total + snapshot.rejectedRecords, 0);
    const pagesFetched = snapshots.reduce((total, [, snapshot]) => total + snapshot.pagesFetched, 0);
    return {
      records,
      complete: false,
      sourceTotalRecords,
      rawRecordsScanned,
      normalizedRecordsScanned: records.length,
      rejectedRecords,
      pagesFetched,
      pageErrors: indiaFailedStates.length,
      pageSize: env.government.discoveryPageSize,
      maxPages: 1,
      strategy: 'statewise_recent_sample',
      partialReason: indiaSyncInProgress
        ? 'nationwide_state_sync_in_progress'
        : indiaFailedStates.length > 0
          ? 'one_or_more_states_failed'
          : 'recent_pages_do_not_cover_historical_dataset',
      discoveredAt: newestDiscovery ?? new Date().toISOString(),
      cachedAt: oldestSnapshot?.cachedAt ?? Date.now(),
      stateCoverage: {
        queriedStates,
        statesWithRecords,
        failedStates: [...indiaFailedStates],
        totalStates: INDIAN_MARKET_STATES.length,
        syncInProgress: indiaSyncInProgress,
      },
    };
  }

  private async scanDataset(query: DatasetQuery): Promise<DatasetSnapshot> {
    const pageSize = env.government.discoveryPageSize;
    const marketQuery: MarketQuery = query.state ? { state: query.state } : {};
    if (query.commodity) marketQuery.commodity = query.commodity;

    const page = await withDiscoveryRequestSlot(
      () => this.requestPage(marketQuery, 'state', pageSize, 0, true),
    );
    const normalizedRecords: MarketPrice[] = [];
    let rejectedRecords = page.rejectedRecordShapeCount;
    const normalizationRejections: Record<string, number> = {};

    for (const record of page.records) {
      try {
        normalizedRecords.push(toMarketPrice(record));
      } catch (error) {
        rejectedRecords += 1;
        const reason = error instanceof GovernmentMarketDataError ? error.message : 'Unexpected normalization error';
        const sanitizedReason = sanitizeGovernmentDiagnosticText(reason);
        normalizationRejections[sanitizedReason] = (normalizationRejections[sanitizedReason] ?? 0) + 1;
      }
    }

    const uniqueRecords = new Map<string, MarketPrice>();
    for (const record of normalizedRecords) {
      if (!uniqueRecords.has(record.id)) uniqueRecords.set(record.id, record);
    }
    const expectedRecordCount = Math.min(pageSize, page.total);
    const pageComplete = page.returnedRecordCount === expectedRecordCount;
    const complete = page.total === 0 || page.total <= pageSize && pageComplete;
    const statesWithRecords = [...new Set([...uniqueRecords.values()].map((record) => record.state))]
      .sort((left, right) => left.localeCompare(right));
    const snapshot: DatasetSnapshot = {
      records: [...uniqueRecords.values()],
      sourceTotalRecords: page.total,
      rawRecordsScanned: page.returnedRecordCount,
      normalizedRecordsScanned: uniqueRecords.size,
      rejectedRecords,
      pagesFetched: 1,
      pageErrors: 0,
      pageSize,
      maxPages: 1,
      complete,
      strategy: query.commodity ? 'exact_commodity_lookup' : 'recent_date_sorted_page',
      partialReason: complete ? null : pageComplete ? 'recent_page_budget_reached' : 'upstream_incomplete_page',
      discoveredAt: new Date().toISOString(),
      cachedAt: Date.now(),
      stateCoverage: {
        queriedStates: query.state ? [query.state] : [],
        statesWithRecords,
        failedStates: [],
        totalStates: query.state ? 1 : INDIAN_MARKET_STATES.length,
        syncInProgress: false,
      },
    };
    console.info('[market] government discovery result', {
      state: query.state ?? null,
      commodity: query.commodity ?? null,
      reason: complete
        ? page.total === 0
          ? 'upstream_dataset_empty'
          : uniqueRecords.size === 0
            ? 'no_valid_records_after_normalization'
            : 'all_matching_records_returned'
        : uniqueRecords.size === 0
          ? 'no_valid_records_in_recent_page'
          : snapshot.partialReason,
      sourceTotalRecords: page.total,
      rawRecordsScanned: page.returnedRecordCount,
      normalizedRecordsScanned: snapshot.normalizedRecordsScanned,
      rejectedRecords,
      normalizationRejections,
      pagesFetched: snapshot.pagesFetched,
      pageErrors: snapshot.pageErrors,
      complete,
      strategy: snapshot.strategy,
    });
    if (page.total > 0 && page.returnedRecordCount > 0 && uniqueRecords.size === 0) {
      throw new GovernmentMarketDataError('invalid_response', 'Government API returned no valid market records');
    }
    return snapshot;
  }

  async getPrice(id: string): Promise<MarketPrice | undefined> {
    return (await this.getPrices()).find((price) => price.id === id);
  }
}
