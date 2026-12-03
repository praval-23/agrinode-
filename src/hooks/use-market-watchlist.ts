import AsyncStorage from '@react-native-async-storage/async-storage';
import { useCallback, useEffect, useState } from 'react';

const STORAGE_KEY = 'agrinode.market.watchlist.v1';

export function normalizeWatchlistCommodity(value: string) {
  return value.trim().toLocaleLowerCase().replace(/\s+/g, ' ');
}

export function useMarketWatchlist() {
  const [commodities, setCommodities] = useState<string[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string>();

  useEffect(() => {
    let active = true;
    void AsyncStorage.getItem(STORAGE_KEY)
      .then((stored) => {
        if (!stored || !active) return;
        const parsed: unknown = JSON.parse(stored);
        if (!Array.isArray(parsed) || parsed.some((item) => typeof item !== 'string')) {
          throw new Error('Stored market watchlist has an invalid format');
        }
        setCommodities(parsed);
      })
      .catch((reason: unknown) => {
        console.error('[market] failed to load saved watchlist', reason);
        if (active) setError('Saved watchlist could not be loaded.');
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => { active = false; };
  }, []);

  const toggle = useCallback(async (commodity: string) => {
    const key = normalizeWatchlistCommodity(commodity);
    const exists = commodities.some((item) => normalizeWatchlistCommodity(item) === key);
    const next = exists
      ? commodities.filter((item) => normalizeWatchlistCommodity(item) !== key)
      : [...commodities, commodity.trim()];
    try {
      await AsyncStorage.setItem(STORAGE_KEY, JSON.stringify(next));
      setCommodities(next);
      setError(undefined);
    } catch (reason) {
      console.error('[market] failed to save watchlist', reason);
      setError('Watchlist could not be saved. Please try again.');
    }
  }, [commodities]);

  const has = useCallback((commodity: string) => {
    const key = normalizeWatchlistCommodity(commodity);
    return commodities.some((item) => normalizeWatchlistCommodity(item) === key);
  }, [commodities]);

  return { commodities, loading, error, toggle, has };
}
