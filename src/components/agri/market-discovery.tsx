import { useLocationSelection } from '@/context/LocationContext';
import { useMarketWatchlist } from '@/hooks/use-market-watchlist';
import {
  getMarketDiscovery,
  getMarketRecords,
  INDIAN_STATES_AND_TERRITORIES,
  type MarketCommodityEntry,
  type MarketDiscoveryResponse,
  type MarketRecordsResponse,
  type MarketScope,
} from '@/services/marketDiscovery';
import {
  MARKET_CATEGORIES,
  canonicalMarketCommodityName,
  marketCategoryForCommodity,
  type MarketCategory,
} from '@/services/marketCategories';
import { formatINR } from '@/services/pricingService';
import { colors } from '@/theme/colors';
import type { MarketPrice } from '@/types/market';
import { router, useLocalSearchParams } from 'expo-router';
import { useCallback, useEffect, useMemo, useState } from 'react';
import {
  ActivityIndicator,
  Modal,
  Pressable,
  RefreshControl,
  ScrollView,
  StyleSheet,
  Text,
  TextInput,
  View,
} from 'react-native';
import { AppIcon, BottomNavigation, Card, CropVisual } from './ui';

const scopes: Array<{ value: MarketScope; label: string }> = [
  { value: 'nearby', label: 'Nearby' },
  { value: 'state', label: 'My State' },
  { value: 'india', label: 'All India' },
];

const categoryColors: Record<Exclude<MarketCategory, 'All'>, string> = {
  Vegetables: '#3A8A53',
  Fruits: '#CE7546',
  Grains: '#B3872C',
  Pulses: '#789443',
  Spices: '#BC6540',
  Oilseeds: '#967343',
  'Commercial crops': '#547E76',
  Others: '#66756A',
};

function scopeLabel(scope: MarketScope, state: string) {
  if (scope === 'nearby') return `Nearby markets · ${state}`;
  if (scope === 'state') return state;
  return 'All India';
}

function discoveryDescription(discovery: MarketDiscoveryResponse['discovery']) {
  const cacheAge = discovery.cacheAgeMs < 60_000
    ? 'just refreshed'
    : `cached ${Math.floor(discovery.cacheAgeMs / 60_000)} min ago`;
  const coverage = discovery.strategy === 'exact_commodity_lookup'
    ? `${discovery.stateCoverage.statesWithRecords.length} states in returned records`
    : `${discovery.stateCoverage.queriedStates.length}/${discovery.stateCoverage.totalStates} state queries`;
  const failed = discovery.stateCoverage.failedStates.length
    ? ` · ${discovery.stateCoverage.failedStates.length} failed`
    : '';
  const syncing = discovery.stateCoverage.syncInProgress ? ' · background sync in progress' : '';
  const sampleStatus = discovery.complete ? 'Complete query' : 'Recent-first sample; historical coverage incomplete';
  return `${sampleStatus} · ${discovery.rawRecordsScanned.toLocaleString('en-IN')} records scanned · ${coverage}${failed}${syncing} · ${cacheAge}`;
}

function latestPrice(record: MarketPrice) {
  return record.sourceUnit
    ? `${formatINR(record.sourcePrice)} / ${record.sourceUnit}`
    : `${formatINR(record.sourcePrice)} · unit unverified`;
}

function SkeletonCard() {
  return (
    <Card style={styles.skeletonCard}>
      <View style={styles.skeletonHead}>
        <View style={styles.skeletonIcon} />
        <View style={styles.skeletonTextGroup}>
          <View style={[styles.skeletonLine, { width: '58%' }]} />
          <View style={[styles.skeletonLine, { width: '82%' }]} />
        </View>
      </View>
      <View style={[styles.skeletonLine, { width: '45%', height: 18 }]} />
      <View style={[styles.skeletonLine, { width: '72%' }]} />
    </Card>
  );
}

function ScopePicker({
  value,
  onChange,
}: {
  value: MarketScope;
  onChange: (scope: MarketScope) => void;
}) {
  return (
    <View style={styles.scopeRow}>
      {scopes.map((scope) => (
        <Pressable
          key={scope.value}
          accessibilityRole="button"
          accessibilityState={{ selected: value === scope.value }}
          onPress={() => onChange(scope.value)}
          style={[styles.scopeButton, value === scope.value && styles.scopeButtonActive]}
        >
          <Text style={[styles.scopeText, value === scope.value && styles.scopeTextActive]}>{scope.label}</Text>
        </Pressable>
      ))}
    </View>
  );
}

export function MarketDiscovery() {
  const { location } = useLocationSelection();
  const watchlist = useMarketWatchlist();
  const [scope, setScope] = useState<MarketScope>('state');
  const [selectedState, setSelectedState] = useState(location.state);
  const [statePickerVisible, setStatePickerVisible] = useState(false);
  const [stateSearch, setStateSearch] = useState('');
  const [searchText, setSearchText] = useState('');
  const [search, setSearch] = useState('');
  const [exactLookup, setExactLookup] = useState(false);
  const [category, setCategory] = useState<MarketCategory>('All');
  const [result, setResult] = useState<MarketDiscoveryResponse>();
  const [loading, setLoading] = useState(true);
  const [loadingMore, setLoadingMore] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const [error, setError] = useState<string>();
  const [retryCount, setRetryCount] = useState(0);

  useEffect(() => {
    setSelectedState(location.state);
  }, [location.state]);

  useEffect(() => {
    const timer = setTimeout(() => setSearch(searchText.trim()), 320);
    return () => clearTimeout(timer);
  }, [searchText]);

  const query = useMemo(() => ({
    scope,
    state: selectedState,
    city: location.city,
    district: location.district ?? undefined,
    latitude: location.latitude,
    longitude: location.longitude,
    search,
    exactLookup,
  }), [scope, selectedState, location.city, location.district, location.latitude, location.longitude, search, exactLookup]);

  const load = useCallback(async (isRefresh = false) => {
    if (isRefresh) setRefreshing(true);
    else setLoading(true);
    setError(undefined);
    setResult(undefined);
    try {
      const data = await getMarketDiscovery({ ...query, offset: 0, limit: 100 });
      setResult(data);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : 'Market discovery could not be loaded.');
    } finally {
      setLoading(false);
      setRefreshing(false);
    }
  }, [query]);

  useEffect(() => {
    void load();
  }, [load, retryCount]);

  const backgroundSyncing = result?.discovery.stateCoverage.syncInProgress === true;
  useEffect(() => {
    if (scope !== 'india' || !backgroundSyncing) return;
    let active = true;
    const timer = setInterval(() => {
      void getMarketDiscovery({ ...query, offset: 0, limit: 100 })
        .then((data) => { if (active) setResult(data); })
        .catch((reason) => {
          if (active) setError(reason instanceof Error ? reason.message : 'Market discovery could not be refreshed.');
        });
    }, 3000);
    return () => {
      active = false;
      clearInterval(timer);
    };
  }, [scope, query, backgroundSyncing]);

  const loadMore = async () => {
    if (!result?.pagination.hasMore || loadingMore) return;
    setLoadingMore(true);
    try {
      const next = await getMarketDiscovery({ ...query, offset: result.commodities.length, limit: result.pagination.limit });
      setResult((current) => current ? {
        ...next,
        commodities: [...current.commodities, ...next.commodities],
      } : next);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : 'More market results could not be loaded.');
    } finally {
      setLoadingMore(false);
    }
  };

  const visibleCommodities = useMemo(() => category === 'All'
    ? result?.commodities ?? []
    : (result?.commodities ?? []).filter((item) => marketCategoryForCommodity(item.commodity) === category),
  [category, result]);

  const filteredStates = useMemo(() => {
    const term = stateSearch.trim().toLocaleLowerCase();
    return INDIAN_STATES_AND_TERRITORIES.filter((state) => state.toLocaleLowerCase().includes(term));
  }, [stateSearch]);

  const openCommodity = (item: MarketCommodityEntry) => {
    router.push({
      pathname: '/farmer/market/[id]',
      params: {
        id: item.commodity,
        scope,
        state: selectedState,
        city: location.city,
        district: location.district ?? '',
        latitude: location.latitude?.toString() ?? '',
        longitude: location.longitude?.toString() ?? '',
      },
    });
  };

  return (
    <View style={styles.root}>
      <ScrollView
        contentInsetAdjustmentBehavior="automatic"
        contentContainerStyle={styles.page}
        showsVerticalScrollIndicator={false}
        refreshControl={<RefreshControl refreshing={refreshing} onRefresh={() => void load(true)} tintColor={colors.green} colors={[colors.green]} />}
      >
        <View style={styles.header}>
          <View style={styles.headerIcon}>
            <AppIcon name={{ ios: 'chart.bar.xaxis', android: 'query_stats', web: 'query_stats' }} size={22} color="white" />
          </View>
          <View style={styles.headerCopy}>
            <Text style={styles.eyebrow}>AGRI NODE · LIVE MARKET INTELLIGENCE</Text>
            <Text style={styles.title}>Market discovery</Text>
            <Text style={styles.subtitle}>Government-reported mandi prices and commodity records</Text>
          </View>
        </View>

        <ScopePicker value={scope} onChange={setScope} />

        {scope !== 'india' ? (
          <Pressable style={styles.statePicker} onPress={() => setStatePickerVisible(true)}>
            <View>
              <Text style={styles.stateLabel}>{scope === 'nearby' ? 'Nearby market region' : 'Market state'}</Text>
              <Text style={styles.stateValue}>{scopeLabel(scope, selectedState)}</Text>
            </View>
            <AppIcon name={{ ios: 'chevron.down', android: 'expand_more', web: 'expand_more' }} size={18} color={colors.green} />
          </Pressable>
        ) : null}

        <View style={styles.searchBox}>
          <AppIcon name={{ ios: 'magnifyingglass', android: 'search', web: 'search' }} size={19} color={colors.muted} />
          <TextInput
            accessibilityLabel="Search commodities, markets, districts, states, and varieties"
            value={searchText}
            onChangeText={(value) => {
              setExactLookup(false);
              setSearchText(value);
            }}
            placeholder="Search commodity, mandi, district, variety..."
            placeholderTextColor={colors.muted}
            returnKeyType="search"
            style={styles.searchInput}
          />
          {searchText ? (
            <Pressable accessibilityLabel="Clear search" onPress={() => { setExactLookup(false); setSearchText(''); }} hitSlop={10}>
              <AppIcon name={{ ios: 'xmark.circle.fill', android: 'cancel', web: 'cancel' }} size={19} color={colors.muted} />
            </Pressable>
          ) : null}
        </View>

        <ScrollView horizontal showsHorizontalScrollIndicator={false} contentContainerStyle={styles.categoryRow}>
          {MARKET_CATEGORIES.map((item) => {
            const active = category === item;
            return (
              <Pressable key={item} onPress={() => setCategory(item)} style={[styles.categoryChip, active && styles.categoryChipActive]}>
                <Text style={[styles.categoryText, active && styles.categoryTextActive]}>{item}</Text>
              </Pressable>
            );
          })}
        </ScrollView>
        {search && !exactLookup ? (
          <Pressable style={styles.exactLookupButton} onPress={() => setExactLookup(true)}>
            <Text style={styles.exactLookupText}>Look up “{canonicalMarketCommodityName(search)}” as an exact government commodity</Text>
          </Pressable>
        ) : null}

        {result?.discovery ? (
          <View style={[styles.discoveryNote, !result.discovery.complete && styles.discoveryNotePartial]}>
            <AppIcon
              name={result.discovery.complete
                ? { ios: 'checkmark.seal.fill', android: 'verified', web: 'verified' }
                : { ios: 'info.circle.fill', android: 'info', web: 'info' }}
              size={17}
              color={result.discovery.complete ? colors.green : colors.amber}
            />
            <Text style={styles.discoveryText}>{discoveryDescription(result.discovery)}</Text>
          </View>
        ) : null}

        {watchlist.error ? <Text style={styles.inlineError}>{watchlist.error}</Text> : null}
        {error ? (
          <Card style={styles.errorCard}>
            <Text style={styles.emptyTitle}>Market data could not be loaded</Text>
            <Text style={styles.emptyText}>{error}</Text>
            <Pressable style={styles.primaryButton} onPress={() => setRetryCount((count) => count + 1)}>
              <Text style={styles.primaryButtonText}>Retry</Text>
            </Pressable>
          </Card>
        ) : loading ? (
          <>
            <SkeletonCard />
            <SkeletonCard />
            <SkeletonCard />
          </>
        ) : visibleCommodities.length > 0 ? (
          <View style={styles.results}>
            <View style={styles.resultsHeading}>
              <Text style={styles.resultsTitle}>{visibleCommodities.length} commodities shown</Text>
              <Text style={styles.resultsScope}>{scopeLabel(scope, selectedState)}</Text>
            </View>
            {visibleCommodities.map((item) => {
              const record = item.latestRecord;
              const watched = watchlist.has(item.commodity);
              return (
                <Card key={item.commodity.toLocaleLowerCase()} style={styles.commodityCard}>
                  <Pressable accessibilityRole="button" onPress={() => openCommodity(item)} style={styles.commodityMain}>
                    <CropVisual crop={item.commodity} size={48} />
                    <View style={styles.commodityCopy}>
                      <View style={styles.commodityNameRow}>
                        <Text numberOfLines={1} style={styles.commodityName}>{item.commodity}</Text>
                        <View style={[styles.categoryDot, { backgroundColor: categoryColors[marketCategoryForCommodity(item.commodity)] }]} />
                      </View>
                      <Text numberOfLines={1} style={styles.marketName}>{record.market} · {record.district}, {record.state}</Text>
                      <Text style={styles.price}>{latestPrice(record)}</Text>
                      <Text style={styles.reported}>
                        Reported {record.date} · {record.freshness === 'fresh' ? 'Recent' : 'Historical'} · AGMARKNET
                      </Text>
                    </View>
                  </Pressable>
                  <View style={styles.cardSide}>
                    <Pressable
                      accessibilityRole="button"
                      accessibilityLabel={watched ? `Remove ${item.commodity} from watchlist` : `Add ${item.commodity} to watchlist`}
                      onPress={() => void watchlist.toggle(item.commodity)}
                      style={styles.watchButton}
                    >
                      <AppIcon
                        name={watched
                          ? { ios: 'bookmark.fill', android: 'bookmark', web: 'bookmark' }
                          : { ios: 'bookmark', android: 'bookmark_border', web: 'bookmark_border' }}
                        size={20}
                        color={watched ? colors.green : colors.muted}
                      />
                    </Pressable>
                    <Text style={styles.sampleCount}>{item.sampleCount} seen</Text>
                  </View>
                </Card>
              );
            })}
            {result?.pagination.hasMore ? (
              <Pressable onPress={() => void loadMore()} disabled={loadingMore} style={styles.moreButton}>
                {loadingMore ? <ActivityIndicator color={colors.green} /> : <Text style={styles.moreText}>Load more commodities</Text>}
              </Pressable>
            ) : null}
          </View>
        ) : (
          <Card style={styles.emptyCard}>
            <View style={styles.emptyIcon}>
              <AppIcon name={{ ios: 'leaf', android: 'eco', web: 'eco' }} size={27} color={colors.green} />
            </View>
            <Text style={styles.emptyTitle}>
              {result?.commodities.length && category !== 'All'
                ? `No ${category.toLocaleLowerCase()} commodities on this page`
                : search
                  ? 'No matching market records found'
                  : 'No commodities discovered in this scope'}
            </Text>
            <Text style={styles.emptyText}>
              {result?.commodities.length && category !== 'All' && result.pagination.hasMore
                ? 'More catalog results are available. Load the next page to find this category.'
                : result?.discovery.complete
                ? 'No government records matched these filters in the completed scan.'
                : 'The bounded government data scan may not include every commodity. Try another search or scope.'}
            </Text>
            {result?.pagination.hasMore ? (
              <Pressable onPress={() => void loadMore()} disabled={loadingMore} style={styles.moreButton}>
                {loadingMore ? <ActivityIndicator color={colors.green} /> : <Text style={styles.moreText}>Load more commodities</Text>}
              </Pressable>
            ) : null}
            {scope !== 'india' ? (
              <Pressable style={styles.primaryButton} onPress={() => setScope('india')}>
                <Text style={styles.primaryButtonText}>Search across India</Text>
              </Pressable>
            ) : null}
            <Pressable style={styles.retryTextButton} onPress={() => setRetryCount((count) => count + 1)}>
              <Text style={styles.retryText}>Refresh discovery</Text>
            </Pressable>
          </Card>
        )}
      </ScrollView>
      <BottomNavigation mode="farmer" active="Market" navigate={router.push} />

      <Modal visible={statePickerVisible} transparent animationType="fade" onRequestClose={() => setStatePickerVisible(false)}>
        <View style={styles.modalBackdrop}>
          <View style={styles.modalPanel}>
            <View style={styles.modalHeading}>
              <View>
                <Text style={styles.modalTitle}>Choose a market state</Text>
                <Text style={styles.modalHint}>Your saved farmer location will not change.</Text>
              </View>
              <Pressable accessibilityLabel="Close state selector" onPress={() => setStatePickerVisible(false)}>
                <AppIcon name={{ ios: 'xmark', android: 'close', web: 'close' }} size={22} color={colors.ink} />
              </Pressable>
            </View>
            <TextInput
              value={stateSearch}
              onChangeText={setStateSearch}
              placeholder="Find a state or union territory"
              placeholderTextColor={colors.muted}
              style={styles.stateSearch}
            />
            <ScrollView style={styles.stateList}>
              {filteredStates.map((state) => (
                <Pressable
                  key={state}
                  onPress={() => {
                    setSelectedState(state);
                    setStatePickerVisible(false);
                    setStateSearch('');
                  }}
                  style={[styles.stateOption, selectedState === state && styles.stateOptionActive]}
                >
                  <Text style={[styles.stateOptionText, selectedState === state && styles.stateOptionTextActive]}>{state}</Text>
                  {selectedState === state ? <AppIcon name={{ ios: 'checkmark', android: 'check', web: 'check' }} size={18} color={colors.green} /> : null}
                </Pressable>
              ))}
            </ScrollView>
          </View>
        </View>
      </Modal>
    </View>
  );
}

type RecordSort = 'nearest' | 'latest' | 'highest' | 'lowest';
const recordSorts: Array<{ value: RecordSort; label: string }> = [
  { value: 'nearest', label: 'Nearest' },
  { value: 'latest', label: 'Latest date' },
  { value: 'highest', label: 'Highest price' },
  { value: 'lowest', label: 'Lowest price' },
];

function sortParam(value: string | string[] | undefined): MarketScope {
  const candidate = Array.isArray(value) ? value[0] : value;
  return candidate === 'nearby' || candidate === 'india' ? candidate : 'state';
}

function formatCacheAge(milliseconds: number) {
  if (milliseconds < 60_000) return 'refreshed just now';
  return `cached ${Math.floor(milliseconds / 60_000)} min ago`;
}

export function MarketCommodityDetail() {
  const params = useLocalSearchParams<{
    id: string;
    scope?: string;
    state?: string;
    city?: string;
    district?: string;
    latitude?: string;
    longitude?: string;
  }>();
  const { location } = useLocationSelection();
  const watchlist = useMarketWatchlist();
  const commodity = Array.isArray(params.id) ? params.id[0] : params.id ?? '';
  const scope = sortParam(params.scope);
  const selectedState = params.state || location.state;
  const [searchText, setSearchText] = useState('');
  const [search, setSearch] = useState('');
  const [sort, setSort] = useState<RecordSort>('latest');
  const [result, setResult] = useState<MarketRecordsResponse>();
  const [records, setRecords] = useState<MarketPrice[]>([]);
  const [loading, setLoading] = useState(true);
  const [loadingMore, setLoadingMore] = useState(false);
  const [error, setError] = useState<string>();
  const [retryCount, setRetryCount] = useState(0);

  useEffect(() => {
    const timer = setTimeout(() => setSearch(searchText.trim()), 320);
    return () => clearTimeout(timer);
  }, [searchText]);

  const query = useMemo(() => ({
    scope,
    state: selectedState,
    city: params.city ?? location.city,
    districtHint: params.district ?? location.district ?? undefined,
    latitude: params.latitude ? Number(params.latitude) : location.latitude,
    longitude: params.longitude ? Number(params.longitude) : location.longitude,
    commodity,
    search,
    sort,
  }), [scope, selectedState, params.city, params.district, params.latitude, params.longitude, location.city, location.district, location.latitude, location.longitude, commodity, search, sort]);

  const load = useCallback(async () => {
    setLoading(true);
    setError(undefined);
    setRecords([]);
    try {
      const data = await getMarketRecords({ ...query, offset: 0, limit: 50 });
      setResult(data);
      setRecords(data.records);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : 'Market records could not be loaded.');
    } finally {
      setLoading(false);
    }
  }, [query]);

  useEffect(() => {
    if (commodity) void load();
  }, [commodity, load, retryCount]);

  const loadMore = async () => {
    if (!result?.pagination.hasMore || loadingMore) return;
    setLoadingMore(true);
    try {
      const next = await getMarketRecords({ ...query, offset: records.length, limit: result.pagination.limit });
      setResult(next);
      setRecords((current) => [...current, ...next.records]);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : 'More market records could not be loaded.');
    } finally {
      setLoadingMore(false);
    }
  };

  const watched = watchlist.has(commodity);
  return (
    <View style={styles.root}>
      <ScrollView contentContainerStyle={styles.detailPage} showsVerticalScrollIndicator={false}>
        <Pressable onPress={() => router.back()} style={styles.backButton}>
          <AppIcon name={{ ios: 'chevron.left', android: 'arrow_back', web: 'arrow_back' }} size={18} />
          <Text style={styles.backText}>Market discovery</Text>
        </Pressable>
        <View style={styles.detailHero}>
          <CropVisual crop={commodity} size={58} />
          <View style={styles.detailHeading}>
            <Text style={styles.title}>{commodity}</Text>
            <Text style={styles.subtitle}>{scopeLabel(scope, selectedState)} · Government market records</Text>
          </View>
          <Pressable
            accessibilityLabel={watched ? `Remove ${commodity} from watchlist` : `Add ${commodity} to watchlist`}
            onPress={() => void watchlist.toggle(commodity)}
            style={styles.watchButton}
          >
            <AppIcon
              name={watched
                ? { ios: 'bookmark.fill', android: 'bookmark', web: 'bookmark' }
                : { ios: 'bookmark', android: 'bookmark_border', web: 'bookmark_border' }}
              size={21}
              color={watched ? colors.green : colors.muted}
            />
          </Pressable>
        </View>
        <View style={styles.searchBox}>
          <AppIcon name={{ ios: 'magnifyingglass', android: 'search', web: 'search' }} size={19} color={colors.muted} />
          <TextInput
            value={searchText}
            onChangeText={setSearchText}
            placeholder="Filter market, district, variety..."
            placeholderTextColor={colors.muted}
            style={styles.searchInput}
          />
          {searchText ? (
            <Pressable accessibilityLabel="Clear search" onPress={() => setSearchText('')} hitSlop={10}>
              <AppIcon name={{ ios: 'xmark.circle.fill', android: 'cancel', web: 'cancel' }} size={19} color={colors.muted} />
            </Pressable>
          ) : null}
        </View>
        <ScrollView horizontal showsHorizontalScrollIndicator={false} contentContainerStyle={styles.categoryRow}>
          {recordSorts.map((item) => (
            <Pressable key={item.value} onPress={() => setSort(item.value)} style={[styles.categoryChip, sort === item.value && styles.categoryChipActive]}>
              <Text style={[styles.categoryText, sort === item.value && styles.categoryTextActive]}>{item.label}</Text>
            </Pressable>
          ))}
        </ScrollView>
        {sort === 'highest' || sort === 'lowest' ? (
          <Text style={styles.sortNote}>Price ordering stays within matching reported units; unverified and unlike units are not compared.</Text>
        ) : null}
        {result?.discovery ? (
          <View style={[styles.discoveryNote, !result.discovery.complete && styles.discoveryNotePartial]}>
            <Text style={styles.discoveryText}>
              {result.discovery.complete ? 'Complete record scan' : 'Partial record sample'} · {result.pagination.total} matched records · {formatCacheAge(result.discovery.cacheAgeMs)}
            </Text>
          </View>
        ) : null}
        {watchlist.error ? <Text style={styles.inlineError}>{watchlist.error}</Text> : null}
        {error ? (
          <Card style={styles.errorCard}>
            <Text style={styles.emptyTitle}>Market records could not be loaded</Text>
            <Text style={styles.emptyText}>{error}</Text>
            <Pressable style={styles.primaryButton} onPress={() => setRetryCount((count) => count + 1)}>
              <Text style={styles.primaryButtonText}>Retry</Text>
            </Pressable>
          </Card>
        ) : loading ? (
          <>
            <SkeletonCard />
            <SkeletonCard />
          </>
        ) : records.length ? (
          <View style={styles.results}>
            {records.map((record) => (
              <MarketRecordCard key={record.id} record={record} />
            ))}
            {result?.pagination.hasMore ? (
              <Pressable onPress={() => void loadMore()} disabled={loadingMore} style={styles.moreButton}>
                {loadingMore ? <ActivityIndicator color={colors.green} /> : <Text style={styles.moreText}>Load more market records</Text>}
              </Pressable>
            ) : null}
          </View>
        ) : (
          <Card style={styles.emptyCard}>
            <Text style={styles.emptyTitle}>No matching market records</Text>
            <Text style={styles.emptyText}>
              {result?.discovery.complete
                ? 'No records matched this commodity and filter.'
                : 'This bounded scan found no matching records; additional records may exist outside the sampled pages.'}
            </Text>
            {scope !== 'india' ? (
              <Pressable
                style={styles.primaryButton}
                onPress={() => router.replace({
                  pathname: '/farmer/market/[id]',
                  params: { ...params, scope: 'india', state: '' },
                })}
              >
                <Text style={styles.primaryButtonText}>Search this commodity across India</Text>
              </Pressable>
            ) : null}
          </Card>
        )}
      </ScrollView>
      <BottomNavigation mode="farmer" active="Market" navigate={router.push} />
    </View>
  );
}

function MarketRecordCard({ record }: { record: MarketPrice }) {
  return (
    <Card style={styles.recordCard}>
      <View style={styles.recordHead}>
        <View style={styles.recordIcon}>
          <AppIcon name={{ ios: 'building.2.fill', android: 'storefront', web: 'storefront' }} size={19} color={colors.green} />
        </View>
        <View style={styles.recordCopy}>
          <Text style={styles.recordMarket}>{record.market}</Text>
          <Text style={styles.marketName}>{record.district}, {record.state}</Text>
        </View>
        {record.distanceKm !== undefined ? <Text style={styles.distance}>{record.distanceKm} km</Text> : null}
      </View>
      <View style={styles.recordBottom}>
        <View>
          <Text style={styles.recordPrice}>{latestPrice(record)}</Text>
          <Text style={styles.marketName}>Variety: {record.variety || 'Not reported'}{record.grade ? ` · Grade ${record.grade}` : ''}</Text>
        </View>
        <View style={styles.recordDate}>
          <Text style={styles.recordDateLabel}>REPORTED</Text>
          <Text style={styles.recordDateValue}>{record.date}</Text>
        </View>
      </View>
      <View style={styles.sourceRow}>
        <View style={styles.sourceDot} />
        <Text style={styles.sourceLabel}>AGMARKNET government data</Text>
        <Text style={styles.freshness}>{record.freshness === 'fresh' ? 'Recent report' : 'Historical report'}</Text>
      </View>
    </Card>
  );
}

const styles = StyleSheet.create({
  root: { flex: 1, backgroundColor: colors.cream },
  page: { padding: 18, gap: 14, paddingBottom: 28, maxWidth: 880, width: '100%', alignSelf: 'center' },
  detailPage: { padding: 18, gap: 14, paddingBottom: 28, maxWidth: 880, width: '100%', alignSelf: 'center' },
  header: { flexDirection: 'row', alignItems: 'center', gap: 13, paddingVertical: 5 },
  headerIcon: { width: 52, height: 52, borderRadius: 18, backgroundColor: colors.green, alignItems: 'center', justifyContent: 'center' },
  headerCopy: { flex: 1, minWidth: 0 },
  eyebrow: { color: colors.greenBright, fontSize: 9, fontWeight: '900', letterSpacing: 1 },
  title: { color: colors.ink, fontSize: 27, fontWeight: '900', letterSpacing: -0.5 },
  subtitle: { color: colors.muted, fontSize: 12, marginTop: 2 },
  scopeRow: { flexDirection: 'row', backgroundColor: '#E8EEE8', padding: 4, borderRadius: 14, gap: 4 },
  scopeButton: { flex: 1, alignItems: 'center', justifyContent: 'center', minHeight: 40, borderRadius: 11, paddingHorizontal: 8 },
  scopeButtonActive: { backgroundColor: colors.green, boxShadow: '0 2px 6px rgba(21,91,58,0.2)', elevation: 2 },
  scopeText: { color: colors.muted, fontSize: 12, fontWeight: '800' },
  scopeTextActive: { color: 'white' },
  statePicker: { borderWidth: 1, borderColor: colors.line, backgroundColor: colors.card, borderRadius: 14, padding: 12, flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between' },
  stateLabel: { color: colors.muted, fontSize: 10, fontWeight: '700' },
  stateValue: { color: colors.ink, fontSize: 14, fontWeight: '900', marginTop: 2 },
  searchBox: { minHeight: 52, backgroundColor: colors.card, borderRadius: 15, paddingHorizontal: 14, flexDirection: 'row', alignItems: 'center', gap: 10, borderWidth: 1, borderColor: colors.line },
  searchInput: { flex: 1, minWidth: 0, color: colors.ink, fontSize: 14, paddingVertical: 11, outlineStyle: 'none' } as object,
  categoryRow: { gap: 8, paddingRight: 12 },
  categoryChip: { paddingHorizontal: 14, paddingVertical: 9, borderRadius: 99, backgroundColor: colors.card, borderWidth: 1, borderColor: colors.line },
  categoryChipActive: { backgroundColor: colors.green, borderColor: colors.green },
  categoryText: { color: colors.muted, fontSize: 12, fontWeight: '800' },
  categoryTextActive: { color: 'white' },
  exactLookupButton: { alignSelf: 'flex-start', borderRadius: 10, paddingHorizontal: 12, paddingVertical: 8, backgroundColor: colors.mint },
  exactLookupText: { color: colors.green, fontSize: 11, fontWeight: '800' },
  discoveryNote: { backgroundColor: colors.mint, borderRadius: 11, padding: 10, flexDirection: 'row', alignItems: 'center', gap: 8 },
  discoveryNotePartial: { backgroundColor: '#FFF5DF' },
  discoveryText: { flex: 1, color: colors.ink, fontSize: 11, lineHeight: 16 },
  results: { gap: 10 },
  resultsHeading: { flexDirection: 'row', justifyContent: 'space-between', alignItems: 'baseline', gap: 10 },
  resultsTitle: { color: colors.ink, fontSize: 16, fontWeight: '900' },
  resultsScope: { color: colors.muted, fontSize: 11, flexShrink: 1, textAlign: 'right' },
  commodityCard: { flexDirection: 'row', alignItems: 'center', gap: 8, padding: 12 },
  commodityMain: { flex: 1, minWidth: 0, flexDirection: 'row', alignItems: 'center', gap: 11 },
  commodityCopy: { flex: 1, minWidth: 0, gap: 3 },
  commodityNameRow: { flexDirection: 'row', alignItems: 'center', gap: 7 },
  commodityName: { flexShrink: 1, color: colors.ink, fontSize: 16, fontWeight: '900' },
  categoryDot: { width: 7, height: 7, borderRadius: 4 },
  marketName: { color: colors.muted, fontSize: 11 },
  price: { color: colors.green, fontSize: 14, fontWeight: '900', marginTop: 2 },
  reported: { color: colors.muted, fontSize: 10 },
  cardSide: { alignItems: 'center', justifyContent: 'center', gap: 1 },
  watchButton: { width: 38, height: 38, borderRadius: 13, alignItems: 'center', justifyContent: 'center', backgroundColor: '#F3F7F2' },
  sampleCount: { color: colors.muted, fontSize: 9 },
  moreButton: { minHeight: 46, justifyContent: 'center', alignItems: 'center', borderRadius: 13, borderWidth: 1, borderColor: colors.green, backgroundColor: colors.card },
  moreText: { color: colors.green, fontSize: 13, fontWeight: '900' },
  emptyCard: { alignItems: 'center', padding: 22, gap: 9 },
  emptyIcon: { width: 54, height: 54, borderRadius: 18, backgroundColor: colors.mint, alignItems: 'center', justifyContent: 'center' },
  emptyTitle: { color: colors.ink, fontSize: 16, fontWeight: '900', textAlign: 'center' },
  emptyText: { color: colors.muted, fontSize: 13, lineHeight: 19, textAlign: 'center' },
  primaryButton: { backgroundColor: colors.green, borderRadius: 12, paddingVertical: 11, paddingHorizontal: 16, marginTop: 5 },
  primaryButtonText: { color: 'white', fontSize: 12, fontWeight: '900', textAlign: 'center' },
  retryTextButton: { padding: 8 },
  retryText: { color: colors.green, fontSize: 12, fontWeight: '800' },
  errorCard: { alignItems: 'center', padding: 20, gap: 8 },
  inlineError: { color: colors.red, fontSize: 11 },
  skeletonCard: { gap: 13, padding: 14 },
  skeletonHead: { flexDirection: 'row', alignItems: 'center', gap: 11 },
  skeletonIcon: { height: 46, width: 46, borderRadius: 15, backgroundColor: '#E9EFE9' },
  skeletonTextGroup: { flex: 1, gap: 7 },
  skeletonLine: { height: 10, borderRadius: 8, backgroundColor: '#E9EFE9' },
  modalBackdrop: { flex: 1, backgroundColor: 'rgba(20,35,26,0.45)', justifyContent: 'center', padding: 18 },
  modalPanel: { maxHeight: '82%', backgroundColor: colors.cream, borderRadius: 20, padding: 17, gap: 12 },
  modalHeading: { flexDirection: 'row', justifyContent: 'space-between', alignItems: 'center', gap: 12 },
  modalTitle: { color: colors.ink, fontSize: 18, fontWeight: '900' },
  modalHint: { color: colors.muted, fontSize: 11, marginTop: 3 },
  stateSearch: { backgroundColor: colors.card, borderRadius: 12, borderWidth: 1, borderColor: colors.line, paddingHorizontal: 12, paddingVertical: 11, color: colors.ink },
  stateList: { maxHeight: 470 },
  stateOption: { minHeight: 44, paddingHorizontal: 10, borderBottomWidth: 1, borderBottomColor: colors.line, flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between' },
  stateOptionActive: { backgroundColor: colors.mint },
  stateOptionText: { color: colors.ink, fontSize: 13 },
  stateOptionTextActive: { color: colors.green, fontWeight: '900' },
  backButton: { flexDirection: 'row', alignItems: 'center', gap: 5, alignSelf: 'flex-start', paddingVertical: 4 },
  backText: { color: colors.green, fontSize: 13, fontWeight: '800' },
  detailHero: { flexDirection: 'row', alignItems: 'center', gap: 12 },
  detailHeading: { flex: 1, minWidth: 0 },
  sortNote: { color: colors.muted, fontSize: 11, lineHeight: 16 },
  recordCard: { gap: 11, padding: 14 },
  recordHead: { flexDirection: 'row', alignItems: 'center', gap: 10 },
  recordIcon: { width: 38, height: 38, borderRadius: 13, backgroundColor: colors.mint, alignItems: 'center', justifyContent: 'center' },
  recordCopy: { flex: 1, minWidth: 0 },
  recordMarket: { color: colors.ink, fontSize: 14, fontWeight: '900' },
  distance: { color: colors.green, fontSize: 11, fontWeight: '800' },
  recordBottom: { borderTopWidth: 1, borderColor: colors.line, paddingTop: 10, flexDirection: 'row', justifyContent: 'space-between', gap: 8 },
  recordPrice: { color: colors.green, fontSize: 16, fontWeight: '900' },
  recordDate: { alignItems: 'flex-end' },
  recordDateLabel: { color: colors.muted, fontSize: 8, fontWeight: '900', letterSpacing: 0.8 },
  recordDateValue: { color: colors.ink, fontSize: 12, fontWeight: '800', marginTop: 2 },
  sourceRow: { flexDirection: 'row', alignItems: 'center', gap: 6 },
  sourceDot: { width: 7, height: 7, borderRadius: 4, backgroundColor: colors.greenBright },
  sourceLabel: { color: colors.green, fontSize: 10, fontWeight: '800' },
  freshness: { color: colors.muted, fontSize: 10, marginLeft: 'auto' },
});
