import { getDemoMarketLocation, getDemoMarketName } from '@/data/marketLocations';
import { marketCommodities } from '@/data/mockData';
import type { MarketDataProvider, MarketPrice } from '@/types/market';
import { calculateChangePercent, normalizePriceToKg } from '@/utils/priceConversion';
import type { MarketDiscoveryMetadata } from './marketDiscovery';
import { getApiResponse } from './apiClient';
import { demoUserLocation, type UserLocation } from './locationService';
const location={district:'Nizamabad',state:'Telangana'};
export class MockMarketDataProvider implements MarketDataProvider { async getPrices():Promise<MarketPrice[]> { return marketCommodities.map((item)=>{const current=normalizePriceToKg(item.sourcePrice,item.sourceUnit);const previous=current/(1+item.changePercent/100);const metadata=getDemoMarketLocation(item.id);const market=getDemoMarketName(item.id)??item.market;return {id:item.id,name:item.name,category:item.category,commodity:item.name,variety:'Grade A',market,district:metadata?.district??location.district,state:metadata?.state??location.state,date:'2026-09-09',sourcePrice:item.sourcePrice,sourceUnit:item.sourceUnit,minPrice:Math.round(item.sourcePrice*.91),maxPrice:Math.round(item.sourcePrice*1.08),modalPrice:item.sourcePrice,normalizedPricePerKg:current,previousPricePerKg:previous,changePercent:calculateChangePercent(current,previous),trend:item.trend,demand:item.demand,source:'Mock',lastUpdated:item.lastUpdated,icon:item.icon,latitude:metadata?.latitude??null,longitude:metadata?.longitude??null};});} async getPrice(id:string){return (await this.getPrices()).find(x=>x.id===id);} }
export type ApiMarketDataResult = {
  prices: MarketPrice[];
  source: 'government' | 'mock-fallback' | 'unavailable';
  fallback: boolean;
  locationScope?: 'district' | 'state' | 'none';
  location?: Record<string, unknown>;
  error?: string;
  dataQuality?: { latestGuaranteed: boolean; retrieval: string; freshnessWindowDays: number };
  discovery?: MarketDiscoveryMetadata;
};
export class ApiMarketDataProvider implements MarketDataProvider {
  async getPricesWithStatus(location?: UserLocation): Promise<ApiMarketDataResult> {
    const marketLocation = location ?? demoUserLocation;
    const response = await getApiResponse<{
      commodities?: Array<{ latestRecord: MarketPrice }>;
      source?: 'government' | 'unavailable';
      fallback?: false;
      scope?: 'nearby' | 'state' | 'india';
      state?: string | null;
      message?: string;
      discovery?: MarketDiscoveryMetadata;
    }>('/api/market/discovery', {
      scope: 'state',
      state: marketLocation.state,
      city: marketLocation.city,
      district: marketLocation.district ?? undefined,
      latitude: marketLocation.latitude,
      longitude: marketLocation.longitude,
      offset: 0,
      limit: 500,
    }, { timeoutMs: 120_000 });
    if (__DEV__) console.info('[location] statewide market discovery requested', { state: marketLocation.state, districtUsedAsPriorityOnly: marketLocation.district });
    if (!response.data || !Array.isArray(response.data.commodities) || !response.data.discovery) {
      throw new Error('Backend returned an invalid market discovery response');
    }
    return {
      prices: response.data.commodities.map((entry) => entry.latestRecord),
      source: response.data.source === 'government' ? 'government' : 'unavailable',
      fallback: false,
      locationScope: 'state',
      location: { state: response.data.state },
      error: response.data.message,
      discovery: response.data.discovery,
    };
  }

  async getPrices(): Promise<MarketPrice[]> {
    return (await this.getPricesWithStatus()).prices;
  }

  async getPrice(id: string) {
    return (await this.getPrices()).find((price) => price.id === id);
  }
}
/** Backend-only placeholder. Government APIs/API keys must not be called or embedded in the mobile app. */
export class GovernmentMarketDataProvider implements MarketDataProvider { async getPrices():Promise<MarketPrice[]>{throw new Error('Government market data requires a backend adapter and secure API configuration.');} async getPrice(id:string){return (await this.getPrices()).find(x=>x.id===id);} }
