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
    delete: t.mock.fn(async (key) => entries.delete(key.url)),
  };
  const descriptor = Object.getOwnPropertyDescriptor(globalThis, 'caches');
  Object.defineProperty(globalThis, 'caches', { configurable: true, value: { default: cache } });
  t.after(() => {
    if (descriptor) Object.defineProperty(globalThis, 'caches', descriptor);
    else delete globalThis.caches;
  });
  return { cache, entries, fetch: t.mock.method(globalThis, 'fetch', respond) };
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

test('only sends the EDS site token on an authorized cache miss', async (t) => {
  const { cache, fetch } = harness(t, async () => { throw new Error('Unexpected public fetch'); });
  const boundFetch = t.mock.fn(async () => new Response('{"fixture":"protected"}', {
    headers: { 'CDN-Cache-Control': 'max-age=300' },
  }));
  const config = { ...env, EDS_SITE_TOKEN: 'test-eds-token', DA_SC: { fetch: boundFetch } };
  assert.equal((await request(env.FIXTURE_PATH, {}, config)).status, 401);
  assert.equal(cache.match.mock.callCount(), 0);
  assert.equal(boundFetch.mock.callCount(), 0);

  const first = await request(env.FIXTURE_PATH, { headers }, config);
  assert.equal(first.headers.get('X-Test-Cache'), 'MISS');
  const [upstream] = boundFetch.mock.calls[0].arguments;
  assert.equal(upstream.headers.get('Authorization'), 'token test-eds-token');
  assert.equal(cache.put.mock.calls[0].arguments[0].headers.has('Authorization'), false);

  const hit = await request(env.FIXTURE_PATH, { headers }, config);
  assert.equal(hit.headers.get('X-Test-Cache'), 'HIT');
  assert.deepEqual(await hit.json(), { fixture: 'protected' });
  for (const init of [{}, { headers: { Authorization: 'Basic invalid' } }]) {
    const denied = await request(env.FIXTURE_PATH, init, config);
    assert.equal(denied.status, 401);
    assert.equal(await denied.text(), 'Sign-in required');
  }
  assert.equal(cache.match.mock.callCount(), 2);
  assert.equal(boundFetch.mock.callCount(), 1);
  const noBinding = await request(env.FIXTURE_PATH, { headers }, { ...config, DA_SC: undefined });
  assert.equal(noBinding.status, 503);
  assert.equal(fetch.mock.callCount(), 0);
});

test('requires authentication, POST and the explicit purge header before deleting anything', async (t) => {
  const { cache, fetch } = harness(t, async () => { throw new Error('Unexpected public fetch'); });
  const path = '/__cdn-test/purge';
  const confirmed = { ...headers, 'X-CDN-Test-Purge': '1' };
  const cases = [
    [path, { method: 'POST', headers: { 'X-CDN-Test-Purge': '1' } }, 401],
    [path, { headers: confirmed }, 405],
    [path, { method: 'POST', headers }, 400],
    [`${path}?path=/anything`, { method: 'POST', headers: confirmed }, 400],
  ];
  for (const [url, init, status] of cases) {
    const response = await request(url, init);
    assert.equal(response.status, status);
    assert.equal(response.headers.get('Cache-Control'), 'no-store');
  }
  assert.equal(cache.delete.mock.callCount(), 0);
  assert.equal(fetch.mock.callCount(), 0);
});

test('purges only the two local fixture entries and reports whether each existed', async (t) => {
  const { cache, entries, fetch } = harness(t, async (url) => new Response('{}', {
    status: url.pathname === env.MISSING_PATH ? 404 : 200,
    headers: { 'CDN-Cache-Control': 'max-age=300' },
  }));
  for (const path of [env.FIXTURE_PATH, env.MISSING_PATH]) {
    assert.equal((await request(path)).headers.get('X-Test-Cache'), 'MISS');
    assert.equal((await request(path)).headers.get('X-Test-Cache'), 'HIT');
  }
  const unrelated = `${front}/live/org/site/unrelated.json`;
  entries.set(unrelated, new Response('{}'));
  const reset = () => request('/__cdn-test/purge', {
    method: 'POST', headers: { ...headers, 'X-CDN-Test-Purge': '1' },
  });
  for (const deleted of [true, false]) {
    const response = await reset();
    assert.equal(response.status, 200);
    assert.equal(response.headers.get('Cache-Control'), 'no-store');
    assert.deepEqual(await response.json(), {
      entries: [env.FIXTURE_PATH, env.MISSING_PATH].map((path) => ({ path, deleted })),
    });
  }
  assert.deepEqual(cache.delete.mock.calls.map(({ arguments: [key] }) => key.url), [
    `${front}${env.FIXTURE_PATH}`, `${front}${env.MISSING_PATH}`,
    `${front}${env.FIXTURE_PATH}`, `${front}${env.MISSING_PATH}`,
  ]);
  assert.equal(entries.has(unrelated), true);
  assert.equal(fetch.mock.callCount(), 2);
  for (const path of [env.FIXTURE_PATH, env.MISSING_PATH]) {
    assert.equal((await request(path)).headers.get('X-Test-Cache'), 'MISS');
  }
  assert.equal(fetch.mock.callCount(), 4);
});

test('resets and refills a warm fixture in the same authenticated request', async (t) => {
  const { cache, entries } = harness(t, async (url, init) => {
    assert.equal(entries.has(`${front}${url.pathname}`), false);
    assert.equal(new Headers(init.headers).has('X-CDN-Test-Reset'), false);
    return new Response('{"fresh":true}', {
      status: 404, headers: { 'CDN-Cache-Control': 'max-age=300' },
    });
  });
  const publishedKey = `${front}${env.FIXTURE_PATH}`;
  entries.set(publishedKey, new Response('{}'));
  entries.set(`${front}${env.MISSING_PATH}`, new Response('{"stale":true}', { status: 404 }));

  const reset = { 'X-CDN-Test-Reset': '1' };
  assert.equal((await request(env.MISSING_PATH, { headers: reset })).status, 401);
  assert.equal(cache.delete.mock.callCount(), 0);

  const miss = await request(env.MISSING_PATH, { headers: { ...headers, ...reset } });
  assert.equal(miss.status, 404);
  assert.equal(miss.headers.get('X-Test-Cache-Reset'), '1');
  assert.equal(miss.headers.get('X-Test-Cache'), 'MISS');
  assert.deepEqual(await miss.json(), { fresh: true });
  assert.equal(cache.delete.mock.callCount(), 1);
  assert.equal(entries.has(publishedKey), true);

  const hit = await request(env.MISSING_PATH);
  assert.equal(hit.headers.has('X-Test-Cache-Reset'), false);
  assert.equal(hit.headers.get('X-Test-Cache'), 'HIT');
  assert.deepEqual(await hit.json(), { fresh: true });
});

test('isolates cache entries between test runs without changing the upstream request', async (t) => {
  const { entries, fetch } = harness(t, async (url, init) => {
    assert.equal(url.search, '');
    assert.equal(new Headers(init.headers).has('X-CDN-Test-Run'), false);
    return new Response('{}', { headers: { 'CDN-Cache-Control': 'max-age=300' } });
  });
  const regularKey = `${front}${env.FIXTURE_PATH}`;
  entries.set(regularKey, new Response('{"previous":true}'));
  for (const run of ['a'.repeat(32), 'b'.repeat(32)]) {
    const runHeaders = { ...headers, 'X-CDN-Test-Run': run };
    const miss = await request(env.FIXTURE_PATH, { headers: { ...runHeaders, 'X-CDN-Test-Reset': '1' } });
    assert.equal(miss.headers.get('X-Test-Cache-Run'), run);
    assert.equal(miss.headers.get('X-Test-Cache'), 'MISS');
    const hit = await request(env.FIXTURE_PATH, { headers: runHeaders });
    assert.equal(hit.headers.get('X-Test-Cache-Run'), run);
    assert.equal(hit.headers.get('X-Test-Cache'), 'HIT');
    assert.equal((await request(env.FIXTURE_PATH, { headers: { 'X-CDN-Test-Run': run } })).status, 401);
  }
  assert.equal(fetch.mock.callCount(), 2);
  assert.equal(entries.size, 3);
  assert.deepEqual(await entries.get(regularKey).json(), { previous: true });
});
