import assert from 'node:assert/strict';
import { timingSafeEqual } from 'node:crypto';
import { test } from 'node:test';
import worker from '../src/index.js';

Object.defineProperty(crypto.subtle, 'timingSafeEqual', { value: timingSafeEqual });

const env = {
  TEST_PASSWORD: 'local-example-only',
  DA_SC_ORIGIN: 'https://ci.example',
  FIXTURE_PATH: '/live/org/site/published.json',
  MISSING_PATH: '/live/org/site/not-published.json',
};
const front = 'https://front.example';
const headers = { Authorization: `Basic ${btoa(`tester:${env.TEST_PASSWORD}`)}` };

function harness(t, respond) {
  const entries = new Map();
  const cache = {
    match: t.mock.fn(async (key) => entries.get(key.url)?.clone()),
    put: t.mock.fn(async (key, response) => entries.set(key.url, response.clone())),
  };
  const descriptor = Object.getOwnPropertyDescriptor(globalThis, 'caches');
  Object.defineProperty(globalThis, 'caches', { configurable: true, value: { default: cache } });
  t.after(() => {
    if (descriptor) Object.defineProperty(globalThis, 'caches', descriptor);
    else delete globalThis.caches;
  });
  return { cache, fetch: t.mock.method(globalThis, 'fetch', respond) };
}

const request = (path, init = { headers }, config = env) => (
  worker.fetch(new Request(`${front}${path}`, init), config)
);

test('shares only the fixture cache and checks authorization before a warm lookup', async (t) => {
  const { cache, fetch } = harness(t, async (url) => new Response('{"fixture":true}', {
    status: url.pathname === env.MISSING_PATH ? 404 : 200,
    headers: {
      'Cache-Control': 'max-age=7200, must-revalidate',
      'CDN-Cache-Control': 'max-age=300',
      'X-Cache-Tag': 'fixture,site_404',
      Vary: 'Accept-Encoding, X-Forwarded-Host',
    },
  }));

  for (const [path, status] of [[env.FIXTURE_PATH, 200], [env.MISSING_PATH, 404]]) {
    for (const outcome of ['MISS', 'HIT']) {
      const response = await request(path);
      assert.equal(response.status, status);
      assert.equal(response.headers.get('X-Test-Cache'), outcome);
      assert.equal(response.headers.get('Cache-Control'), 'no-store');
      assert.equal(response.headers.has('X-Cache-Tag'), false);
      assert.deepEqual(await response.json(), { fixture: true });
    }
  }

  const denied = await request(env.FIXTURE_PATH, {});
  assert.equal(denied.status, 401);
  assert.equal(await denied.text(), 'Sign-in required');
  assert.equal(cache.match.mock.callCount(), 4);
  assert.equal(fetch.mock.callCount(), 2);
  const [target, init] = fetch.mock.calls[0].arguments;
  assert.equal(target.href, `${env.DA_SC_ORIGIN}${env.FIXTURE_PATH}`);
  assert.deepEqual(init.headers, { 'X-BYO-CDN-Type': 'cloudflare', 'X-Forwarded-Host': 'front.example' });
  const [key, stored] = cache.put.mock.calls[0].arguments;
  assert.equal(key.headers.has('Authorization'), false);
  assert.equal(stored.headers.get('Cache-Control'), 'public, max-age=300');
  assert.equal(stored.headers.get('Cache-Tag'), 'fixture,site_404');
});

test('does not cache private, untagged-policy, or credential-varying responses', async (t) => {
  const policies = [
    { 'Cache-Control': 'private, no-store', 'CDN-Cache-Control': 'max-age=300' },
    { 'Cache-Control': 'max-age=300' },
    { Vary: 'Cookie', 'CDN-Cache-Control': 'max-age=300' },
  ];
  const { cache } = harness(t, async () => new Response('{}', { headers: policies.shift() }));
  for (let i = 0; i < 3; i += 1) {
    const response = await request(env.FIXTURE_PATH);
    assert.equal(response.headers.get('X-Test-Cache'), 'BYPASS');
    await response.text();
  }
  assert.equal(cache.put.mock.callCount(), 0);
});

test('does not cache or forward unexpected upstream redirects', async (t) => {
  const { cache } = harness(t, async () => Response.redirect('https://ci.example/redirect'));
  const response = await request(env.FIXTURE_PATH);
  assert.equal(response.status, 502);
  assert.equal(response.headers.has('Location'), false);
  assert.equal(cache.put.mock.callCount(), 0);
});

test('prefers the bound Worker and does not send visitor credentials', async (t) => {
  const { fetch } = harness(t, async () => { throw new Error('Unexpected public fetch'); });
  const boundFetch = t.mock.fn(async () => new Response('{}', {
    headers: { 'CDN-Cache-Control': 'max-age=300' },
  }));
  const response = await request(env.FIXTURE_PATH, { headers }, {
    ...env, DA_SC_ORIGIN: undefined, DA_SC: { fetch: boundFetch },
  });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('X-Test-Cache'), 'MISS');
  assert.equal(fetch.mock.callCount(), 0);
  assert.equal(boundFetch.mock.callCount(), 1);
  const [upstream] = boundFetch.mock.calls[0].arguments;
  assert.equal(upstream.url, `${front}${env.FIXTURE_PATH}`);
  assert.equal(upstream.redirect, 'manual');
  assert.equal(upstream.headers.get('X-BYO-CDN-Type'), 'cloudflare');
  assert.equal(upstream.headers.get('X-Forwarded-Host'), 'front.example');
  assert.equal(upstream.headers.has('Authorization'), false);
});

test('does not fall back to public HTTPS if the bound Worker fails', async (t) => {
  const { fetch } = harness(t, async () => new Response('{}'));
  const response = await request(env.FIXTURE_PATH, { headers }, {
    ...env, DA_SC: { fetch: async () => { throw new Error('Unavailable'); } },
  });
  assert.equal(response.status, 502);
  assert.equal(response.headers.get('X-Test-Cache'), 'BYPASS');
  assert.equal(fetch.mock.callCount(), 0);
});
