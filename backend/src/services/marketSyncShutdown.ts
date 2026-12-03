export type MarketSyncShutdownSignal = 'SIGINT' | 'SIGTERM';

export interface MarketSyncSignalEmitter {
  on(signal: MarketSyncShutdownSignal, listener: () => void): unknown;
  off(signal: MarketSyncShutdownSignal, listener: () => void): unknown;
}

export function registerMarketSyncShutdownHandlers(processLike: MarketSyncSignalEmitter) {
  const controller = new AbortController();
  let receivedSignal: MarketSyncShutdownSignal | null = null;
  const onInterrupt = () => {
    receivedSignal ??= 'SIGINT';
    controller.abort();
  };
  const onTerminate = () => {
    receivedSignal ??= 'SIGTERM';
    controller.abort();
  };
  processLike.on('SIGINT', onInterrupt);
  processLike.on('SIGTERM', onTerminate);

  return {
    controller,
    getSignal: () => receivedSignal,
    dispose: () => {
      processLike.off('SIGINT', onInterrupt);
      processLike.off('SIGTERM', onTerminate);
    },
  };
}
