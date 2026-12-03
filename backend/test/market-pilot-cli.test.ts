import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { EventEmitter } from 'node:events';
import { resolve } from 'node:path';
import { test } from 'node:test';
import { registerMarketSyncShutdownHandlers } from '../src/services/marketSyncShutdown';

test('prints a structured failure summary when startup validation fails', () => {
  const result = spawnSync(
    process.execPath,
    [resolve(process.cwd(), 'node_modules/tsx/dist/cli.mjs'), 'scripts/sync-market-pilot.ts'],
    { cwd: process.cwd(), encoding: 'utf8' },
  );

  assert.equal(result.status, 1, result.error?.message);
  const summary = JSON.parse(result.stderr) as Record<string, unknown>;
  assert.equal(summary.finalRunStatus, 'failed');
  assert.equal(summary.mode, 'dry-run');
  assert.equal(summary.failureCode, 'pilot_error');
  assert.match(String(summary.failureMessage), /--target-project is required/);
  assert.match(String(summary.measurements), /Unavailable/);
});

test('graceful shutdown handlers abort the worker for SIGINT and SIGTERM', () => {
  for (const signal of ['SIGINT', 'SIGTERM'] as const) {
    const processLike = new EventEmitter();
    const shutdown = registerMarketSyncShutdownHandlers(processLike);
    processLike.emit(signal);
    assert.equal(shutdown.getSignal(), signal);
    assert.equal(shutdown.controller.signal.aborted, true);
    shutdown.dispose();
    assert.equal(processLike.listenerCount(signal), 0);
  }
});
