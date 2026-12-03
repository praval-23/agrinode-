import { Router, type Request, type Response } from 'express';
import { env } from '../config/env';
import { getMarketLocation } from '../data/marketLocations';
import {
  GovernmentMarketDataError,
  GovernmentMarketDataProvider,
  governmentDiagnosticError,
  type MarketRecordSort,
  sanitizeGovernmentDiagnosticText,
} from '../services/governmentMarketDataProvider';
import { MockMarketDataProvider } from '../services/marketDataProvider';
import { diversifyByCommodity, normalizeMarketDistrict, parseArrivalDate } from '../services/marketDiversification';
import { buildMarketHistory } from '../services/marketHistory';
import type { MarketPrice } from '../types/market';

const marketRouter = Router();
const mockProvider = new MockMarketDataProvider();
const governmentProvider = new GovernmentMarketDataProvider();
const governmentDataQuality = {
  latestGuaranteed: false,
  retrieval: 'arrival-date-descending-first-page',
  freshnessWindowDays: env.government.freshnessDays,
};

marketRouter.get('/history', async (request, response, next) => {
  try {
    const commodity = typeof request.query.commodity === 'string' ? request.query.commodity.trim() : '';
    const market = typeof request.query.market === 'string' ? request.query.market.trim() : undefined;
    const district = typeof request.query.district === 'string' ? request.query.district.trim() : undefined;
    const state = typeof request.query.state === 'string' ? request.query.state.trim() : undefined;
    const daysValue = typeof request.query.days === 'string' ? Number(request.query.days) : 7;
    if (!commodity || commodity.length > 100) { response.status(400).json({ error: 'commodity is required and must be at most 100 characters' }); return; }
    if (!state) { response.status(400).json({ error: 'state is required for location-safe history' }); return; }
    if (!Number.isInteger(daysValue) || daysValue < 1 || daysValue > 90) { response.status(400).json({ error: 'days must be an integer between 1 and 90' }); return; }

    if (env.marketDataProvider !== 'government') {
      response.json({ ...buildMarketHistory([], { commodity, market, days: daysValue, locationScope: 'none', source: 'mock' }), demand: null });
      return;
    }

    const normalizedState = state.toLowerCase();
    const normalizedDistrict = district ? normalizeMarketDistrict(district) : undefined;
    const normalizedMarket = market?.toLowerCase();
    const scopeMatches = (record: MarketPrice, scope: 'district' | 'state') => record.state.trim().toLowerCase() === normalizedState
      && (scope === 'state' || !normalizedDistrict || normalizeMarketDistrict(record.district) === normalizedDistrict)
      && (!normalizedMarket || record.market.trim().toLowerCase() === normalizedMarket);

    let records: MarketPrice[] = [];
    let locationScope: 'district' | 'state' = district ? 'district' : 'state';
    if (district) {
      records = (await governmentProvider.getHistoryRecords({ state, district, market }, 'district')).filter((record) => scopeMatches(record, 'district'));
      if (records.length === 0) {
        records = (await governmentProvider.getHistoryRecords({ state, market }, 'state')).filter((record) => scopeMatches(record, 'state'));
        locationScope = 'state';
      }
    } else {
      records = (await governmentProvider.getHistoryRecords({ state, market }, 'state')).filter((record) => scopeMatches(record, 'state'));
    }
    const history = buildMarketHistory(records, { commodity, market, days: daysValue, locationScope, source: 'government' });
    response.setHeader('X-Market-Data-Source', 'government');
    response.setHeader('X-Market-Data-Fallback', 'false');
    response.setHeader('X-Market-Data-Location-Scope', locationScope);
    response.json({ ...history, dataQuality: governmentDataQuality });
  } catch (error) {
    next(error);
  }
});

function locationSummary(location: { latitude?: number; longitude?: number; city?: string; district?: string; state?: string }) {
  return { latitude: location.latitude ?? null, longitude: location.longitude ?? null, city: location.city ?? null, district: location.district ?? null, state: location.state ?? null };
}

function logGovernmentRouteFailure(
  reason: string,
  filters: Record<string, string | undefined>,
  error?: unknown,
  details: Record<string, unknown> = {},
) {
  console.error('[market] government route diagnostic', {
    reason,
    requestedFilters: Object.fromEntries(Object.entries(filters)
      .filter((entry): entry is [string, string] => typeof entry[1] === 'string')
      .map(([field, value]) => [field, sanitizeGovernmentDiagnosticText(value)])),
    ...details,
    ...(error === undefined ? {} : governmentDiagnosticError(error)),
  });
}

function pageParameters(request: Request, response: Response, maxLimit = 100) {
  const limit = typeof request.query.limit === 'string' ? Number(request.query.limit) : 50;
  const offset = typeof request.query.offset === 'string' ? Number(request.query.offset) : 0;
  if (!Number.isInteger(limit) || limit < 1 || limit > maxLimit) {
    response.status(400).json({ error: `limit must be an integer between 1 and ${maxLimit}` });
    return undefined;
  }
  if (!Number.isSafeInteger(offset) || offset < 0 || offset > 10_000_000) {
    response.status(400).json({ error: 'offset must be a non-negative integer no greater than 10000000' });
    return undefined;
  }
  return { limit, offset };
}

function requestedMarketScope(request: Request, response: Response) {
  const scope = typeof request.query.scope === 'string' ? request.query.scope : 'state';
  if (scope !== 'nearby' && scope !== 'state' && scope !== 'india') {
    response.status(400).json({ error: 'scope must be nearby, state, or india' });
    return undefined;
  }
  const state = typeof request.query.state === 'string' ? request.query.state.trim() : '';
  if (scope !== 'india' && !state) {
    response.status(400).json({ error: 'state is required for nearby and state market scopes' });
    return undefined;
  }
  if (state.length > 100) {
    response.status(400).json({ error: 'state must be at most 100 characters' });
    return undefined;
  }
  return { scope, state: scope === 'india' ? undefined : state };
}

function optionalCoordinate(value: unknown): number | undefined {
  if (typeof value !== 'string' || !value.trim()) return undefined;
  const coordinate = Number(value);
  return Number.isFinite(coordinate) ? coordinate : undefined;
}

function marketDataUnavailable(response: Response, error?: unknown) {
  const errorClass = error instanceof GovernmentMarketDataError ? error.kind : 'request';
  response.setHeader('X-Market-Data-Source', 'unavailable');
  response.setHeader('X-Market-Data-Fallback', 'false');
  response.status(503).json({
    source: 'unavailable',
    fallback: false,
    availability: 'unavailable',
    error: 'Government market data is temporarily unavailable.',
    message: 'Government market data is temporarily unavailable.',
    errorClass,
  });
}

/** Records whose state must match before they may be shown for a state-scoped request. */
function stateScopeMatches(record: { state: string }, state?: string) {
  return !state || record.state.trim().toLowerCase() === state.trim().toLowerCase();
}

/** Records whose district must match (ignoring an "Urban" suffix) before they may be shown for a district-scoped request. */
function districtScopeMatches(record: { district: string }, district?: string) {
  if (!district) return true;
  return normalizeMarketDistrict(record.district) === normalizeMarketDistrict(district);
}

function isFreshRecord(record: MarketPrice): boolean {
  const arrival = parseArrivalDate(record.date);
  if (arrival === null) return false;
  const now = new Date();
  const today = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate());
  const ageDays = Math.floor((today - arrival) / 86_400_000);
  return ageDays >= 0 && ageDays <= env.government.freshnessDays;
}

marketRouter.get('/discovery', async (request, response) => {
  const page = pageParameters(request, response, 500);
  if (!page) return;
  const requestedScope = requestedMarketScope(request, response);
  if (!requestedScope) return;
  const search = typeof request.query.search === 'string' ? request.query.search.trim() : '';
  const exactLookup = request.query.exactLookup === 'true';
  if (search.length > 120) {
    response.status(400).json({ error: 'search must be at most 120 characters' });
    return;
  }
  const state = requestedScope.state;
  if (env.marketDataProvider !== 'government') {
    marketDataUnavailable(response);
    return;
  }

  try {
    const result = await governmentProvider.discoverCommodities({
      state,
      search,
      exactLookup,
      offset: page.offset,
      limit: page.limit,
      location: {
        city: typeof request.query.city === 'string' ? request.query.city.trim() : undefined,
        district: typeof request.query.district === 'string' ? request.query.district.trim() : undefined,
        latitude: optionalCoordinate(request.query.latitude),
        longitude: optionalCoordinate(request.query.longitude),
      },
    });
    response.setHeader('X-Market-Data-Source', 'government');
    response.setHeader('X-Market-Data-Fallback', 'false');
    response.json({ source: 'government', fallback: false, scope: requestedScope.scope, state: state ?? null, ...result });
  } catch (error) {
    logGovernmentRouteFailure('market_discovery_failed', { State: state, Search: search }, error, {
      scope: requestedScope.scope,
      offset: page.offset,
      limit: page.limit,
    });
    marketDataUnavailable(response, error);
  }
});

marketRouter.get('/records', async (request, response) => {
  const page = pageParameters(request, response);
  if (!page) return;
  const requestedScope = requestedMarketScope(request, response);
  if (!requestedScope) return;
  const commodity = typeof request.query.commodity === 'string' ? request.query.commodity.trim() : '';
  if (!commodity || commodity.length > 100) {
    response.status(400).json({ error: 'commodity is required and must be at most 100 characters' });
    return;
  }
  const sortValue = typeof request.query.sort === 'string' ? request.query.sort : 'latest';
  if (sortValue !== 'nearest' && sortValue !== 'latest' && sortValue !== 'highest' && sortValue !== 'lowest') {
    response.status(400).json({ error: 'sort must be nearest, latest, highest, or lowest' });
    return;
  }
  const recordSort: MarketRecordSort = sortValue;
  const search = typeof request.query.search === 'string' ? request.query.search.trim() : undefined;
  const market = typeof request.query.market === 'string' ? request.query.market.trim() : undefined;
  const district = typeof request.query.district === 'string' ? request.query.district.trim() : undefined;
  const districtHint = typeof request.query.districtHint === 'string' ? request.query.districtHint.trim() : undefined;
  const variety = typeof request.query.variety === 'string' ? request.query.variety.trim() : undefined;
  if ([search, market, district, districtHint, variety].some((value) => (value?.length ?? 0) > 120)) {
    response.status(400).json({ error: 'search and market filters must be at most 120 characters' });
    return;
  }
  if (env.marketDataProvider !== 'government') {
    marketDataUnavailable(response);
    return;
  }

  try {
    const result = await governmentProvider.getCommodityRecords({
      state: requestedScope.state,
      commodity,
      search,
      market,
      district,
      variety,
      sort: recordSort,
      offset: page.offset,
      limit: page.limit,
      location: {
        city: typeof request.query.city === 'string' ? request.query.city.trim() : undefined,
        district: districtHint,
        latitude: optionalCoordinate(request.query.latitude),
        longitude: optionalCoordinate(request.query.longitude),
      },
    });
    response.setHeader('X-Market-Data-Source', 'government');
    response.setHeader('X-Market-Data-Fallback', 'false');
    response.json({ source: 'government', fallback: false, scope: requestedScope.scope, state: requestedScope.state ?? null, commodity, ...result });
  } catch (error) {
    logGovernmentRouteFailure('market_record_discovery_failed', {
      State: requestedScope.state,
      Commodity: commodity,
      Search: search,
      Market: market,
      District: district,
      DistrictHint: districtHint,
      Variety: variety,
    }, error, { scope: requestedScope.scope, offset: page.offset, limit: page.limit, sort: sortValue });
    marketDataUnavailable(response, error);
  }
});

marketRouter.get('/prices', async (request, response, next) => {
  try {
    const provider = env.marketDataProvider === 'government' ? governmentProvider : mockProvider;
    const locationQuery = {
      latitude: typeof request.query.latitude === 'string' ? Number(request.query.latitude) : undefined,
      longitude: typeof request.query.longitude === 'string' ? Number(request.query.longitude) : undefined,
      city: typeof request.query.city === 'string' ? request.query.city.trim() : undefined,
      district: typeof request.query.district === 'string' ? request.query.district.trim() : undefined,
      state: typeof request.query.state === 'string' ? request.query.state.trim() : undefined,
      commodity: typeof request.query.commodity === 'string' ? request.query.commodity.trim() : undefined,
      market: typeof request.query.market === 'string' ? request.query.market.trim() : undefined,
    };
    const state = typeof request.query.state === 'string' ? request.query.state.trim().toLowerCase() : undefined;
    const requestedDistrict = typeof request.query.district === 'string' ? request.query.district.trim() : undefined;
    const city = typeof request.query.city === 'string' ? request.query.city.trim() : undefined;
    if (requestedDistrict && !state) {
      response.status(400).json({ error: 'state is required when district is provided for location-safe market data' });
      return;
    }
    const knownCity = city ? getMarketLocation(city) : undefined;
    const districtIsConsistent = !requestedDistrict || !knownCity || (
      knownCity.state.toLowerCase() === (locationQuery.state ?? '').toLowerCase()
      && normalizeMarketDistrict(knownCity.district) === normalizeMarketDistrict(requestedDistrict)
    );
    const district = districtIsConsistent ? requestedDistrict?.toLowerCase() : undefined;
    const market = typeof request.query.market === 'string' ? request.query.market.trim().toLowerCase() : undefined;
    const validatedLocationQuery = { ...locationQuery, district: districtIsConsistent ? locationQuery.district : undefined };
    const matchesFilters = (price: { state: string; district: string; market: string; commodity: string }) =>
      (!state || price.state.trim().toLowerCase() === state)
      && (!district || districtScopeMatches(price, district))
      && (!market || price.market.trim().toLowerCase() === market)
      && (!locationQuery.commodity || price.commodity.trim().toLowerCase() === locationQuery.commodity.toLowerCase());
    const developmentLogging = process.env.NODE_ENV !== 'production';
    if (developmentLogging) console.info('[market] requested location', locationSummary(validatedLocationQuery));
    try {
      if (env.marketDataProvider !== 'government') {
        const prices = (await provider.getPrices(validatedLocationQuery)).filter(matchesFilters);
        response.setHeader('X-Market-Data-Source', 'mock-fallback');
        response.setHeader('X-Market-Data-Fallback', 'true');
        response.setHeader('X-Market-Data-Location-Scope', 'none');
        response.json({ records: prices, source: 'mock-fallback', fallback: true, locationScope: 'none', location: locationSummary(validatedLocationQuery) });
        return;
      }

      // Government provider: always fetch with explicit location filters, then safety-filter
      // by the scope that produced the result. Never widen to an unfiltered fetch: showing
      // records from other states for a state-scoped request is the bug this route exists
      // to prevent.
      const requestedScope = validatedLocationQuery.district ? 'district' : validatedLocationQuery.state ? 'state' : 'none';
      const stateArg = validatedLocationQuery.state;
      const districtArg = validatedLocationQuery.district;
      let districtRecords: MarketPrice[] = [];
      let stateRecords: MarketPrice[] = [];
      let districtCandidateCount = 0;
      if (requestedScope === 'district') {
        let districtCandidates: MarketPrice[] = [];
        try {
          const rawDistrict = await governmentProvider.getPrices({
            state: stateArg,
            district: districtArg,
            commodity: validatedLocationQuery.commodity,
            market: validatedLocationQuery.market,
          }, { scope: 'district' });
          districtCandidates = rawDistrict.filter((record) => districtScopeMatches(record, district) && stateScopeMatches(record, state));
        } catch (error) {
          logGovernmentRouteFailure('district_request_failed_and_state_retry_will_be_attempted', {
            State: stateArg,
            District: districtArg,
            Commodity: validatedLocationQuery.commodity,
            Market: validatedLocationQuery.market,
          }, error, { requestedScope });
          if (!(error instanceof GovernmentMarketDataError)) throw error;
        }
        districtCandidateCount = districtCandidates.length;
        districtRecords = districtCandidates.filter(isFreshRecord);
        if (districtRecords.length === 0) {
          try {
            const rawState = await governmentProvider.getPrices({
              state: stateArg,
              commodity: validatedLocationQuery.commodity,
              market: validatedLocationQuery.market,
            }, { scope: 'state' });
            stateRecords = rawState.filter((record) => stateScopeMatches(record, state));
          } catch (error) {
            logGovernmentRouteFailure('state_retry_failed_after_district_request', {
              State: stateArg,
              Commodity: validatedLocationQuery.commodity,
              Market: validatedLocationQuery.market,
            }, error, {
              requestedScope,
              districtCandidateCount,
              freshDistrictRecordCount: districtRecords.length,
            });
            if (!(error instanceof GovernmentMarketDataError) || districtCandidates.length === 0) throw error;
            console.warn('[market] state retry unavailable; retaining district candidates', {
              reason: 'state_retry_failed_and_district_candidates_exist',
              districtCandidateCount,
              errorKind: error.kind,
            });
          }
          if (stateRecords.length === 0) districtRecords = districtCandidates;
        }
      } else if (requestedScope === 'state') {
        const rawState = await governmentProvider.getPrices({
          state: stateArg,
          commodity: validatedLocationQuery.commodity,
          market: validatedLocationQuery.market,
        }, { scope: 'state' });
        stateRecords = rawState.filter((record) => stateScopeMatches(record, state));
      } else {
        stateRecords = await governmentProvider.getPrices({ commodity: validatedLocationQuery.commodity, market: validatedLocationQuery.market });
      }
      if (requestedScope === 'district') {
        // Historical local rows are only shown when the statewide query has no usable records.
        if (stateRecords.length > 0) districtRecords = [];
      }
      const selection = diversifyByCommodity({
        districtRecords,
        stateRecords,
        city: validatedLocationQuery.city,
        district: districtArg,
      });
      const prices = selection.selected.map((record) => {
        const pool = record.locationScope === 'district' ? districtRecords : stateRecords;
        const history = buildMarketHistory(pool, { commodity: record.commodity, market: record.market, days: 7, locationScope: record.locationScope ?? 'none', source: 'government' });
        return {
          ...record,
          normalizedPricePerKg: history.currentPrice ?? record.normalizedPricePerKg,
          previousPricePerKg: history.previousPrice,
          changePercent: history.changePercent,
          trend: history.history.map((point) => point.price),
        };
      });
      const locationScope = districtRecords.length > 0 ? 'district' : stateRecords.length > 0 ? 'state' : 'none';
      if (developmentLogging) {
        console.info('[market] government location-filtered records', 'strategy', requestedScope);
        console.info('[market] diversification diagnostics', {
          totalDistrictRecords: selection.districtRecordCount,
          uniqueDistrictCommodities: selection.districtUniqueCommodities,
          totalStateRecords: selection.stateRecordCount,
          uniqueStateCommodities: selection.stateUniqueCommodities,
          finalUniqueCommodities: selection.selected.length,
          districtRecordCountSelected: selection.selected.filter((record) => record.locationScope === 'district').length,
          stateRecordCountSelected: selection.selected.filter((record) => record.locationScope === 'state').length,
          displayedCrops: selection.selected.map((record) => record.commodity),
        });
      }
      if (prices.length > 0) {
        response.setHeader('X-Market-Data-Source', 'government');
        response.setHeader('X-Market-Data-Fallback', 'false');
        response.setHeader('X-Market-Data-Location-Scope', locationScope);
        if (developmentLogging) console.info('[market] final source', 'government', 'final record count', prices.length, 'location scope', locationScope);
        response.json({
          records: prices,
          source: 'government',
          fallback: false,
          locationScope,
          location: locationSummary(validatedLocationQuery),
          dataQuality: governmentDataQuality,
        });
        return;
      }
      if (!env.marketDataFallbackEnabled) {
        logGovernmentRouteFailure('no_location_records_matched_and_mock_fallback_is_disabled', {
          State: stateArg,
          District: districtArg,
          Commodity: validatedLocationQuery.commodity,
          Market: validatedLocationQuery.market,
        }, undefined, {
          requestedScope,
          districtCandidateCount,
          freshDistrictRecordCount: districtRecords.length,
          stateRecordCount: stateRecords.length,
          selectedRecordCount: selection.selected.length,
          fallbackEnabled: false,
        });
        response.setHeader('X-Market-Data-Source', 'unavailable');
        response.setHeader('X-Market-Data-Fallback', 'false');
        response.setHeader('X-Market-Data-Location-Scope', 'none');
        response.setHeader('X-Market-Data-Error-Class', 'no_location_records');
        if (developmentLogging) console.info('[market] final source', 'government', 'final record count', 0, 'location scope', 'none');
        response.json({
          records: [],
          source: 'unavailable',
          fallback: false,
          availability: 'unavailable',
          message: 'No government market records matched this location.',
          locationScope: 'none',
          location: locationSummary(validatedLocationQuery),
          dataQuality: governmentDataQuality,
        });
        return;
      }
      logGovernmentRouteFailure('no_location_records_matched_mock_fallback_will_be_used', {
        State: stateArg,
        District: districtArg,
        Commodity: validatedLocationQuery.commodity,
        Market: validatedLocationQuery.market,
      }, undefined, {
        requestedScope,
        districtCandidateCount,
        freshDistrictRecordCount: districtRecords.length,
        stateRecordCount: stateRecords.length,
        selectedRecordCount: selection.selected.length,
        fallbackEnabled: true,
      });
      const fallback = (await mockProvider.getPrices()).filter(matchesFilters);
      response.setHeader('X-Market-Data-Source', 'mock-fallback');
      response.setHeader('X-Market-Data-Fallback', 'true');
      response.setHeader('X-Market-Data-Location-Scope', 'none');
      response.setHeader('X-Market-Data-Error-Class', 'no_location_records');
      if (developmentLogging) console.info('[market] final source', 'mock-fallback', 'final record count', fallback.length, 'location scope', 'none');
      response.json({
        records: fallback,
        source: 'mock-fallback',
        fallback: true,
        message: 'No matching government records were available; these are demo prices, not government prices.',
        locationScope: 'none',
        location: locationSummary(validatedLocationQuery),
      });
    } catch (error) {
      if (env.marketDataProvider !== 'government') throw error;
      const errorClass = error instanceof GovernmentMarketDataError ? error.kind : 'request';
      logGovernmentRouteFailure('government_provider_error_converted_to_unavailable_or_fallback', {
        State: validatedLocationQuery.state,
        District: validatedLocationQuery.district,
        City: validatedLocationQuery.city,
        Commodity: validatedLocationQuery.commodity,
        Market: validatedLocationQuery.market,
      }, error, { errorClass, fallbackEnabled: env.marketDataFallbackEnabled });
      if (!env.marketDataFallbackEnabled) {
        response.setHeader('X-Market-Data-Source', 'unavailable');
        response.setHeader('X-Market-Data-Fallback', 'false');
        response.setHeader('X-Market-Data-Error-Class', errorClass);
        response.status(503).json({
          records: [],
          source: 'unavailable',
          fallback: false,
          availability: 'unavailable',
          message: 'Government market data is temporarily unavailable.',
          locationScope: 'none',
          location: locationSummary(validatedLocationQuery),
          dataQuality: governmentDataQuality,
        });
        return;
      }
      const fallback = await mockProvider.getPrices();
      response.setHeader('X-Market-Data-Source', 'mock-fallback');
      response.setHeader('X-Market-Data-Fallback', 'true');
      response.setHeader('X-Market-Data-Location-Scope', 'none');
      response.setHeader('X-Market-Data-Error-Class', errorClass);
      const records = fallback.filter(matchesFilters);
      if (developmentLogging) console.info('[market] final source', 'mock-fallback', 'final record count', records.length, 'location scope', 'none');
      response.json({
        records,
        source: 'mock-fallback',
        fallback: true,
        message: `Government data unavailable (${errorClass}); demo prices are being shown instead.`,
        locationScope: 'none',
        location: locationSummary(validatedLocationQuery),
      });
    }
  } catch (error) {
    next(error);
  }
});

marketRouter.use((_request, response) => {
  response.status(404).json({ error: 'Market endpoint not found' });
});

export default marketRouter;