# cdn-test

A small Cloudflare Worker for testing `da-sc` caching without Cloud Manager or a customer environment. It checks a test password **before** looking in Cloudflare's Cache API. On a miss, it calls the dedicated `da-sc-cdn-test` Worker through a service binding. No custom domain or Cloudflare Access is required.

```text
curl → cdn-test (Basic auth → cache lookup) → da-sc-cdn-test → EDS fixture
```

Use only synthetic fixtures. The password protects this test endpoint. To protect content at the EDS origin too, use [EDS site authentication](#test-a-protected-eds-fixture).

## Requirements

- Node.js 22+ and npm.
- A Cloudflare account with Workers enabled. The Free plan is enough for the smoke test.
- A `da-sc-cdn-test` Worker running the EDS cache code you want to test, deployed in the same Cloudflare account as the front Worker. Deploy it from the `da-sc` checkout with `npm run deploy:cdn-test`.
- Two URLs on an approved EDS test site: a published Structured Content fixture and a path that does not exist. Use `/live/<org>/<site>/<path>.json` for both.

## Install and configure

```sh
npm ci
npm test
npm run check  # bundles and validates Wrangler config without deploying
```

Set these under **Settings → Variables and Secrets** on the deployed Worker:

| Setting | Value |
| --- | --- |
| `FIXTURE_PATH` | Full Worker pathname of the published fixture. |
| `MISSING_PATH` | Full Worker pathname that EDS returns as `404`. |
| `TEST_PASSWORD` | Random ASCII password. Set it as a Worker secret, not in `wrangler.toml`. The username is `tester`. |
| `EDS_SITE_TOKEN` | Optional Worker secret: the site token value for a protected test site. Requires the `DA_SC` binding. |

Use text variables for the paths and a **Secret** for `TEST_PASSWORD`. `wrangler.toml` keeps dashboard variables across deployments and declares the `DA_SC` service binding, so redeploys keep using `da-sc-cdn-test`.

If the upstream is in a different Cloudflare account, remove the `[[services]]` entry from the config you deploy and set `DA_SC_ORIGIN` to the upstream HTTPS origin, with no path or query. The Worker uses that URL only when `DA_SC` is absent. If the binding fails, it returns an error rather than falling back to the public URL.

For `npm run dev`, put the paths and test password in an untracked `.dev.vars` file. Run the upstream Worker locally too, or use a local config without the service binding and set `DA_SC_ORIGIN` to an HTTPS test deployment. Local development and unit tests do not prove caching at a deployed Cloudflare edge.

## Deploy from GitHub

In **Workers & Pages**, select **Create application → Import a repository** and connect this repository. Name the Worker `cdn-test`, use `main` as the production branch, and leave the root directory at the repository root. Set the build command to `npm test` and the deploy command to `npm run deploy`. If `cdn-test` already exists, connect the repository under **Settings → Builds** instead. See [Cloudflare Workers Builds](https://developers.cloudflare.com/workers/ci-cd/builds/#connect-a-new-worker).

After the first deployment, set the runtime variables and secret described above on the Worker itself, not in **Build variables**. The test route won't serve content until configured. Pushes to `main` will redeploy it after the tests pass.

## Deploy from your terminal (alternative)

```sh
npx wrangler login
npm run deploy
npx wrangler secret put TEST_PASSWORD
```

Set the two fixture paths in the dashboard after deploying.

## Run the smoke test

The scripts share the front Worker URL and both fixture paths in [`scripts/config.sh`](scripts/config.sh). These defaults match the current test deployment. To test a different deployment, override `FRONT_URL`, `FIXTURE_PATH`, or `MISSING_PATH` in the environment. The paths must match what is configured on the front Worker.

Run the manual smoke test from the repository root. `curl -u tester` prompts for the password without putting it in your shell history.

```sh
./scripts/smoke.sh
```

All the commands below also work from inside `scripts/`, without the `scripts/` prefix.

Start with cold URLs. If a previous run warmed them, wait for the CDN TTL to expire before expecting `MISS`. Don't add a query parameter: the harness deliberately rejects queries and all other paths. Test the deployed URL, not the dashboard editor preview.

### Automated smoke test

```bash
./scripts/smoke-test.sh
```

The scripts prompt for the test password without echoing it. For non-interactive use, provide `PASSWORD` through the environment, for example from a CI secret.

The script checks both status codes, cache headers, matching JSON bodies on the hit, and the front Worker's `401` challenge after each warm hit. It exits nonzero on any failure. A first `HIT` fails by default because it doesn't exercise the upstream binding. For a repeat check on already-warm entries, set `ALLOW_WARM_CACHE=1`; that run verifies reuse and access control, not a fresh upstream call.

### End-to-end suite

By default, the suite tests a [protected EDS fixture](#test-a-protected-eds-fixture). It checks `MISS → HIT → anonymous 401` on the front Worker for both fixtures, then confirms that the direct `.aem.live` HTML URL returns `401` without a token. The HTML URL comes from `PROTECTED_EDS_FIXTURE_URL` in `scripts/config.sh`. If you override `FIXTURE_PATH`, also set `PROTECTED_EDS_FIXTURE_URL` to the matching HTML URL.

```bash
RESET_CACHE=1 ./scripts/e2e-test.sh
```

To check HTTP headers with a **public** fixture instead, run `./scripts/e2e-test.sh --public`. This mode runs the smoke checks, then calls the public HTTPS origin configured as `DA_SC_ORIGIN` to inspect the policies and tags the front Worker strips. Use a fixture whose content will not change during the run.

- **Front Worker:** cache hits for both `200` and `404`, client `no-store`, CDN-only headers hidden, and unauthenticated requests denied after warm-up.
- **Direct `da-sc`:** browser and Cloudflare cache policies and a surviving purge-tag header on `200` and `404`; weak ETag calculated from the exact JSON; matching and nonmatching conditional requests; bodyless `304`; `404` still returned with `If-None-Match: *`; noncacheable `405`; and CORS preflight for `If-None-Match`.
- **Optional redirect:** set `REDIRECT_PATH` to an EDS fixture that returns a `301` and `REDIRECT_LOCATION` to the exact expected mapped URL. Include a query in the input path to check query preservation. Otherwise the suite reports this check as skipped.

`EXPECTED_CDN_TTL` defaults to `300` seconds; change it only if the fixture is supposed to use a different TTL. The test verifies that purge tags *arrive*, not that a publish invalidates them. Real publish-driven purging, token-authenticated EDS, and Cisco's Fastly/OIDC behavior need separate tests.

### Resetting the test cache

To reset the two fixture entries on the configured front Worker, run:

```sh
./scripts/purge-cache.sh
```

The script uses the same password prompt or `PASSWORD` environment variable as the tests. It calls `POST /__cdn-test/purge` and deletes only `FIXTURE_PATH` and `MISSING_PATH`. You don't need to pass either path to this script. The response lists both paths: `deleted: false` means there was no entry at that location.

For a cold-cache test, run `RESET_CACHE=1 ./scripts/e2e-test.sh` or `RESET_CACHE=1 ./scripts/smoke-test.sh`. The script uses a fresh cache key per run and fixture. The first request resets and fills that entry; follow-up requests use the same key without asking for another reset. If traffic moves to another Cloudflare location, the suite can warm the entry there and accept a hit there: a previous run cannot have populated the new key. This requires the updated front Worker. Run-specific entries expire at the normal TTL; the standalone purge only removes the two regular fixture keys.

Both reset methods apply **only to the Cloudflare data center handling the request**. They do not purge `da-sc`, EDS, or other Cloudflare data centers. Do not use them to test whether an EDS publish triggered a purge.

On `workers.dev`, there is no zone in your account to select in the purge dashboard, and redeploying is not a cache reset. If this Worker is on a custom hostname in a **disposable zone you own**, **Caching → Configuration → Purge Everything** clears the whole zone, not just this Worker. See [Cloudflare's Cache API purge documentation](https://developers.cloudflare.com/workers/reference/how-the-cache-works/#purge-assets-stored-with-the-cache-api).

### Troubleshooting

- **`BYPASS`:** Check the upstream Worker's deployment and logs. If it has a public URL, inspect the response with `curl -si -H 'X-BYO-CDN-Type: cloudflare' -H 'X-Forwarded-Host: <front-hostname>' "<upstream-origin>$FIXTURE_PATH"`. The harness requires a positive `max-age` in `CDN-Cache-Control`; it will not override a private or non-cacheable response. A Worker-generated `502` can also mean the upstream was unreachable or redirected.
- **`STORE-ERROR` or repeated `MISS`:** Compare the location suffixes in the `CF-Ray` headers. The smoke test retries a bounded number of times when the suffix changes, but still fails on consecutive misses with no observed location change. A successful reset only confirms the request completed at the reported location. If misses repeat at the same location, check the Worker logs for cache-write failures. Cloudflare Access must be off for this Worker to use the classic Cache API.
- **Unexpected `503`:** Check the ASCII password secret and the `DA_SC` binding or HTTPS origin setting. Never put credentials in the upstream URL.

## Test a protected EDS fixture

`./scripts/eds-authorization.sh <org> <site>` creates an EDS site token and adds its ID to the existing site access settings. This changes access for the entire EDS site, so use a disposable site. The script prompts for the Admin API credential, accepts an exported `EDS_ADMIN_TOKEN`, or reads the token from stdin. On macOS, copy only the `auth_token` cookie value, then run `pbpaste | ./scripts/eds-authorization.sh <org> <site>`. It requires `jq` and prints the new site token value to stdout; save it securely and keep it out of logs. Check the exit status before using the value: it is printed even if activation fails, so a failed update does not lose the newly created token.

1. On the front Worker, set `EDS_SITE_TOKEN` as a secret using the token **value**, without the `token ` prefix. Keep `TEST_PASSWORD` separate. The front Worker sends the site token only on authenticated cache misses and only through the `DA_SC` binding.
2. With the upstream flag still off, verify that anonymous requests to the direct `da-sc` and EDS URLs return `401`. Then make the dedicated `da-sc-cdn-test` upstream private (disable public routes, including `workers.dev`) before enabling `ENABLE_EDS_AUTH_CACHE_AND_PUSH_INVALIDATION` there. The service binding still works without a public URL. With the flag off, `da-sc` returns `private, no-store` for token requests and the front Worker reports `BYPASS`. The front Worker does not request push invalidation.
3. Use cold fixture entries after switching modes. Run `RESET_CACHE=1 ./scripts/e2e-test.sh`. The default protected mode checks the HTML origin directly and leaves the dedicated `da-sc` upstream private.

## What this does not prove

This verifies the harness's login-before-cache behavior, including cached `404`s, and exercises the real Cloudflare cache headers returned through `da-sc`. It does not verify Cisco's login setup or a real EDS-driven purge. For the latter, attach a hostname in a disposable Cloudflare zone and use an EDS test site you can publish to and configure. See [EDS push invalidation for Cloudflare](https://www.aem.live/docs/setup-byo-cdn-push-invalidation-for-cloudflare). EDS documents full-zone purges on non-Enterprise plans, so don't register a shared zone for this test.
