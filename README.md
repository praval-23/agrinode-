# Welcome to your Expo app 👋

This is an [Expo](https://expo.dev) project created with [`create-expo-app`](https://www.npmjs.com/package/create-expo-app).

## Get started

1. Install dependencies

   ```bash
   npm install
   ```

2. Start the app

   ```bash
   npx expo start
   ```

In the output, you'll find options to open the app in a

- [development build](https://docs.expo.dev/develop/development-builds/introduction/)
- [Android emulator](https://docs.expo.dev/workflow/android-studio-emulator/)
- [iOS simulator](https://docs.expo.dev/workflow/ios-simulator/)
- [Expo Go](https://expo.dev/go), a limited sandbox for trying out app development with Expo

You can start developing by editing the files inside the **app** directory. This project uses [file-based routing](https://docs.expo.dev/router/introduction).

## Get a fresh project

When you're ready, run:

```bash
npm run reset-project
```

This command will move the starter code to the **app-example** directory and create a blank **app** directory where you can start developing.

### Other setup steps

### Local backend connection

Copy `.env.example` to `.env.local` and set the backend URL:

```bash
EXPO_PUBLIC_API_URL=http://YOUR_PC_LAN_IP:3000
# Optional prototype bearer token when AUTH_REQUIRED=true.
EXPO_PUBLIC_API_TOKEN=
```

Use the development computer's LAN IPv4 address for Expo Go on a physical Android phone, for example `http://192.168.1.25:3000`. The phone and computer must be on the same network. Start the backend with `npm.cmd run dev --prefix backend`, then start Expo with `npx expo start`.

### Backend CORS

The backend allows `http://localhost:8081` and `http://127.0.0.1:8081` by default outside production. In production, set `CORS_ALLOWED_ORIGINS` in the backend environment to a comma-separated list of exact frontend origins, for example:

```env
CORS_ALLOWED_ORIGINS=https://app.example.com
```

Production does not allow all origins or add the local development origins automatically. Origins must be HTTP(S) origins without paths, credentials, query strings, or fragments.

### Government market prices

The backend market adapter uses the data.gov.in AGMARKNET resource. Configure these variables in the backend environment (Render service variables in production, `backend/.env` locally):

```env
MARKET_DATA_PROVIDER=government
GOVERNMENT_MARKET_RESOURCE_ID=35985678-0d79-46b4-9ed6-6f13308a1d24
GOVERNMENT_API_BASE_URL=https://api.data.gov.in/resource
GOVERNMENT_API_KEY=your-data-gov-in-key
```

Keep `GOVERNMENT_API_KEY` only in the backend environment. Do not put it in `.env.local`, any `EXPO_PUBLIC_*` variable, or frontend code. To revert resources, set `GOVERNMENT_MARKET_RESOURCE_ID=9ef84268-d588-465a-a308-a864a43d0070`.

The market response does not include an explicit price-unit field. Until the unit is confirmed in the official metadata for the selected resource, the app retains the raw source prices and does not display a converted ₹/kg price. After confirming the unit, optionally set `GOVERNMENT_MARKET_PRICE_UNIT` to `quintal`, `kg`, `tonne`, or `100kg`; conversion is applied only then. For example, set it to `quintal` only if the resource metadata confirms prices are ₹/quintal.

Optional backend settings:

```env
GOVERNMENT_MARKET_PRICE_UNIT=quintal
GOVERNMENT_API_LIMIT=100
GOVERNMENT_API_TIMEOUT_MS=20000
GOVERNMENT_MARKET_FRESHNESS_DAYS=7
GOVERNMENT_MARKET_DISCOVERY_PAGE_SIZE=1000
MARKET_DATA_FALLBACK_ENABLED=false
```

The feed supports exact `Arrival_Date` filters in `DD/MM/YYYY` format and `sort[Arrival_Date]=desc`; live requests confirmed date-descending results. Date range operators such as `gte` are not supported. The `GET /api/market/prices` endpoint requests a bounded first page sorted by arrival date, never calculates a tail offset, and does not claim that a bounded page covers the full history. District data older than the freshness window is replaced by statewide results when available. Any enabled mock fallback on this legacy endpoint is labeled as demo data, never government data. For strict production behavior, set `MARKET_DATA_FALLBACK_ENABLED=false`.

The Market discovery screen uses these government-only endpoints:

```text
GET /api/market/discovery?scope=state&state=Karnataka&offset=0&limit=100
GET /api/market/records?scope=state&state=Karnataka&commodity=Tomato&offset=0&limit=50
```

Discovery scans one date-descending first page per state, without a district filter or offsets beyond zero. State-level and All-India results are partial recent samples; they do not represent complete historical commodity catalogs. All-India discovery starts with Karnataka and Telangana, then queries the remaining Indian states and union territories in a bounded background sweep. The sweep has at most one 1,000-row page per state, two concurrent requests, and a 250 ms minimum spacing between starts; failed states are reported and retried after a cooldown. Exact commodity lookup uses the upstream commodity filter and a recent first page, independent of the sampled catalog. Identical in-flight scans are coalesced and successful snapshots are cached in process memory for 15 minutes. The cache is not persistent across process restarts; persistent synchronization requires an approved database change.

The manual Karnataka V4 pilot uses one exact `State + Arrival_Date` request at offset zero, with a 1,000-row limit, for each reporting date. It commits a date only when the reported total matches the complete response, all rows normalize to the requested Karnataka date, and source identities are unambiguous. Dates above the single-request limit, truncated or malformed responses, out-of-scope records, and source-key collisions remain unresolved; the worker does not fall back to unstable offset pagination or advance that date's cursor. The summary distinguishes received, normalized, unique, repeated, rejected, and successful upsert-operation counts; inserted versus updated counts remain unavailable. This verifies consistency with the API's reported total, not independent completeness of the upstream dataset.

### Historical market replay (temporary Supabase project only)

Migration 003 adds a replay-only cursor namespace and fenced RPCs without changing migration 002 or `state:karnataka`. It is draft SQL: do not apply it or run a replay until separately approved. The database functions cannot independently identify the Supabase project, so verify the SQL editor is connected to project `bnpmvhlbvvughfbpeeuj`; never apply this migration to production project `rheacskuxmrxcoxvycmf`. After approved application, run `backend/src/db/003_market_historical_replay_validation.sql` before initializing a replay. Its rollback refuses to remove any replay metadata, cursor, or run history.

The CLI accepts an explicit inclusive range of up to seven completed dates and a UUID replay identifier. Dry-run is the default and does not initialize a cursor; it still reads the temporary database and makes government API requests. A write requires `--write`, uses a separate `test:market-replay:<uuid>` key, and never resets an existing cursor. Reuse an identifier only to resume its same incomplete range; use a new UUID for a separate replay:

```powershell
cd backend
npx tsx scripts/sync-market-pilot.ts --target-project bnpmvhlbvvughfbpeeuj --historical-replay --replay-id <new-uuid> --start-date 2026-11-18 --through-date 2026-11-24
```

Only after separate approval, append `--write` to the command. The CLI rejects a production project reference or a `SUPABASE_URL` that does not match the temporary project. A replay fetches the government source again; independent fetches can differ, so they are suitable for source reconciliation but do not alone prove identical-input idempotency. Offline tests replay the same normalized inputs twice against a mock database; a fixture-backed Supabase write test remains unimplemented and must be designed and approved separately.

Run the backend checks from the repository root:

```powershell
npm.cmd test --prefix backend
npm.cmd run build --prefix backend
```

To safely check the configured upstream connection from Render Shell, run:

```sh
npx tsx backend/diag-market-diagnostics.mts
```

The diagnostic reports provider/resource configuration, HTTP status, response time, record count, reporting dates, and whether returned rows match the expected government fields. It never prints the API key. Discovery uses a bounded first page sorted by arrival date; it reports partial recent samples rather than claiming historical completeness.

To check the screen on a phone, set `EXPO_PUBLIC_API_URL` in the root `.env.local` to the backend's reachable URL (`http://<computer-LAN-IP>:3000` for a phone on the same Wi-Fi, or the Render HTTPS URL), start the backend, then run `npx expo start` and scan the QR code with Expo Go. Open Farmer → Market. Government cards show the actual market, district/state, reporting date, freshness, and source; mock fallback cards are explicitly labeled. A ₹/kg amount appears only when the backend price unit is verified and configured.

### Functional MVP boundaries

The buyer marketplace reads active listings from `GET /api/listings` and falls back to local demo listings only when the backend is unavailable. Orders, settlement calculations, and demo logistics are persisted by the backend's explicit local JSON provider. PostgreSQL/Supabase migration SQL is in `backend/src/db/001_commerce.sql`; no production database credentials are configured in this repository.

The backend supports configured bearer-token authentication with `AUTH_REQUIRED=true` and `AUTH_TOKENS=token=userId:role`. Leave it disabled only for local demo mode. Settlement records calculate Farmer 85%, Transporter 10%, and FPO Service Node 5%; `actualTransfer` remains `false` because no payment provider is connected.

ONDC is not integrated. The adapter at `backend/src/integrations/ondc.ts` defines catalog, order, and status mapping points for a future seller-side and buyer-side network integration.

- To set up ESLint for linting, run `npx expo lint`, or follow our guide on ["Using ESLint and Prettier"](https://docs.expo.dev/guides/using-eslint/)
- If you'd like to set up unit testing, follow our guide on ["Unit Testing with Jest"](https://docs.expo.dev/develop/unit-testing/)
- Learn more about the TypeScript setup in this template in our guide on ["Using TypeScript"](https://docs.expo.dev/guides/typescript/)

## Learn more

To learn more about developing your project with Expo, look at the following resources:

- [Expo documentation](https://docs.expo.dev/): Learn fundamentals, or go into advanced topics with our [guides](https://docs.expo.dev/guides).
- [Learn Expo tutorial](https://docs.expo.dev/tutorial/introduction/): Follow a step-by-step tutorial where you'll create a project that runs on Android, iOS, and the web.

## Join the community

Join our community of developers creating universal apps.

- [Expo on GitHub](https://github.com/expo/expo): View our open source platform and contribute.
- [Discord community](https://chat.expo.dev): Chat with Expo users and ask questions.
