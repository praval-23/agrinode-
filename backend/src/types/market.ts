export type PriceUnit = 'kg' | 'quintal' | 'tonne' | '100kg' | 'bag';
export type Demand = 'High' | 'Medium' | 'Low';
export type MarketQuery = { latitude?: number; longitude?: number; city?: string; district?: string; state?: string; commodity?: string; market?: string };

export type MarketPrice = {
  id: string;
  observationKey?: string;
  name: string;
  category: string;
  commodity: string;
  variety: string;
  market: string;
  district: string;
  state: string;
  date: string;
  sourcePrice: number;
  sourceUnit: PriceUnit | null;
  minPrice: number;
  maxPrice: number;
  modalPrice: number;
  normalizedPricePerKg: number | null;
  previousPricePerKg: number | null;
  changePercent: number | null;
  trend: number[];
  demand: Demand | null;
  source: 'Mock' | 'Agmarknet';
  lastUpdated: string;
  icon: string;
  latitude: number | null;
  longitude: number | null;
  distanceKm?: number;
  /** How tightly this record matches the requested location: exact district, same state, or unscoped (mock). */
  locationScope?: 'district' | 'state' | 'none';
  freshness?: 'fresh' | 'historical';
  grade?: string;
  minPricePerKg?: number | null;
  maxPricePerKg?: number | null;
};

export type MarketHistoryPoint = { date: string; price: number };
export type MarketHistory = {
  commodity: string;
  market: string;
  currentPrice: number | null;
  previousPrice: number | null;
  change: number | null;
  changePercent: number | null;
  history: MarketHistoryPoint[];
  demand: null;
  source: 'government' | 'mock';
  locationScope: 'district' | 'state' | 'none';
};

export interface MarketDataProvider {
  getPrices(query?: MarketQuery): Promise<MarketPrice[]>;
  getPrice(id: string): Promise<MarketPrice | undefined>;
}