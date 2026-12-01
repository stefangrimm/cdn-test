const encoder = new TextEncoder();
const blockedPolicy = /(?:^|,)\s*(?:private|no-store|no-cache)\b/i;

async function isAuthorized(request, password) {
  const actual = request.headers.get('Authorization') ?? '';
  const expected = `Basic ${btoa(`tester:${password}`)}`;
  const [a, b] = await Promise.all([actual, expected].map((value) => (
    crypto.subtle.digest('SHA-256', encoder.encode(value))
  )));
  return crypto.subtle.timingSafeEqual(a, b);
}

function reply(body, status, headers = {}) {
  return new Response(body, { status, headers: { ...headers, 'Cache-Control': 'no-store' } });
}

function toClient(response, result, { reset, run } = {}) {
  const headers = new Headers(response.headers);
  for (const name of ['CDN-Cache-Control', 'Cloudflare-CDN-Cache-Control', 'Cache-Tag', 'X-Cache-Tag', 'X-Test-Cache-Reset']) {
    headers.delete(name);
  }
  headers.set('Cache-Control', 'no-store');
  headers.set('X-Test-Cache', result);
  headers.delete('X-Test-Cache-Run');
  if (run) headers.set('X-Test-Cache-Run', run);
  if (reset) headers.set('X-Test-Cache-Reset', '1');
  return new Response(response.body, { status: response.status, headers });
}

function getSharedTtl(response) {
  const browser = response.headers.get('Cache-Control') ?? '';
  const cdn = response.headers.get('CDN-Cache-Control') ?? '';
  const vary = response.headers.get('Vary') ?? '';
  const maxAges = [...cdn.matchAll(/(?:^|,)\s*max-age\s*=\s*(\d+)\s*(?=,|$)/gi)];
  const ttl = Number(maxAges[0]?.[1]);
  if (![200, 404].includes(response.status) || response.headers.has('Set-Cookie') ||
      blockedPolicy.test(browser) || blockedPolicy.test(cdn) ||
      vary.split(',').some((name) => !['', 'accept-encoding', 'x-forwarded-host'].includes(name.trim().toLowerCase())) ||
      maxAges.length !== 1 || !Number.isSafeInteger(ttl) || ttl <= 0) return 0;
  return ttl;
}

async function purgeFixtures(request, url, env) {
  if (request.method !== 'POST') return reply('Method not allowed', 405, { Allow: 'POST' });
  if (url.search || request.headers.get('X-CDN-Test-Purge') !== '1') {
    return reply('Send X-CDN-Test-Purge: 1 with no query string', 400);
  }

  const paths = [env.FIXTURE_PATH, env.MISSING_PATH];
  if (paths.some((path) => !path?.startsWith('/live/')) || paths[0] === paths[1]) {
    return reply('Configure two distinct fixture paths', 503);
  }

  try {
    const entries = await Promise.all(paths.map(async (path) => {
      const target = new URL(url.origin);
      target.pathname = path;
      const deleted = await caches.default.delete(new Request(target));
      return { path, deleted };
    }));
    return reply(JSON.stringify({ entries }), 200, { 'Content-Type': 'application/json' });
  } catch {
    return reply('Could not reset the local cache', 502);
  }
}

export default {
  async fetch(request, env) {
    if (!env.TEST_PASSWORD || !/^[\x21-\x7e]+$/.test(env.TEST_PASSWORD)) {
      return reply('Configure an ASCII test password', 503);
    }
    if (!await isAuthorized(request, env.TEST_PASSWORD)) {
      return reply('Sign-in required', 401, { 'WWW-Authenticate': 'Basic realm="da-sc cache test"' });
    }

    const url = new URL(request.url);
    if (url.pathname === '/__cdn-test/purge') return purgeFixtures(request, url, env);
    if (request.method !== 'GET' || url.search ||
        ![env.FIXTURE_PATH, env.MISSING_PATH].includes(url.pathname)) {
      return reply('Not a test route', 404);
    }

    let target = url;
    if (!env.DA_SC) {
      if (env.EDS_SITE_TOKEN) return reply('Configure the DA_SC service binding for EDS site-token access', 503);
      try {
        target = new URL(env.DA_SC_ORIGIN);
        if (target.protocol !== 'https:' || target.href !== `${target.origin}/` ||
            target.origin === url.origin) throw new Error('Invalid origin');
        target.pathname = url.pathname;
      } catch {
        return reply('Configure the DA_SC service binding or a separate HTTPS da-sc origin', 503);
      }
    }

    // Both fixtures use the same upstream identity. Never key on or forward visitor credentials.
    const cacheUrl = new URL(url);
    const run = request.headers.get('X-CDN-Test-Run');
    if (run !== null) {
      if (!/^[a-f0-9]{32}$/.test(run)) return reply('Invalid cache test run ID', 400);
      cacheUrl.searchParams.set('__cdn_test_run', run);
    }
    const key = new Request(cacheUrl);
    const cache = caches.default;
    const reset = request.headers.get('X-CDN-Test-Reset') === '1';
    if (reset) {
      try {
        await cache.delete(key);
      } catch {
        return reply('Could not reset the local fixture cache', 502);
      }
    } else {
      const cached = await cache.match(key);
      if (cached) return toClient(cached, 'HIT', { run });
    }

    let upstream;
    try {
      const headers = {
        'X-BYO-CDN-Type': 'cloudflare',
        'X-Forwarded-Host': url.hostname,
      };
      if (env.EDS_SITE_TOKEN) headers.Authorization = `token ${env.EDS_SITE_TOKEN}`;
      const init = {
        redirect: 'manual',
        headers,
      };
      upstream = env.DA_SC
        ? await env.DA_SC.fetch(new Request(target, init))
        : await fetch(target, init);
    } catch {
      return reply('Could not reach da-sc', 502, { 'X-Test-Cache': 'BYPASS' });
    }
    if (upstream.status >= 300 && upstream.status < 400) {
      return reply('Unexpected redirect from da-sc', 502, { 'X-Test-Cache': 'BYPASS' });
    }

    const ttl = getSharedTtl(upstream);
    if (!ttl) return toClient(upstream, 'BYPASS');

    const copy = upstream.clone();
    const headers = new Headers(copy.headers);
    headers.set('Cache-Control', `public, max-age=${ttl}`);
    // The origin request is fixed for this URL; don't vary on visitor headers.
    headers.delete('Vary');
    const tags = headers.get('Cache-Tag') || headers.get('X-Cache-Tag');
    if (tags) headers.set('Cache-Tag', tags);

    try {
      await cache.put(key, new Response(copy.body, { status: copy.status, headers }));
    } catch {
      return toClient(upstream, 'STORE-ERROR');
    }
    return toClient(upstream, 'MISS', { reset, run });
  },
};
