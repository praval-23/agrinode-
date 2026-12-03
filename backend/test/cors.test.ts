import assert from 'node:assert/strict';
import type { Server } from 'node:http';
import { after, before, test } from 'node:test';
import { app } from '../src/app';
import { env } from '../src/config/env';

let server: Server;
let baseUrl = '';

before(async () => {
  server = app.listen(0);
  await new Promise<void>((resolve) => server.once('listening', resolve));
  const address = server.address();
  if (!address || typeof address === 'string') throw new Error('Test server did not bind');
  baseUrl = `http://127.0.0.1:${address.port}`;
});

after(async () => {
  await new Promise<void>((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
});

async function preflight(origin: string) {
  return fetch(`${baseUrl}/api/health`, {
    method: 'OPTIONS',
    headers: {
      Origin: origin,
      'Access-Control-Request-Method': 'POST',
      'Access-Control-Request-Headers': 'authorization,content-type',
    },
  });
}

test('allows local development origins and handles authorization preflight', async () => {
  const origins = ['http://localhost:8081', 'http://127.0.0.1:8081'];
  const configuredOrigins = [...env.cors.allowedOrigins];
  if (process.env.NODE_ENV !== 'production') {
    for (const origin of origins) assert.ok(configuredOrigins.includes(origin));
  }

  const originalAllowedOrigins = env.cors.allowedOrigins;
  env.cors.allowedOrigins = origins;
  try {
    for (const origin of origins) {
      const response = await preflight(origin);
      assert.equal(response.status, 204);
      assert.equal(response.headers.get('access-control-allow-origin'), origin);
      assert.match(response.headers.get('access-control-allow-methods') ?? '', /\bPOST\b/);
      assert.match(response.headers.get('access-control-allow-headers') ?? '', /authorization/i);
      assert.match(response.headers.get('access-control-allow-headers') ?? '', /content-type/i);
      assert.match(response.headers.get('access-control-expose-headers') ?? '', /x-market-data-source/i);

      const actualResponse = await fetch(`${baseUrl}/api/health`, { headers: { Origin: origin } });
      assert.equal(actualResponse.status, 200);
      assert.equal(actualResponse.headers.get('access-control-allow-origin'), origin);
    }
  } finally {
    env.cors.allowedOrigins = originalAllowedOrigins;
  }
});

test('does not send CORS permission headers for unconfigured origins', async () => {
  const originalAllowedOrigins = env.cors.allowedOrigins;
  env.cors.allowedOrigins = ['https://agri.example'];
  try {
    const response = await preflight('https://untrusted.example');
    assert.equal(response.headers.get('access-control-allow-origin'), null);
  } finally {
    env.cors.allowedOrigins = originalAllowedOrigins;
  }
});
