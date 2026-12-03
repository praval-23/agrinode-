import type { MarketPrice } from '@/types/market';
import { getApiResponse } from './apiClient';

export type MarketScope = 'nearby' | 'state' | 'india';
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
export type MarketCommodityEntry = {
  commodity: string;
  sampleCount: number;
  latestRecord: MarketPrice;
};
export type MarketDiscoveryResponse = {
  source: 'government' | 'unavailable';
  fallback: false;
  scope: MarketScope;
  state: string | null;
  commodities: MarketCommodityEntry[];
  pagination: { offset: number; limit: number; total: number; hasMore: boolean };
  discovery: MarketDiscoveryMetadata;
};
export type MarketRecordsResponse = {
  source: 'government' | 'unavailable';
  fallback: false;
  scope: MarketScope;
  state: string | null;
  commodity: string;
  records: MarketPrice[];
  pagination: { offset: number; limit: number; total: number; hasMore: boolean };
  discovery: MarketDiscoveryMetadata;
};
export type MarketDiscoveryQuery = {
  scope: MarketScope;
  state?: string;
  city?: string;
  district?: string;
  latitude?: number | null;
  longitude?: number | null;
  search?: string;
  exactLookup?: boolean;
  offset?: number;
  limit?: number;
};
export type MarketRecordsQuery = Omit<MarketDiscoveryQuery, 'district'> & {
  commodity: string;
  search?: string;
  market?: string;
  district?: string;
  districtHint?: string;
  variety?: string;
  sort?: 'nearest' | 'latest' | 'highest' | 'lowest';
};

const pendingRequests = new Map<string, Promise<unknown>>();
const DISCOVERY_TIMEOUT_MS = 120_000;

function requestKey(path: string, query: Record<string, string | number | undefined | null>) {
  return `${path}?${Object.entries(query).filter(([, value]) => value !== undefined && value !== null && value !== '')
    .map(([key, value]) => `${key}=${String(value)}`).join('&')}`;
}

function sharedRequest<T>(key: string, fetcher: () => Promise<T>): Promise<T> {
  const pending = pendingRequests.get(key) as Promise<T> | undefined;
  if (pending) return pending;
  const request = fetcher().finally(() => {
    if (pendingRequests.get(key) === request) pendingRequests.delete(key);
  });
  pendingRequests.set(key, request);
  return request;
}

function discoveryQuery(query: MarketDiscoveryQuery) {
  return {
    scope: query.scope,
    state: query.scope === 'india' ? undefined : query.state,
    city: query.city,
    district: query.district,
    latitude: query.latitude,
    longitude: query.longitude,
    search: query.search,
    exactLookup: query.exactLookup ? 'true' : undefined,
    offset: query.offset ?? 0,
    limit: query.limit ?? 100,
  };
}

export function getMarketDiscovery(query: MarketDiscoveryQuery): Promise<MarketDiscoveryResponse> {
  const params = discoveryQuery(query);
  const key = requestKey('/api/market/discovery', params);
  return sharedRequest(key, async () => {
    const response = await getApiResponse<MarketDiscoveryResponse>('/api/market/discovery', params, {
      timeoutMs: DISCOVERY_TIMEOUT_MS,
    });
    if (!response.data || !Array.isArray(response.data.commodities) || !response.data.discovery) {
      throw new Error('Backend returned an invalid market discovery response');
    }
    return response.data;
  });
}

export function getMarketRecords(query: MarketRecordsQuery): Promise<MarketRecordsResponse> {
  const params = {
    ...discoveryQuery({ ...query, district: query.districtHint }),
    commodity: query.commodity,
    search: query.search,
    market: query.market,
    district: query.district,
    districtHint: query.districtHint,
    variety: query.variety,
    sort: query.sort ?? 'latest',
  };
  const key = requestKey('/api/market/records', params);
  return sharedRequest(key, async () => {
    const response = await getApiResponse<MarketRecordsResponse>('/api/market/records', params, {
      timeoutMs: DISCOVERY_TIMEOUT_MS,
    });
    if (!response.data || !Array.isArray(response.data.records) || !response.data.discovery) {
      throw new Error('Backend returned an invalid market records response');
    }
    return response.data;
  });
}

export const INDIAN_STATES_AND_TERRITORIES = [
  'Andhra Pradesh',
  'Arunachal Pradesh',
  'Assam',
  'Bihar',
  'Chhattisgarh',
  'Goa',
  'Gujarat',
  'Haryana',
  'Himachal Pradesh',
  'Jharkhand',
  'Karnataka',
  'Kerala',
  'Madhya Pradesh',
  'Maharashtra',
  'Manipur',
  'Meghalaya',
  'Mizoram',
  'Nagaland',
  'Odisha',
  'Punjab',
  'Rajasthan',
  'Sikkim',
  'Tamil Nadu',
  'Telangana',
  'Tripura',
  'Uttar Pradesh',
  'Uttarakhand',
  'West Bengal',
  'Andaman and Nicobar Islands',
  'Chandigarh',
  'Dadra and Nagar Haveli and Daman and Diu',
  'Delhi',
  'Jammu and Kashmir',
  'Ladakh',
  'Lakshadweep',
  'Puducherry',
] as const;
