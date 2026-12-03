import { env } from '../src/config/env';
import {
  createMarketSyncDatabase,
  createMarketSyncSupabaseClient,
} from '../src/repositories/marketSyncSupabase';
import { GovernmentMarketDataProvider, sanitizeGovernmentDiagnosticText } from '../src/services/governmentMarketDataProvider';
import { registerMarketSyncShutdownHandlers } from '../src/services/marketSyncShutdown';
import {
  parseMarketSyncArguments,
  runKarnatakaHistoricalReplay,
} from '../src/services/marketHistoricalReplay';
import {
  PILOT_PROJECT_REF,
  PRODUCTION_PROJECT_REF,
  runKarnatakaMarketPilot,
  verifyPilotTargetProject,
  type MarketSyncSummary,
} from '../src/services/marketSyncEngine';

function printHelp(): void {
  console.log([
    'Karnataka seven-day market sync pilot',
    `Allowed test project: ${PILOT_PROJECT_REF}`,
    `Blocked production project: ${PRODUCTION_PROJECT_REF}`,
    'Usage: npx tsx scripts/sync-market-pilot.ts --target-project <project-ref> [--write]',
    '       npx tsx scripts/sync-market-pilot.ts --target-project <project-ref> --historical-replay --replay-id <uuid> --start-date <YYYY-MM-DD> --through-date <YYYY-MM-DD> [--write]',
    'Default mode is dry-run. --write explicitly enables database writes.',
  ].join('\n'));
}

const shutdown = registerMarketSyncShutdownHandlers(process);

async function main(): Promise<void> {
  const args = parseMarketSyncArguments(process.argv.slice(2));
  if (args.help) {
    printHelp();
    return;
  }
  if (!args.targetProject) throw new Error('--target-project is required, including in dry-run mode.');
  if (env.database.provider !== 'supabase') {
    throw new Error('Set DATABASE_PROVIDER=supabase explicitly for the selected pilot project.');
  }
  if (!env.database.supabaseUrl || !env.database.supabaseServiceRoleKey) {
    throw new Error('SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are required; credentials are never printed.');
  }
  if (!env.government.apiKey) throw new Error('GOVERNMENT_API_KEY is required for the official government data source.');
  if (env.government.resourceId !== '35985678-0d79-46b4-9ed6-6f13308a1d24') {
    throw new Error('The pilot is restricted to the verified AgriNode V4 government resource ID.');
  }
  verifyPilotTargetProject(args.targetProject, env.database.supabaseUrl);
  const client = createMarketSyncSupabaseClient(
    env.database.supabaseUrl,
    env.database.supabaseServiceRoleKey,
  );
  const database = createMarketSyncDatabase(client);
  const provider = new GovernmentMarketDataProvider();
  let summary: MarketSyncSummary;
  if (args.historicalReplay) {
    const result = await runKarnatakaHistoricalReplay(database, provider, {
      ...args.historicalReplay,
      write: args.write,
      resourceId: env.government.resourceId,
      signal: shutdown.controller.signal,
      getShutdownSignal: shutdown.getSignal,
    });
    summary = result.summary;
    console.log(JSON.stringify(result, null, 2));
  } else {
    summary = await runKarnatakaMarketPilot(database, provider, {
      write: args.write,
      resourceId: env.government.resourceId,
      signal: shutdown.controller.signal,
      getShutdownSignal: shutdown.getSignal,
    });
    console.log(JSON.stringify(summary, null, 2));
  }
  if (summary.interrupted) {
    process.exitCode = shutdown.getSignal() === 'SIGTERM' ? 143 : 130;
  } else if (!['succeeded', 'dry-run', 'busy'].includes(summary.finalRunStatus)) {
    process.exitCode = 1;
  }
}

void main().catch((error: unknown) => {
  let message = error instanceof Error ? error.message : 'Market synchronization pilot failed.';
  message = sanitizeGovernmentDiagnosticText(message);
  const serviceRoleKey = env.database.supabaseServiceRoleKey;
  if (serviceRoleKey) message = message.split(serviceRoleKey).join('[REDACTED]');
  const signal = shutdown.getSignal();
  console.error(JSON.stringify({
    finalRunStatus: signal ? 'interrupted' : 'failed',
    mode: process.argv.includes('--write') ? 'write' : 'dry-run',
    failureCode: signal ? `interrupted_${signal.toLowerCase()}` : 'pilot_error',
    failureMessage: message,
    measurements: 'Unavailable because the synchronization engine did not return a run summary.',
  }, null, 2));
  process.exitCode = signal === 'SIGTERM' ? 143 : signal === 'SIGINT' ? 130 : 1;
}).finally(() => shutdown.dispose());
